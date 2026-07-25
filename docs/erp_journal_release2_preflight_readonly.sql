/*
  Release 2 canonical writer preflight.

  READ-ONLY CONTRACT
  ------------------
  Every executable statement in this file is SELECT/WITH only.
  Run before each Release 2 sub-release and save the complete result.
*/

-- 1. Exact writer definitions, ownership, volatility, security, ACL, and hash.
SELECT
  n.nspname AS schema_name,
  p.proname AS function_name,
  pg_get_function_identity_arguments(p.oid) AS identity_args,
  r.rolname AS owner,
  p.prosecdef AS security_definer,
  p.provolatile AS volatility,
  p.proconfig,
  p.proacl,
  md5(pg_get_functiondef(p.oid)) AS definition_md5
FROM pg_proc p
JOIN pg_namespace n
  ON n.oid = p.pronamespace
JOIN pg_roles r
  ON r.oid = p.proowner
WHERE (n.nspname, p.proname) IN (
  ('public', 'insert_journal_with_everything_utc'),
  ('private', '_journal_write_core'),
  ('public', 'create_mirror_journal_for_counterparty_utc'),
  ('private', 'verify_company_access')
)
ORDER BY n.nspname, p.proname, pg_get_function_identity_arguments(p.oid);

-- 2. Effective function and private-schema privileges.
WITH target_functions AS (
  SELECT
    p.oid,
    n.nspname,
    p.proname,
    pg_get_function_identity_arguments(p.oid) AS identity_args,
    p.proacl,
    p.proowner,
    n.nspacl,
    n.nspowner
  FROM pg_proc p
  JOIN pg_namespace n
    ON n.oid = p.pronamespace
  WHERE (n.nspname, p.proname) IN (
    ('public', 'insert_journal_with_everything_utc'),
    ('private', '_journal_write_core'),
    ('public', 'create_mirror_journal_for_counterparty_utc'),
    ('private', 'verify_company_access')
  )
)
SELECT
  tf.nspname AS schema_name,
  tf.proname AS function_name,
  tf.identity_args,
  EXISTS (
    SELECT 1
    FROM aclexplode(
      coalesce(tf.proacl, acldefault('f', tf.proowner))
    ) acl
    WHERE acl.grantee = 0
      AND acl.privilege_type = 'EXECUTE'
  ) AS public_execute,
  EXISTS (
    SELECT 1
    FROM aclexplode(
      coalesce(tf.nspacl, acldefault('n', tf.nspowner))
    ) acl
    WHERE acl.grantee = 0
      AND acl.privilege_type = 'USAGE'
  ) AS public_schema_usage,
  has_function_privilege('anon', tf.oid, 'EXECUTE') AS anon_execute,
  has_schema_privilege('anon', tf.nspname, 'USAGE') AS anon_schema_usage,
  has_function_privilege(
    'authenticated',
    tf.oid,
    'EXECUTE'
  ) AS authenticated_execute,
  has_schema_privilege(
    'authenticated',
    tf.nspname,
    'USAGE'
  ) AS authenticated_schema_usage,
  has_function_privilege(
    'service_role',
    tf.oid,
    'EXECUTE'
  ) AS service_role_execute,
  has_schema_privilege(
    'service_role',
    tf.nspname,
    'USAGE'
  ) AS service_role_schema_usage
FROM target_functions tf
ORDER BY tf.nspname, tf.proname, tf.identity_args;

-- 3. Active, non-draft journals whose assigned period is missing, belongs to
--    another company, or does not contain the accounting date.
WITH active_journals AS (
  SELECT
    je.journal_id,
    je.company_id,
    c.is_test,
    je.period_id,
    je.entry_date_utc::date AS journal_date
  FROM public.journal_entries je
  JOIN public.companies c
    ON c.company_id = je.company_id
  WHERE je.is_deleted = false
    AND coalesce(je.is_draft, false) = false
),
period_assignment AS (
  SELECT
    aj.*,
    fp.start_date,
    fp.end_date,
    fy.company_id AS period_company_id
  FROM active_journals aj
  LEFT JOIN public.fiscal_periods fp
    ON fp.period_id = aj.period_id
  LEFT JOIN public.fiscal_years fy
    ON fy.fiscal_year_id = fp.fiscal_year_id
)
SELECT
  is_test,
  count(*) AS active_non_draft_journals,
  count(*) FILTER (
    WHERE period_id IS NULL
  ) AS null_period,
  count(*) FILTER (
    WHERE period_id IS NOT NULL
      AND period_company_id = company_id
  ) AS correct_company_period,
  count(*) FILTER (
    WHERE period_id IS NOT NULL
      AND period_company_id IS DISTINCT FROM company_id
  ) AS wrong_company_period,
  count(*) FILTER (
    WHERE period_id IS NOT NULL
      AND journal_date NOT BETWEEN start_date AND end_date
  ) AS period_date_out_of_range
