/*
  ERP journal lifecycle / period-control preflight — READ ONLY

  Every executable statement is SELECT or WITH ... SELECT.
  This file does not install PeriodControl and does not change live behavior.
  Save every result with the release ticket and rerun immediately before each
  lifecycle migration.
*/

-- 01. Current calendar schema proves whether lifecycle state exists.
SELECT
  c.table_schema,
  c.table_name,
  c.ordinal_position,
  c.column_name,
  c.data_type,
  c.is_nullable,
  c.column_default,
  cls.relrowsecurity AS rls_enabled
FROM information_schema.columns c
JOIN pg_namespace n ON n.nspname = c.table_schema
JOIN pg_class cls
  ON cls.relnamespace = n.oid
 AND cls.relname = c.table_name
WHERE c.table_schema = 'public'
  AND c.table_name IN (
    'fiscal_years',
    'fiscal_periods',
    'store_opening_staging',
    'journal_entries',
    'journal_lines'
  )
ORDER BY c.table_name, c.ordinal_position;

-- 02. Lifecycle routine definitions and hashes.
SELECT
  n.nspname AS schema_name,
  p.proname AS function_name,
  pg_get_function_identity_arguments(p.oid) AS identity_arguments,
  p.prosecdef AS security_definer,
  p.provolatile AS volatility,
  md5(pg_get_functiondef(p.oid)) AS definition_md5,
  EXISTS (
    SELECT 1
    FROM aclexplode(
      coalesce(p.proacl, acldefault('f', p.proowner))
    ) acl
    WHERE acl.grantee = 0
      AND acl.privilege_type = 'EXECUTE'
  ) AS public_execute,
  has_function_privilege('anon', p.oid, 'EXECUTE') AS anon_execute,
  has_function_privilege('authenticated', p.oid, 'EXECUTE') AS authenticated_execute,
  has_function_privilege('service_role', p.oid, 'EXECUTE') AS service_role_execute,
  pg_get_functiondef(p.oid) AS definition
FROM pg_proc p
JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE p.prokind = 'f'
  AND (
    (n.nspname = 'private' AND p.proname IN (
      'company_last_close_date',
      'guard_closed_period',
      '_opening_write_journal',
      '_opening_cancel_journal',
      '_opening_cancel_entry',
      'journal_cancel_block_reason'
    ))
    OR
    (n.nspname = 'public' AND p.proname IN (
      'guard_opening_journal',
      'store_commit_opening_ledger',
      'store_save_opening_staging',
      'store_get_opening_staging',
      'run_owner_withdrawal_closing',
      'run_year_end_closing_cron',
      'cancel_journal_with_everything_utc',
      'trg_require_lines_for_normal_journals',
      'validate_je_store_id_required',
      'validate_store_id_required'
    ))
  )
ORDER BY n.nspname, p.proname, identity_arguments;

-- 03. Exact trigger coverage on journal header, lines, and calendar tables.
SELECT
  n.nspname AS table_schema,
  c.relname AS table_name,
  t.tgname AS trigger_name,
  pg_get_triggerdef(t.oid, true) AS trigger_definition,
  pn.nspname AS function_schema,
  p.proname AS function_name,
  md5(pg_get_functiondef(p.oid)) AS function_definition_md5
FROM pg_trigger t
JOIN pg_class c ON c.oid = t.tgrelid
JOIN pg_namespace n ON n.oid = c.relnamespace
JOIN pg_proc p ON p.oid = t.tgfoid
JOIN pg_namespace pn ON pn.oid = p.pronamespace
WHERE NOT t.tgisinternal
  AND n.nspname = 'public'
  AND c.relname IN (
    'journal_entries',
    'journal_lines',
    'fiscal_periods',
    'fiscal_years',
    'store_opening_staging'
  )
ORDER BY c.relname, t.tgname;

