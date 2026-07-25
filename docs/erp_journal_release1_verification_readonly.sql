/*
  Storebase ERP journal migration
  Release 1 verification

  READ ONLY: SELECT statements only.

  Sections 1-4 can run before installation.
  Sections 5-10 require the four private Release 1 functions from:
    docs/erp_journal_release1_classification_shadow_draft.sql

  The full legacy comparison invokes fn_infer_journal_detail_type once for
  every active journal and can be expensive. Run it outside peak time even
  though it is read-only.
*/

-- 1. Snapshot identity and current object hashes.
SELECT
  now() AS snapshot_at,
  current_database() AS database_name,
  pg_postmaster_start_time() AS server_start;

SELECT
  n.nspname AS schema_name,
  p.proname AS function_name,
  pg_get_function_identity_arguments(p.oid) AS identity_args,
  md5(pg_get_functiondef(p.oid)) AS definition_md5,
  p.prosecdef AS security_definer,
  p.provolatile AS volatility,
  p.proconfig,
  p.proacl
FROM pg_proc p
JOIN pg_namespace n
  ON n.oid = p.pronamespace
WHERE n.nspname = 'public'
  AND p.proname IN (
    'fn_infer_journal_detail_type',
    'trg_fill_journal_detail_type'
  )
ORDER BY p.proname, pg_get_function_identity_arguments(p.oid);

SELECT
  t.tgname AS trigger_name,
  t.tgenabled,
  pg_get_triggerdef(t.oid, true) AS trigger_definition
FROM pg_trigger t
JOIN pg_class c
  ON c.oid = t.tgrelid
JOIN pg_namespace n
  ON n.oid = c.relnamespace
WHERE n.nspname = 'public'
  AND c.relname = 'journal_lines'
  AND t.tgname = 'trg_journal_lines_fill_detail_type'
  AND t.tgisinternal = false;

-- Gate: the current resolver/trigger hashes must be saved before Release 1 and
-- must be byte-identical after the additive installation.

-- 2. Fail-closed pre-install conflict check.
SELECT
  n.nspname AS schema_name,
  p.proname AS function_name,
  pg_get_function_identity_arguments(p.oid) AS identity_args
FROM pg_proc p
JOIN pg_namespace n
  ON n.oid = p.pronamespace
WHERE n.nspname = 'private'
  AND p.proname IN (
    'lookup_event_detail_v2',
    'resolve_event_detail_v2',
    'resolve_posting_detail_v2',
    'resolve_journal_detail_shadow_v2'
  )
ORDER BY p.proname, pg_get_function_identity_arguments(p.oid);

-- Pre-install expected: 0 rows. Post-install expected: exactly 4 rows with the
-- signatures in Section 5.

-- 3. Catalog SSOT structural gate.
SELECT
  count(*) FILTER (WHERE ec.is_active) AS active_catalog_rows,
  count(*) FILTER (
    WHERE ec.is_active
      AND (
        jdt.kind IS NULL
        OR jdt.is_active = false
      )
  ) AS active_catalog_invalid_target,
  count(*) FILTER (
    WHERE jdt.erp_event_kind IS NOT NULL
  ) AS duplicate_mapping_rows_seen_during_join
FROM public.erp_event_catalog ec
LEFT JOIN public.journal_detail_types jdt
  ON jdt.kind = ec.journal_detail_type;

SELECT
  ec.erp_event_kind,
  ec.journal_detail_type,
  ec.module,
  ec.is_active AS event_is_active,
  jdt.is_active AS detail_is_active
FROM public.erp_event_catalog ec
LEFT JOIN public.journal_detail_types jdt
  ON jdt.kind = ec.journal_detail_type
ORDER BY ec.erp_event_kind;

-- Expected live baseline on 2026-07-23:
--   active_catalog_rows = 29
--   active_catalog_invalid_target = 0
-- duplicate_mapping_rows_seen_during_join is diagnostic only. The duplicate
-- source column is removed in Release 6, not Release 1.

-- 4. Existing event-bearing journal baseline without new functions.
SELECT
  c.is_test,
  count(*) AS active_event_journals,
  count(*) FILTER (
    WHERE ec.erp_event_kind IS NULL
  ) AS event_missing_or_inactive,
  count(*) FILTER (
    WHERE je.journal_detail_type
          IS DISTINCT FROM ec.journal_detail_type
  ) AS stored_catalog_mismatch
