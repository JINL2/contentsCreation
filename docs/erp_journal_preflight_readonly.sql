/*
  Storebase ERP journal migration preflight
  Project: atkekzwgukdvucqntryo

  READ ONLY: this file contains SELECT statements only.
  Run every section before and after each release.
*/

-- 1. Snapshot clock and database identity.
SELECT
  now() AS snapshot_at,
  current_database() AS database_name,
  pg_postmaster_start_time() AS server_start;

-- 2. Active journal classification baseline.
SELECT
  count(*) AS active_journals,
  count(*) FILTER (WHERE journal_type IS NULL) AS journal_type_null,
  count(*) FILTER (WHERE journal_type IS NOT NULL) AS journal_type_non_null,
  count(*) FILTER (WHERE journal_detail_type IS NULL) AS detail_null,
  count(*) FILTER (WHERE erp_event_kind IS NULL) AS event_null,
  count(*) FILTER (WHERE erp_event_kind IS NOT NULL) AS event_non_null
FROM public.journal_entries
WHERE is_deleted = false;

SELECT journal_type, journal_detail_type, count(*) AS journal_count
FROM public.journal_entries
WHERE is_deleted = false
GROUP BY journal_type, journal_detail_type
ORDER BY journal_type NULLS FIRST, journal_detail_type;

-- 3. Event catalog SSOT coverage.
WITH active_journals AS (
  SELECT journal_id, erp_event_kind, journal_detail_type
  FROM public.journal_entries
  WHERE is_deleted = false
)
SELECT
  (SELECT count(*) FROM public.erp_event_catalog) AS event_catalog_rows,
  (SELECT count(*) FROM public.journal_detail_types) AS detail_type_rows,
  (
    SELECT count(*)
    FROM public.journal_detail_types
    WHERE erp_event_kind IS NOT NULL
  ) AS duplicate_detail_event_mapping_rows,
  count(*) FILTER (
    WHERE j.erp_event_kind IS NOT NULL
      AND ec.erp_event_kind IS NULL
  ) AS non_null_event_missing_from_catalog,
  count(*) FILTER (
    WHERE ec.erp_event_kind IS NOT NULL
      AND ec.is_active = false
  ) AS inactive_event_used,
  count(*) FILTER (
    WHERE ec.erp_event_kind IS NOT NULL
      AND j.journal_detail_type IS DISTINCT FROM ec.journal_detail_type
  ) AS event_detail_mismatch
FROM active_journals j
LEFT JOIN public.erp_event_catalog ec
  ON ec.erp_event_kind = j.erp_event_kind;

SELECT
  j.journal_id,
  j.erp_event_kind,
  j.journal_detail_type AS stored_detail,
  ec.journal_detail_type AS catalog_detail,
  ec.is_active AS event_is_active
FROM public.journal_entries j
LEFT JOIN public.erp_event_catalog ec
  ON ec.erp_event_kind = j.erp_event_kind
WHERE j.is_deleted = false
  AND j.erp_event_kind IS NOT NULL
  AND (
    ec.erp_event_kind IS NULL
    OR ec.is_active = false
    OR j.journal_detail_type IS DISTINCT FROM ec.journal_detail_type
  )
ORDER BY j.journal_id;

-- 4. Functions whose executable body contains journal_type.
WITH functions AS (
  SELECT
    n.nspname AS schema_name,
    p.proname AS function_name,
    pg_get_function_identity_arguments(p.oid) AS identity_args,
    regexp_replace(
      regexp_replace(pg_get_functiondef(p.oid), '/\*.*?\*/', '', 'gs'),
      '--[^\n]*',
      '',
      'g'
    ) AS definition_without_comments
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE p.prokind = 'f'
)
SELECT schema_name, function_name, identity_args
FROM functions
WHERE definition_without_comments ILIKE '%journal_type%'
ORDER BY schema_name, function_name, identity_args;

-- 5. Exact catalog dependencies on journal_entries.journal_type.
WITH target AS (
  SELECT c.oid AS relation_id, a.attnum
  FROM pg_class c
  JOIN pg_namespace n ON n.oid = c.relnamespace
  JOIN pg_attribute a ON a.attrelid = c.oid
  WHERE n.nspname = 'public'
    AND c.relname = 'journal_entries'
    AND a.attname = 'journal_type'
    AND NOT a.attisdropped
)
SELECT
  d.classid::regclass AS dependent_catalog,
  pg_describe_object(d.classid, d.objid, d.objsubid) AS dependent_object,
  d.deptype
FROM pg_depend d
JOIN target t
  ON d.refobjid = t.relation_id
 AND d.refobjsubid = t.attnum
ORDER BY d.classid::regclass::text, pg_describe_object(d.classid, d.objid, d.objsubid);