-- 04. Current database timezone and lifecycle date expressions.
SELECT
  current_setting('TimeZone') AS database_timezone,
  current_date AS current_session_date,
  (now() AT TIME ZONE 'UTC')::date AS current_utc_date;

-- 05. journal_type lifecycle baseline by cohort.
SELECT
  c.is_test,
  je.is_deleted,
  COALESCE(je.is_draft, false) AS is_draft,
  je.journal_type,
  count(*) AS journal_count
FROM public.journal_entries je
LEFT JOIN public.companies c ON c.company_id = je.company_id
WHERE je.journal_type IN ('opening', 'closing', 'adjustment')
GROUP BY
  c.is_test,
  je.is_deleted,
  COALESCE(je.is_draft, false),
  je.journal_type
ORDER BY
  c.is_test,
  je.is_deleted,
  is_draft,
  je.journal_type;

-- 06. Lifecycle detail/event classification baseline.
SELECT
  c.is_test,
  je.is_deleted,
  COALESCE(je.is_draft, false) AS is_draft,
  je.journal_type,
  je.journal_detail_type,
  je.erp_event_kind,
  count(*) AS journal_count
FROM public.journal_entries je
LEFT JOIN public.companies c ON c.company_id = je.company_id
WHERE je.journal_type IN ('opening', 'closing', 'adjustment')
   OR je.journal_detail_type ILIKE 'opening%'
   OR je.journal_detail_type IN ('closingEntry', 'errorAdjustment')
GROUP BY
  c.is_test,
  je.is_deleted,
  COALESCE(je.is_draft, false),
  je.journal_type,
  je.journal_detail_type,
  je.erp_event_kind
ORDER BY
  c.is_test,
  je.is_deleted,
  is_draft,
  je.journal_type,
  je.journal_detail_type,
  je.erp_event_kind;

-- 07. Explicit lifecycle mismatches to resolve before journal_type removal.
SELECT
  c.is_test,
  count(*) FILTER (
    WHERE je.journal_type = 'opening'
      AND (
        je.journal_detail_type IS NULL
        OR je.journal_detail_type NOT ILIKE 'opening%'
      )
  ) AS opening_type_nonopening_detail,
  count(*) FILTER (
    WHERE je.journal_type = 'closing'
      AND je.journal_detail_type IS DISTINCT FROM 'closingEntry'
  ) AS closing_type_nonclosing_detail,
  count(*) FILTER (
    WHERE je.journal_detail_type ILIKE 'opening%'
      AND je.journal_type IS DISTINCT FROM 'opening'
  ) AS opening_detail_nonopening_type,
  count(*) FILTER (
    WHERE je.journal_detail_type = 'closingEntry'
      AND je.journal_type IS DISTINCT FROM 'closing'
  ) AS closing_detail_nonclosing_type,
  count(*) FILTER (
    WHERE (
      je.journal_type IN ('opening', 'closing', 'adjustment')
      OR je.journal_detail_type ILIKE 'opening%'
      OR je.journal_detail_type IN ('closingEntry', 'errorAdjustment')
    )
      AND je.erp_event_kind IS NULL
  ) AS lifecycle_event_null
FROM public.journal_entries je
LEFT JOIN public.companies c ON c.company_id = je.company_id
GROUP BY c.is_test
ORDER BY c.is_test;