FROM public.journal_entries je
JOIN public.companies c
  ON c.company_id = je.company_id
LEFT JOIN public.erp_event_catalog ec
  ON ec.erp_event_kind = je.erp_event_kind
 AND ec.is_active = true
WHERE je.is_deleted = false
  AND coalesce(je.is_draft, false) = false
  AND je.erp_event_kind IS NOT NULL
GROUP BY c.is_test
ORDER BY c.is_test;

-- Expected live baseline on 2026-07-23:
--   real company: 0 event journals, 0 mismatches
--   test company: 78 event journals, 3 mismatches

-- 5. Post-install object, security, and ownership gate.
SELECT
  n.nspname AS schema_name,
  p.proname AS function_name,
  pg_get_function_identity_arguments(p.oid) AS identity_args,
  r.rolname AS owner,
  p.prosecdef AS security_definer,
  p.provolatile AS volatility,
  p.proconfig,
  p.proacl,
  has_function_privilege(
    'anon',
    p.oid,
    'EXECUTE'
  ) AS anon_execute,
  has_function_privilege(
    'authenticated',
    p.oid,
    'EXECUTE'
  ) AS authenticated_execute,
  has_function_privilege(
    'service_role',
    p.oid,
    'EXECUTE'
  ) AS service_role_execute
FROM pg_proc p
JOIN pg_namespace n
  ON n.oid = p.pronamespace
JOIN pg_roles r
  ON r.oid = p.proowner
WHERE n.nspname = 'private'
  AND p.proname IN (
    'lookup_event_detail_v2',
    'resolve_event_detail_v2',
    'resolve_posting_detail_v2',
    'resolve_journal_detail_shadow_v2'
  )
ORDER BY p.proname, pg_get_function_identity_arguments(p.oid);

-- Gate:
--   exactly 4 rows;
--   owner = postgres;
--   security_definer = false;
--   lookup/event/posting volatility = s;
--   journal shadow volatility = v because the live inference dependency is v;
--   all three role EXECUTE values = false.

-- 6. All 29 catalog events must resolve exactly to their catalog target.
SELECT
  ec.erp_event_kind,
  ec.journal_detail_type AS catalog_detail_type,
  private.resolve_event_detail_v2(
    ec.erp_event_kind
  ) AS resolved_detail_type,
  private.resolve_event_detail_v2(
    ec.erp_event_kind
  ) IS NOT DISTINCT FROM ec.journal_detail_type AS matches
FROM public.erp_event_catalog ec
WHERE ec.is_active = true
ORDER BY ec.erp_event_kind;

SELECT
  count(*) AS active_event_count,
  count(*) FILTER (
    WHERE private.resolve_event_detail_v2(ec.erp_event_kind)
          IS NOT DISTINCT FROM ec.journal_detail_type
  ) AS exact_match_count
FROM public.erp_event_catalog ec
WHERE ec.is_active = true;

-- Gate: active_event_count = exact_match_count = 29.

-- 7. Posting precedence positive cases.
SELECT *
FROM private.resolve_posting_detail_v2(
  'expense_payment',
  NULL,
  'repay'
);
-- Expected: pastExpensePayment | event_catalog

SELECT *
FROM private.resolve_posting_detail_v2(
  NULL,
  'lend',
  'prepaidRent'
);
-- Expected: lend | manual_explicit

SELECT *
FROM private.resolve_posting_detail_v2(
  NULL,
  NULL,
  'prepaidRent'
);
-- Expected: prepaidRent | line_inference

SELECT *
FROM private.resolve_posting_detail_v2(
  NULL,
  NULL,
  'other:nonCash:equity/payable'
);
-- Expected: other | manual_fallback

-- Negative cases must be executed one at a time because each is expected to
-- raise and stop the statement:
--
-- SELECT * FROM private.resolve_posting_detail_v2(
--   'expense_payment', 'lend', NULL
-- );
-- Expected error: JOURNAL_DETAIL_CONFLICT
--
-- SELECT * FROM private.resolve_posting_detail_v2(
--   'missing_event', NULL, NULL
-- );
-- Expected error: ERP_EVENT_RESOLUTION_FAILED [event_unknown]
--
-- SELECT * FROM private.resolve_posting_detail_v2(
--   NULL, 'missing_detail', NULL
-- );
-- Expected error: MANUAL_DETAIL_INVALID_OR_INACTIVE
--
-- SELECT * FROM private.resolve_posting_detail_v2(
--   NULL, NULL, NULL
-- );
-- Expected error: JOURNAL_DETAIL_UNRESOLVED