FROM period_assignment
GROUP BY is_test
ORDER BY is_test;

-- Expected live baseline on 2026-07-23:
--   real: 40,427 total; 9 correct; 37,700 wrong; 2,718 null; 25 out-of-range
--   test:  1,415 total; 32 correct; 1,339 wrong; 44 null; 0 out-of-range

-- 4. Current date-only selector simulation.
--    This intentionally reproduces the live bug and is diagnostic only.
WITH active_dates AS (
  SELECT DISTINCT
    je.company_id,
    je.entry_date_utc::date AS journal_date
  FROM public.journal_entries je
  WHERE je.is_deleted = false
    AND coalesce(je.is_draft, false) = false
),
current_selector AS (
  SELECT
    ad.company_id,
    ad.journal_date,
    selected.period_id,
    selected.period_company_id
  FROM active_dates ad
  LEFT JOIN LATERAL (
    SELECT
      fp.period_id,
      fy.company_id AS period_company_id
    FROM public.fiscal_periods fp
    JOIN public.fiscal_years fy
      ON fy.fiscal_year_id = fp.fiscal_year_id
    WHERE fp.start_date <= ad.journal_date
      AND fp.end_date >= ad.journal_date
    ORDER BY fp.start_date DESC
    LIMIT 1
  ) selected ON true
)
SELECT
  count(*) AS distinct_company_dates,
  count(*) FILTER (
    WHERE period_id IS NULL
  ) AS no_period,
  count(*) FILTER (
    WHERE period_company_id = company_id
  ) AS correct_company,
  count(*) FILTER (
    WHERE period_id IS NOT NULL
      AND period_company_id IS DISTINCT FROM company_id
  ) AS wrong_company
FROM current_selector;

-- Expected live baseline on 2026-07-23:
--   1,159 distinct pairs; 0 correct; 1,159 wrong; 0 no-period.

-- 5. Target company-scoped selector cardinality.
--    Gate: each active company/date pair must resolve to exactly one period.
WITH active_dates AS (
  SELECT DISTINCT
    je.company_id,
    je.entry_date_utc::date AS journal_date
  FROM public.journal_entries je
  WHERE je.is_deleted = false
    AND coalesce(je.is_draft, false) = false
),
candidate_counts AS (
  SELECT
    ad.company_id,
    ad.journal_date,
    count(fp.period_id) AS candidate_count
  FROM active_dates ad
  LEFT JOIN public.fiscal_years fy
    ON fy.company_id = ad.company_id
  LEFT JOIN public.fiscal_periods fp
    ON fp.fiscal_year_id = fy.fiscal_year_id
   AND fp.start_date <= ad.journal_date
   AND fp.end_date >= ad.journal_date
  GROUP BY ad.company_id, ad.journal_date
)
SELECT
  count(*) AS distinct_company_dates,
  count(*) FILTER (
    WHERE candidate_count = 0
  ) AS no_candidate,
  count(*) FILTER (
    WHERE candidate_count = 1
  ) AS exactly_one_candidate,
  count(*) FILTER (
    WHERE candidate_count > 1
  ) AS ambiguous_candidates,
  max(candidate_count) AS max_candidate_count
FROM candidate_counts;

-- 6. Same-company fiscal-period overlap inventory.
SELECT
  fy1.company_id,
  count(*) AS overlapping_period_pairs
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
GROUP BY fy1.company_id
ORDER BY fy1.company_id;

-- Gate: zero rows.

-- 7. Active line-shape violations. All counts must remain zero.
WITH active_lines AS (
  SELECT jl.*
  FROM public.journal_lines jl
  JOIN public.journal_entries je
    ON je.journal_id = jl.journal_id
  WHERE je.is_deleted = false
    AND coalesce(je.is_draft, false) = false
    AND jl.is_deleted = false
),
line_counts AS (
  SELECT
    journal_id,
    count(*) AS active_line_count
  FROM active_lines
  GROUP BY journal_id
)
SELECT
  (SELECT count(*) FROM line_counts WHERE active_line_count < 2)
    AS journals_with_fewer_than_two_lines,
  count(*) FILTER (WHERE debit < 0) AS negative_debit,
  count(*) FILTER (WHERE credit < 0) AS negative_credit,
  count(*) FILTER (WHERE debit > 0 AND credit > 0) AS both_positive,
  count(*) FILTER (WHERE debit = 0 AND credit = 0) AS both_zero