-- 08. Active finalized closing period integrity.
WITH closings AS (
  SELECT
    je.*,
    c.is_test,
    (je.entry_date_utc AT TIME ZONE 'UTC')::date AS accounting_date,
    fy.company_id AS period_company_id,
    fp.start_date AS period_start_date,
    fp.end_date AS period_end_date
  FROM public.journal_entries je
  LEFT JOIN public.companies c ON c.company_id = je.company_id
  LEFT JOIN public.fiscal_periods fp ON fp.period_id = je.period_id
  LEFT JOIN public.fiscal_years fy ON fy.fiscal_year_id = fp.fiscal_year_id
  WHERE je.is_deleted = false
    AND COALESCE(je.is_draft, false) = false
    AND je.journal_type = 'closing'
),
duplicates AS (
  SELECT
    company_id,
    accounting_date,
    count(*) AS row_count
  FROM closings
  GROUP BY company_id, accounting_date
  HAVING count(*) > 1
),
latest AS (
  SELECT company_id, max(accounting_date) AS latest_close_date
  FROM closings
  GROUP BY company_id
)
SELECT
  cl.is_test,
  extract(year FROM cl.accounting_date)::int AS accounting_year,
  count(*) AS closing_count,
  count(DISTINCT cl.company_id) AS company_count,
  count(*) FILTER (WHERE cl.period_id IS NULL) AS period_null,
  count(*) FILTER (
    WHERE cl.period_id IS NOT NULL
      AND cl.period_company_id IS DISTINCT FROM cl.company_id
  ) AS period_owned_by_other_company,
  count(*) FILTER (
    WHERE cl.period_id IS NOT NULL
      AND (
        cl.accounting_date < cl.period_start_date
        OR cl.accounting_date > cl.period_end_date
      )
  ) AS date_outside_period,
  count(*) FILTER (WHERE d.row_count IS NOT NULL) AS rows_in_duplicate_company_date,
  count(*) FILTER (
    WHERE cl.accounting_date = l.latest_close_date
  ) AS latest_close_rows,
  count(*) FILTER (WHERE cl.erp_event_kind IS NULL) AS event_null,
  count(*) FILTER (
    WHERE cl.journal_detail_type IS DISTINCT FROM 'closingEntry'
  ) AS detail_mismatch
FROM closings cl
LEFT JOIN duplicates d
  ON d.company_id = cl.company_id
 AND d.accounting_date = cl.accounting_date
JOIN latest l ON l.company_id = cl.company_id
GROUP BY cl.is_test, extract(year FROM cl.accounting_date)::int
ORDER BY cl.is_test, accounting_year;

-- 09. Evidence that draft closing rows would affect the legacy last-close SSOT.
SELECT
  c.is_test,
  count(*) FILTER (
    WHERE je.journal_type = 'closing'
      AND je.is_deleted = false
      AND COALESCE(je.is_draft, false) = true
  ) AS active_draft_closing_count,
  count(*) FILTER (
    WHERE je.journal_type = 'closing'
      AND je.is_deleted = false
      AND COALESCE(je.is_draft, false) = false
  ) AS active_final_closing_count
FROM public.journal_entries je
LEFT JOIN public.companies c ON c.company_id = je.company_id
GROUP BY c.is_test
ORDER BY c.is_test;

-- 10. Simulated implicit-reopen boundary if the current latest close disappears.
-- No IDs are returned.
WITH close_dates AS (
  SELECT DISTINCT
    je.company_id,
    c.is_test,
    (je.entry_date_utc AT TIME ZONE 'UTC')::date AS close_date
  FROM public.journal_entries je
  LEFT JOIN public.companies c ON c.company_id = je.company_id
  WHERE je.is_deleted = false
    AND je.journal_type = 'closing'
),
ranked AS (
  SELECT
    company_id,
    is_test,
    close_date,
    dense_rank() OVER (
      PARTITION BY company_id
      ORDER BY close_date DESC
    ) AS close_rank
  FROM close_dates
),
boundaries AS (
  SELECT
    company_id,
    is_test,
    max(close_date) FILTER (WHERE close_rank = 1) AS current_close_date,
    max(close_date) FILTER (WHERE close_rank = 2) AS fallback_close_date
  FROM ranked
  GROUP BY company_id, is_test
)
SELECT
  is_test,
  count(*) AS companies_with_close,
  count(*) FILTER (WHERE fallback_close_date IS NULL) AS would_become_fully_open,
  count(*) FILTER (WHERE fallback_close_date IS NOT NULL) AS would_fall_back,
  min(current_close_date - fallback_close_date)
    FILTER (WHERE fallback_close_date IS NOT NULL) AS min_fallback_gap_days,
  max(current_close_date - fallback_close_date)
    FILTER (WHERE fallback_close_date IS NOT NULL) AS max_fallback_gap_days
