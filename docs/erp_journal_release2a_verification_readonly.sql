/*
  Storebase ERP journal migration
  Release 2A verification

  READ ONLY: SELECT/WITH statements only.

  Sections 1-4 run before installation.
  Sections 5-8 require the two owner-only functions from:
    docs/erp_journal_release2a_period_guard_draft.sql
*/

-- 1. Snapshot live period selectors and definitions.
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
WHERE (n.nspname, p.proname) IN (
  ('private', '_journal_write_core'),
  ('public', 'create_mirror_journal_for_counterparty_utc')
)
ORDER BY n.nspname, p.proname, pg_get_function_identity_arguments(p.oid);

-- Gate: save the hashes; the additive install must not change them.

-- 2. Reserved-name conflict gate.
SELECT
  n.nspname AS schema_name,
  p.proname AS function_name,
  pg_get_function_identity_arguments(p.oid) AS identity_args
FROM pg_proc p
JOIN pg_namespace n
  ON n.oid = p.pronamespace
WHERE n.nspname = 'private'
  AND p.proname IN (
    'lookup_company_period_v2',
    'resolve_company_period_v2'
  )
ORDER BY p.proname, pg_get_function_identity_arguments(p.oid);

-- Pre-install expected: 0 rows. Post-install expected: exactly 2 rows.

-- 3. Fiscal-year and same-company overlap inventory.
SELECT
  fy.company_id,
  count(*) AS period_count,
  min(fp.start_date) AS earliest_start,
  max(fp.end_date) AS latest_end
FROM public.fiscal_years fy
JOIN public.fiscal_periods fp
  ON fp.fiscal_year_id = fy.fiscal_year_id
GROUP BY fy.company_id
ORDER BY fy.company_id;

SELECT
  fy1.company_id,
  fp1.period_id AS left_period_id,
  fp1.start_date AS left_start,
  fp1.end_date AS left_end,
  fp2.period_id AS right_period_id,
  fp2.start_date AS right_start,
  fp2.end_date AS right_end
FROM public.fiscal_periods fp1
JOIN public.fiscal_years fy1
  ON fy1.fiscal_year_id = fp1.fiscal_year_id
JOIN public.fiscal_periods fp2
  ON fp2.period_id > fp1.period_id
JOIN public.fiscal_years fy2
  ON fy2.fiscal_year_id = fp2.fiscal_year_id
 AND fy2.company_id = fy1.company_id
WHERE daterange(fp1.start_date, fp1.end_date, '[]')
   && daterange(fp2.start_date, fp2.end_date, '[]')
ORDER BY fy1.company_id, fp1.start_date, fp2.start_date;

-- Overlap gate: 0 rows.

-- 4. Timestamp-to-date policy diagnostic.
--    A difference means a future adapter must not use an implicit ::date cast.
SELECT
  current_setting('TimeZone') AS session_timezone,
  count(*) AS active_non_draft_journals,
  count(*) FILTER (
    WHERE je.entry_date_utc::date
          IS DISTINCT FROM
          (je.entry_date_utc AT TIME ZONE 'UTC')::date
  ) AS implicit_date_differs_from_utc_date
FROM public.journal_entries je
WHERE je.is_deleted = false
  AND coalesce(je.is_draft, false) = false;

-- 5. Post-install object, owner, ACL, and unchanged-live-hash gate.
SELECT
  n.nspname AS schema_name,
  p.proname AS function_name,
  pg_get_function_identity_arguments(p.oid) AS identity_args,
  r.rolname AS owner,
  p.prosecdef AS security_definer,
  p.provolatile AS volatility,
  p.proconfig,
  p.proacl,
  md5(pg_get_functiondef(p.oid)) AS definition_md5,
  has_function_privilege('anon', p.oid, 'EXECUTE') AS anon_execute,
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
    'lookup_company_period_v2',
    'resolve_company_period_v2'
  )
ORDER BY p.proname, pg_get_function_identity_arguments(p.oid);

-- Gate:
--   exactly 2 rows;
--   owner postgres;
--   SECURITY INVOKER;
--   STABLE;
--   search_path exactly pg_catalog;
--   anon/authenticated/service_role execute all false.

-- 6. Resolve cardinality for every active company and explicit UTC date.
WITH active_dates AS (
  SELECT DISTINCT
    je.company_id,
    (je.entry_date_utc AT TIME ZONE 'UTC')::date AS accounting_date
  FROM public.journal_entries je
  WHERE je.is_deleted = false
    AND coalesce(je.is_draft, false) = false
),
lookup_results AS (
  SELECT
    ad.company_id,
    ad.accounting_date,
    l.candidate_count,
    l.period_id,
    l.fiscal_year_id,
    l.lookup_status
  FROM active_dates ad
  CROSS JOIN LATERAL private.lookup_company_period_v2(
    ad.company_id,
    ad.accounting_date
  ) AS l
)
SELECT
  count(*) AS distinct_company_dates,
  count(*) FILTER (
    WHERE lookup_status = 'resolved'
  ) AS resolved,
  count(*) FILTER (
    WHERE lookup_status = 'period_not_found'
  ) AS not_found,
  count(*) FILTER (
    WHERE lookup_status = 'period_ambiguous'
  ) AS ambiguous,
  max(candidate_count) AS max_candidate_count
FROM lookup_results;

-- Gate before switching the writer: not_found = 0 and ambiguous = 0.
-- Live pre-install equivalent baseline on 2026-07-23, by journal:
--   real: 6,592 resolved; 33,835 not found; 0 ambiguous
--   test:   525 resolved;    890 not found; 0 ambiguous

-- 7. Exact historical correction candidates. Diagnostic only; no UPDATE.
WITH candidate AS (
  SELECT
    je.journal_id,
    je.company_id,
    c.is_test,
    je.period_id AS stored_period_id,
    (je.entry_date_utc AT TIME ZONE 'UTC')::date AS accounting_date,
    l.candidate_count,
    l.period_id AS candidate_period_id,
    l.lookup_status
  FROM public.journal_entries je
  JOIN public.companies c
    ON c.company_id = je.company_id
  CROSS JOIN LATERAL private.lookup_company_period_v2(
    je.company_id,
    (je.entry_date_utc AT TIME ZONE 'UTC')::date
  ) AS l
  WHERE je.is_deleted = false
    AND coalesce(je.is_draft, false) = false
)
SELECT
  is_test,
  lookup_status,
  count(*) AS journal_count,
  count(*) FILTER (
    WHERE stored_period_id IS NULL
  ) AS stored_null,
  count(*) FILTER (
    WHERE stored_period_id IS DISTINCT FROM candidate_period_id
  ) AS would_change
FROM candidate
GROUP BY is_test, lookup_status
ORDER BY is_test, lookup_status;

-- Live pre-install equivalent baseline on 2026-07-23:
--   real: 9 already target; 6,583 would change where a candidate exists
--   test: 32 already target; 493 would change where a candidate exists

-- 8. Fail-closed input behavior without aborting this verification file.
--    The diagnostic lookup must report statuses instead of throwing.
SELECT *
FROM private.lookup_company_period_v2(
  NULL,
  current_date
);

SELECT *
FROM private.lookup_company_period_v2(
  '00000000-0000-0000-0000-000000000000'::uuid,
  current_date
);

-- Expected:
--   first lookup_status = company_required;
--   second lookup_status = period_not_found unless that impossible UUID was
--   deliberately created as a company.