-- 8. Event journal shadow comparison.
SELECT
  s.is_test,
  s.comparison_status,
  count(*) AS journal_count
FROM public.journal_entries je
CROSS JOIN LATERAL
  private.resolve_journal_detail_shadow_v2(je.journal_id) AS s
WHERE je.is_deleted = false
  AND coalesce(je.is_draft, false) = false
  AND je.erp_event_kind IS NOT NULL
GROUP BY s.is_test, s.comparison_status
ORDER BY s.is_test, s.comparison_status;

SELECT s.*
FROM public.journal_entries je
CROSS JOIN LATERAL
  private.resolve_journal_detail_shadow_v2(je.journal_id) AS s
WHERE je.is_deleted = false
  AND coalesce(je.is_draft, false) = false
  AND je.erp_event_kind IS NOT NULL
  AND s.comparison_status <> 'event_snapshot_match'
ORDER BY s.is_test, s.erp_event_kind, s.journal_id;

-- Expected baseline:
--   test event_snapshot_match = 75
--   test event_snapshot_mismatch = 3
--   real event rows = 0

-- 9. Known real-company manual snapshot cases must be preserved.
SELECT s.*
FROM (
  VALUES
    ('04517b95-f83b-4370-806d-291d007135d0'::uuid),
    ('8fbe0006-5fd9-41ab-9e1b-dd91becdcf49'::uuid),
    ('a7fe9b62-75f0-421a-845e-b706e0d476c9'::uuid)
) AS known(journal_id)
CROSS JOIN LATERAL
  private.resolve_journal_detail_shadow_v2(known.journal_id) AS s
ORDER BY s.journal_id;

-- Gate for all three:
--   is_test = false
--   resolution_source = legacy_snapshot
--   shadow_detail_type = stored_detail_type
--   comparison_status = legacy_snapshot_inference_diff

-- 10. Full active-history comparison. Potentially expensive.
SELECT
  s.is_test,
  s.resolution_source,
  s.comparison_status,
  count(*) AS journal_count
FROM public.journal_entries je
CROSS JOIN LATERAL
  private.resolve_journal_detail_shadow_v2(je.journal_id) AS s
WHERE je.is_deleted = false
  AND coalesce(je.is_draft, false) = false
GROUP BY
  s.is_test,
  s.resolution_source,
  s.comparison_status
ORDER BY
  s.is_test,
  s.resolution_source,
  s.comparison_status;

SELECT s.*
FROM public.journal_entries je
CROSS JOIN LATERAL
  private.resolve_journal_detail_shadow_v2(je.journal_id) AS s
WHERE je.is_deleted = false
  AND coalesce(je.is_draft, false) = false
  AND s.comparison_status IN (
    'event_snapshot_mismatch',
    'event_unknown',
    'event_inactive',
    'detail_missing',
    'detail_inactive',
    'legacy_invalid_metadata_review',
    'legacy_null_unresolved'
  )
ORDER BY s.is_test, s.comparison_status, s.journal_id;

-- Hard gate:
--   0 real-company event errors/mismatches;
--   0 missing/inactive event or detail;
--   0 invalid/null legacy classification;
--   all non-zero diagnostic differences are individually explained.

-- 11. Confirm Release 1 has not switched the production path.
WITH functions AS (
  SELECT
    n.nspname AS schema_name,
    p.proname AS function_name,
    pg_get_function_identity_arguments(p.oid) AS identity_args,
    pg_get_functiondef(p.oid) AS definition
  FROM pg_proc p
  JOIN pg_namespace n
    ON n.oid = p.pronamespace
  WHERE n.nspname IN ('public', 'private')
)
SELECT
  schema_name,
  function_name,
  identity_args
FROM functions
WHERE definition ILIKE '%resolve_event_detail_v2(%'
   OR definition ILIKE '%lookup_event_detail_v2(%'
   OR definition ILIKE '%resolve_posting_detail_v2(%'
   OR definition ILIKE '%resolve_journal_detail_shadow_v2(%'
ORDER BY schema_name, function_name, identity_args;

-- Expected: only the new private functions call one another. Neither the
-- canonical writer, public resolver, nor current trigger may appear.

-- Repeat Section 1 and compare saved hashes exactly before approving any
-- Release 2 writer integration.