FROM boundaries
GROUP BY is_test
ORDER BY is_test;

-- 11. Integrity-view baselines.
SELECT
  'v_integrity_closed_period_violation' AS check_name,
  c.is_test,
  count(*) AS violation_count
FROM public.v_integrity_closed_period_violation v
LEFT JOIN public.companies c ON c.company_id = v.company_id
GROUP BY c.is_test
UNION ALL
SELECT
  'v_integrity_opening_shape_bad',
  c.is_test,
  count(*)
FROM public.v_integrity_opening_shape_bad v
LEFT JOIN public.companies c ON c.company_id = v.company_id
GROUP BY c.is_test
UNION ALL
SELECT
  'v_integrity_opening_template_null',
  c.is_test,
  count(*)
FROM public.v_integrity_opening_template_null v
LEFT JOIN public.companies c ON c.company_id = v.company_id
GROUP BY c.is_test
UNION ALL
SELECT
  'v_integrity_pre_opening_txn',
  c.is_test,
  count(*)
FROM public.v_integrity_pre_opening_txn v
LEFT JOIN public.companies c ON c.company_id = v.company_id
GROUP BY c.is_test
ORDER BY check_name, is_test;

-- 12. Opening staging state.
SELECT
  c.is_test,
  count(*) AS staging_count,
  count(*) FILTER (
    WHERE s.committed_start_date IS NOT NULL
  ) AS committed_count,
  count(*) FILTER (
    WHERE s.committed_start_date IS NULL
  ) AS uncommitted_count,
  count(*) FILTER (
    WHERE s.journal_map IS NOT NULL
      AND s.journal_map <> '{}'::jsonb
  ) AS has_journal_map
FROM public.store_opening_staging s
LEFT JOIN public.companies c ON c.company_id = s.company_id
GROUP BY c.is_test
ORDER BY c.is_test;

-- 13. Current integrity-view definitions must be migrated before journal_type.
SELECT
  n.nspname AS schema_name,
  cls.relname AS view_name,
  md5(pg_get_viewdef(cls.oid, true)) AS definition_md5,
  pg_get_viewdef(cls.oid, true) AS definition
FROM pg_class cls
JOIN pg_namespace n ON n.oid = cls.relnamespace
WHERE n.nspname = 'public'
  AND cls.relkind IN ('v', 'm')
  AND cls.relname IN (
    'v_integrity_closed_period_violation',
    'v_integrity_opening_shape_bad',
    'v_integrity_opening_template_null',
    'v_integrity_pre_opening_txn'
  )
ORDER BY cls.relname;

-- 14. Active lifecycle cron definitions.
SELECT
  jobid,
  jobname,
  schedule,
  active,
  database,
  username,
  md5(command) AS command_md5,
  command
FROM cron.job
WHERE jobname ILIKE '%clos%'
   OR command ILIKE '%run_year_end_closing_cron%'
   OR command ILIKE '%run_owner_withdrawal_closing%'
ORDER BY jobid;

-- 15. Database-side lifecycle usage telemetry.
-- Absence here does not prove absence of REST/API/Edge/BI callers.
SELECT
  schemaname,
  funcname,
  calls,
  total_time,
  self_time
FROM pg_stat_user_functions
WHERE funcname IN (
  'company_last_close_date',
  'guard_closed_period',
  'guard_opening_journal',
  'store_commit_opening_ledger',
  '_opening_write_journal',
  '_opening_cancel_journal',
  'run_year_end_closing_cron',
  'run_owner_withdrawal_closing',
  'cancel_journal_with_everything_utc'
)
ORDER BY calls DESC, schemaname, funcname;