FROM active_lines;

-- 8. Source identity quality and duplicate risk.
SELECT
  count(*) FILTER (
    WHERE (source_ref_type IS NULL) <> (source_ref_id IS NULL)
  ) AS partial_source_identity,
  count(*) FILTER (
    WHERE source_ref_type IS NOT NULL
      AND source_ref_id IS NOT NULL
  ) AS complete_source_identity
FROM public.journal_entries
WHERE is_deleted = false
  AND coalesce(is_draft, false) = false;

SELECT
  company_id,
  source_ref_type,
  source_ref_id,
  erp_event_kind,
  count(*) AS duplicate_count,
  array_agg(journal_id ORDER BY created_at) AS journal_ids
FROM public.journal_entries
WHERE is_deleted = false
  AND coalesce(is_draft, false) = false
  AND source_ref_type IS NOT NULL
  AND source_ref_id IS NOT NULL
GROUP BY company_id, source_ref_type, source_ref_id, erp_event_kind
HAVING count(*) > 1
ORDER BY duplicate_count DESC, company_id, source_ref_type, source_ref_id;

-- 9. Created-by diagnostic only. System and historical rows may legitimately
--    lack a live user-role mapping, so this is not a hard gate by itself.
SELECT
  c.is_test,
  je.is_auto_created,
  count(*) AS journal_count,
  count(*) FILTER (
    WHERE je.created_by IS NULL
  ) AS null_created_by,
  count(*) FILTER (
    WHERE je.created_by IS NOT NULL
      AND NOT EXISTS (
        SELECT 1
        FROM public.user_roles ur
        JOIN public.roles r
          ON r.role_id = ur.role_id
        WHERE ur.user_id = je.created_by
          AND r.company_id = je.company_id
          AND ur.is_deleted = false
          AND r.is_deleted = false
      )
  ) AS creator_without_active_company_role
FROM public.journal_entries je
JOIN public.companies c
  ON c.company_id = je.company_id
WHERE je.is_deleted = false
  AND coalesce(je.is_draft, false) = false
GROUP BY c.is_test, je.is_auto_created
ORDER BY c.is_test, je.is_auto_created;

-- 10. Direct fact writers and core callers.
WITH function_source AS (
  SELECT
    n.nspname AS schema_name,
    p.proname AS function_name,
    pg_get_function_identity_arguments(p.oid) AS identity_args,
    pg_get_functiondef(p.oid) AS body
  FROM pg_proc p
  JOIN pg_namespace n
    ON n.oid = p.pronamespace
  WHERE n.nspname IN ('public', 'private')
)
SELECT
  schema_name,
  function_name,
  identity_args,
  body ILIKE '%insert into journal_entries%' AS inserts_header,
  body ILIKE '%insert into journal_lines%' AS inserts_lines,
  body ILIKE '%_journal_write_core(%' AS calls_core,
  body ILIKE '%insert_journal_with_everything_utc(%'
    AS calls_public_boundary
FROM function_source
WHERE body ILIKE '%insert into journal_entries%'
   OR body ILIKE '%insert into journal_lines%'
   OR body ILIKE '%_journal_write_core(%'
   OR body ILIKE '%insert_journal_with_everything_utc(%'
ORDER BY schema_name, function_name, identity_args;

-- 11. Trigger order and definitions on the aggregate tables.
SELECT
  c.relname AS table_name,
  t.tgname AS trigger_name,
  pg_get_triggerdef(t.oid, true) AS trigger_definition,
  p.proname AS trigger_function,
  pg_get_function_identity_arguments(p.oid) AS function_identity_args
FROM pg_trigger t
JOIN pg_class c
  ON c.oid = t.tgrelid
JOIN pg_namespace n
  ON n.oid = c.relnamespace
JOIN pg_proc p
  ON p.oid = t.tgfoid
WHERE n.nspname = 'public'
  AND c.relname IN ('journal_entries', 'journal_lines')
  AND NOT t.tgisinternal
ORDER BY c.relname, t.tgname;