-- 6. Direct journal writers and writer calls.
WITH functions AS (
  SELECT
    n.nspname AS schema_name,
    p.proname AS function_name,
    pg_get_function_identity_arguments(p.oid) AS identity_args,
    regexp_replace(
      regexp_replace(pg_get_functiondef(p.oid), '/\*.*?\*/', '', 'gs'),
      '--[^\n]*',
      '',
      'g'
    ) AS body
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE p.prokind = 'f'
)
SELECT
  schema_name,
  function_name,
  identity_args,
  body ILIKE '%insert into journal_entries%' AS inserts_header,
  body ILIKE '%insert into journal_lines%' AS inserts_lines,
  body ILIKE '%insert_journal_with_everything_utc(%' AS calls_canonical,
  body ILIKE '%insert_journal_system(%' AS calls_system_writer,
  body ILIKE '%_journal_write_core(%' AS calls_core,
  body ILIKE '%_opening_write_journal(%' AS calls_opening_writer
FROM functions
WHERE body ILIKE '%insert into journal_entries%'
   OR body ILIKE '%insert into journal_lines%'
   OR body ILIKE '%insert_journal_with_everything_utc(%'
   OR body ILIKE '%insert_journal_system(%'
   OR body ILIKE '%_journal_write_core(%'
   OR body ILIKE '%_opening_write_journal(%'
ORDER BY schema_name, function_name, identity_args;

-- 7. Active journal-related cron jobs.
SELECT jobid, jobname, schedule, active, command
FROM cron.job
WHERE active
  AND (
    command ILIKE '%journal%'
    OR command ILIKE '%depreciation%'
    OR command ILIKE '%amortization%'
    OR command ILIKE '%closing%'
    OR command ILIKE '%erp_recon%'
    OR jobname ILIKE '%journal%'
    OR jobname ILIKE '%depreciation%'
    OR jobname ILIKE '%amortization%'
    OR jobname ILIKE '%closing%'
    OR jobname ILIKE '%erp-recon%'
  )
ORDER BY jobid;

-- 8. Schema and critical-function privileges.
WITH roles(role_name) AS (
  VALUES ('public'), ('anon'), ('authenticated'), ('service_role')
),
schemas(schema_name) AS (
  VALUES ('public'), ('private')
)
SELECT
  r.role_name,
  s.schema_name,
  has_schema_privilege(r.role_name, s.schema_name, 'USAGE') AS has_usage
FROM roles r
CROSS JOIN schemas s
ORDER BY r.role_name, s.schema_name;

WITH roles(role_name) AS (
  VALUES ('public'), ('anon'), ('authenticated'), ('service_role')
),
targets AS (
  SELECT p.oid, n.nspname AS schema_name, p.proname AS function_name
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE (n.nspname, p.proname) IN (
    ('private', '_journal_write_core'),
    ('public', 'insert_journal_with_everything_utc'),
    ('public', 'insert_journal_system')
  )
)
SELECT
  t.schema_name,
  t.function_name,
  r.role_name,
  has_function_privilege(r.role_name, t.oid, 'EXECUTE') AS has_execute
FROM targets t
CROSS JOIN roles r
ORDER BY t.schema_name, t.function_name, r.role_name;

-- 9. Existing integrity coverage for migration concepts.
SELECT
  check_id,
  category,
  severity,
  enabled,
  is_baseline,
  note
FROM public.integrity_check_registry
WHERE enabled
  AND (
    count_sql ILIKE '%journal_type%'
    OR count_sql ILIKE '%journal_detail_type%'
    OR count_sql ILIKE '%erp_event_kind%'
    OR count_sql ILIKE '%insert_journal_with_everything_utc%'
    OR count_sql ILIKE '%insert_journal_system%'
    OR count_sql ILIKE '%_journal_write_core%'
  )
ORDER BY sort_order, check_id;

-- 10. Live usage is supporting evidence, never proof of no callers.
SELECT
  s.schemaname,
  s.funcname,
  s.calls,
  s.total_time,
  s.self_time
FROM pg_stat_user_functions s
WHERE s.funcname IN (
  '_journal_write_core',
  '_opening_write_journal',
  'insert_journal_system',
  'insert_journal_with_everything_utc',
  'get_transaction_history',
  'get_transaction_history_utc_v2',
  'get_location_stock_flow_v2_utc',
  'guard_opening_journal',
  'guard_closed_period',
  'trg_require_lines_for_normal_journals',
  'validate_je_store_id_required',
  'validate_store_id_required',
  'run_owner_withdrawal_closing',
  'post_due_depreciation',
  'post_due_prepaid_amortization',
  'post_due_deferred_amortization'
)
ORDER BY s.calls DESC, s.schemaname, s.funcname;

-- 11. Accounting fingerprint. Save the result for every release.
SELECT
  je.company_id,
  je.period_id,
  je.store_id,
  je.currency_id,
  jl.account_id,
  count(DISTINCT je.journal_id) AS journal_count,
  count(jl.line_id) AS line_count,
  sum(jl.debit) AS debit_total,
  sum(jl.credit) AS credit_total,
  sum(jl.debit - jl.credit) AS net_total
FROM public.journal_entries je
JOIN public.journal_lines jl ON jl.journal_id = je.journal_id
WHERE je.is_deleted = false
  AND je.is_draft = false
  AND jl.is_deleted = false
GROUP BY
  je.company_id,
  je.period_id,
  je.store_id,
  je.currency_id,
  jl.account_id
ORDER BY
  je.company_id,
  je.period_id,
  je.store_id NULLS FIRST,
  je.currency_id,
  jl.account_id;
