/*
  ERP journal external dependency preflight — READ ONLY

  All executable statements are SELECT or WITH ... SELECT.
  The maintenance schema is operator-only in the inspected snapshot.
  Do not expose evidence JSON, DDL backups, notes, credentials, query text, or
  business rows from maintenance/catalog tables.
*/

-- 01. Maintenance registry isolation and coverage metadata.
WITH roles(role_name) AS (
  VALUES ('anon'), ('authenticated'), ('service_role')
),
tables(table_name) AS (
  VALUES
    ('asset'),
    ('usage_snapshot'),
    ('dependency_edge'),
    ('app_rpc_usage')
)
SELECT
  r.role_name,
  has_schema_privilege(r.role_name, 'maintenance', 'USAGE') AS schema_usage,
  t.table_name,
  has_table_privilege(
    r.role_name,
    format('maintenance.%I', t.table_name),
    'SELECT'
  ) AS can_select,
  has_table_privilege(
    r.role_name,
    format('maintenance.%I', t.table_name),
    'INSERT'
  ) AS can_insert,
  has_table_privilege(
    r.role_name,
    format('maintenance.%I', t.table_name),
    'UPDATE'
  ) AS can_update,
  has_table_privilege(
    r.role_name,
    format('maintenance.%I', t.table_name),
    'DELETE'
  ) AS can_delete
FROM roles r
CROSS JOIN tables t
ORDER BY r.role_name, t.table_name;

-- 02. Asset registry review and coverage.
WITH live_catalog AS (
  SELECT 'function'::text AS asset_type, count(*)::bigint AS live_count
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE p.prokind = 'f'
    AND n.nspname NOT IN (
      'pg_catalog',
      'information_schema',
      'pg_toast'
    )
  UNION ALL
  SELECT 'view', count(*)
  FROM pg_class c
  JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE c.relkind = 'v'
    AND n.nspname NOT IN (
      'pg_catalog',
      'information_schema',
      'pg_toast'
    )
  UNION ALL
  SELECT 'matview', count(*)
  FROM pg_class c
  JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE c.relkind = 'm'
    AND n.nspname NOT IN (
      'pg_catalog',
      'information_schema',
      'pg_toast'
    )
),
registered AS (
  SELECT
    asset_type,
    count(*) FILTER (WHERE is_present) AS present_count,
    count(*) FILTER (WHERE verdict = 'unreviewed') AS unreviewed_count,
    count(*) FILTER (WHERE last_reviewed_at IS NULL) AS never_reviewed_count,
    min(first_seen_at) AS first_seen_min,
    max(first_seen_at) AS first_seen_max,
    max(last_reviewed_at) AS last_reviewed_max
  FROM maintenance.asset
  GROUP BY asset_type
)
SELECT
  l.asset_type,
  l.live_count,
  coalesce(r.present_count, 0) AS registered_present,
  l.live_count - coalesce(r.present_count, 0) AS coverage_gap,
  round(
    100.0 * coalesce(r.present_count, 0) / nullif(l.live_count, 0),
    1
  ) AS coverage_percent,
  coalesce(r.unreviewed_count, 0) AS unreviewed_count,
  coalesce(r.never_reviewed_count, 0) AS never_reviewed_count,
  r.first_seen_min,
  r.first_seen_max,
  r.last_reviewed_max
FROM live_catalog l
LEFT JOIN registered r USING (asset_type)
ORDER BY l.asset_type;

-- 03. Registry row counts and freshness without sensitive columns.
SELECT
  'asset' AS registry,
  count(*) AS row_count,
  min(first_seen_at) AS first_seen,
  max(first_seen_at) AS last_seen
FROM maintenance.asset
UNION ALL
SELECT
  'usage_snapshot',
  count(*),
  min(captured_at),
  max(captured_at)
FROM maintenance.usage_snapshot
UNION ALL
SELECT
  'dependency_edge',
  count(*),
  min(captured_at),
  max(captured_at)
FROM maintenance.dependency_edge
UNION ALL
SELECT
  'app_rpc_usage',
  count(*),
  min(pushed_at),
  max(pushed_at)
FROM maintenance.app_rpc_usage
ORDER BY registry;

-- 04. Usage snapshot depth and restart boundary.
SELECT
  min(snapshot_date) AS first_snapshot_date,
  max(snapshot_date) AS last_snapshot_date,
  count(DISTINCT snapshot_date) AS snapshot_days,
  count(DISTINCT identity) AS identities,
  sum(calls_cumulative) AS calls_cumulative_sum,
  min(server_started_at) AS min_server_started_at,
  max(server_started_at) AS max_server_started_at,
  min(captured_at) AS captured_min,
  max(captured_at) AS captured_max
FROM maintenance.usage_snapshot;

-- 05. Dependency-edge health. Empty is a failing drop gate, not a clean graph.
WITH duplicate_groups AS (
  SELECT
    caller_identity,
    callee_schema,
    callee_name,
    edge_source,
    count(*) AS row_count
  FROM maintenance.dependency_edge
  GROUP BY caller_identity, callee_schema, callee_name, edge_source
  HAVING count(*) > 1
)
SELECT
  (SELECT count(*) FROM maintenance.dependency_edge) AS edge_count,
  (SELECT count(*) FROM duplicate_groups) AS duplicate_groups,
  (
    SELECT coalesce(sum(row_count - 1), 0)
    FROM duplicate_groups
  ) AS duplicate_rows_beyond_first,
  min(captured_at) AS captured_min,
  max(captured_at) AS captured_max
FROM maintenance.dependency_edge;

-- 06. App RPC usage health. Do not return raw source_ref.
SELECT
  count(*) AS rpc_count,
  coalesce(sum(hit_count), 0) AS hit_count_total,
  min(pushed_at) AS pushed_min,
  max(pushed_at) AS pushed_max,
  count(*) FILTER (WHERE source_ref IS NULL) AS source_null,
  count(*) FILTER (
    WHERE source_ref LIKE '%/%'
      AND source_ref NOT LIKE 'http%'
  ) AS source_path_like,
  count(*) FILTER (WHERE source_ref LIKE 'http%') AS source_url_like
FROM maintenance.app_rpc_usage;

-- 07. Target reader definitions, hashes, contracts, and ACL.
SELECT
  p.proname AS function_name,
  pg_get_function_identity_arguments(p.oid) AS identity_arguments,
  pg_get_function_result(p.oid) AS function_result,
  p.prosecdef AS security_definer,
  md5(pg_get_functiondef(p.oid)) AS definition_md5,
  array_length(
    regexp_split_to_array(pg_get_functiondef(p.oid), E'\n'),
    1
  ) AS definition_lines,
  pg_get_functiondef(p.oid) ILIKE '%journal_type%' AS references_journal_type,
  pg_get_functiondef(p.oid) ILIKE '%journal_detail_type%'
    AS references_journal_detail_type,
  pg_get_functiondef(p.oid) ILIKE '%erp_event_kind%'
    AS references_erp_event_kind,
  pg_get_functiondef(p.oid) ILIKE '%period_id%' AS references_period_id,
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
JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE p.prokind = 'f'
  AND n.nspname = 'public'
  AND p.proname IN (
    'get_transaction_history',
    'get_transaction_history_utc_v2'
  )
ORDER BY p.proname, identity_arguments;

-- 08. Live functions referencing legacy fields.
WITH function_defs AS (
  SELECT
    p.oid,
    n.nspname,
    p.proname,
    pg_get_function_identity_arguments(p.oid) AS identity_arguments,
    pg_get_functiondef(p.oid) AS definition
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE p.prokind = 'f'
    AND n.nspname IN ('public', 'private')
),
stats AS (
  SELECT schemaname, funcname, calls, total_time, self_time
  FROM pg_stat_user_functions
)
SELECT
  f.nspname AS schema_name,
  f.proname AS function_name,
  f.identity_arguments,
  s.calls,
  s.total_time,
  s.self_time,
  f.definition ILIKE '%journal_type%' AS references_journal_type,
  f.definition ILIKE '%journal_detail_type%'
    AS references_journal_detail_type,
  f.definition ILIKE '%period_id%' AS references_period_id
FROM function_defs f
JOIN stats s
  ON s.schemaname = f.nspname
 AND s.funcname = f.proname
WHERE s.calls > 0
  AND (
    f.definition ILIKE '%journal_type%'
    OR f.definition ILIKE '%period_id%'
  )
ORDER BY s.calls DESC, f.nspname, f.proname, f.identity_arguments;

-- 09. Column-bound and body-text dependencies that block/drop or fail at runtime.
SELECT
  'function_body' AS dependency_kind,
  n.nspname AS schema_name,
  p.proname AS object_name,
  pg_get_function_identity_arguments(p.oid) AS identity_arguments,
  md5(pg_get_functiondef(p.oid)) AS definition_md5,
  pg_get_functiondef(p.oid) ILIKE '%journal_type%' AS journal_type_match,
  pg_get_functiondef(p.oid) ILIKE '%period_id%' AS period_id_match
FROM pg_proc p
JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE p.prokind = 'f'
  AND n.nspname NOT IN ('pg_catalog', 'information_schema')
  AND (
    pg_get_functiondef(p.oid) ILIKE '%journal_type%'
    OR pg_get_functiondef(p.oid) ILIKE '%period_id%'
  )
UNION ALL
SELECT
  CASE c.relkind
    WHEN 'v' THEN 'view'
    WHEN 'm' THEN 'matview'
  END,
  n.nspname,
  c.relname,
  NULL,
  md5(pg_get_viewdef(c.oid, true)),
  pg_get_viewdef(c.oid, true) ILIKE '%journal_type%',
  pg_get_viewdef(c.oid, true) ILIKE '%period_id%'
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE c.relkind IN ('v', 'm')
  AND n.nspname NOT IN ('pg_catalog', 'information_schema')
  AND (
    pg_get_viewdef(c.oid, true) ILIKE '%journal_type%'
    OR pg_get_viewdef(c.oid, true) ILIKE '%period_id%'
  )
ORDER BY dependency_kind, schema_name, object_name, identity_arguments;

-- 10. DB-observable Edge pointers, without URLs, tokens, or source bodies.
SELECT
  'cron' AS source_kind,
  count(*) AS pointer_count
FROM cron.job
WHERE command ILIKE '%functions/v1/%'
UNION ALL
SELECT
  'function_body',
  count(*)
FROM pg_proc p
JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE p.prokind = 'f'
  AND n.nspname NOT IN ('pg_catalog', 'information_schema')
  AND p.prosrc ILIKE '%functions/v1/%'
UNION ALL
SELECT
  'hook_rows',
  count(*)
FROM supabase_functions.hooks;

-- 11. Secret-literal detector. Never return the function body or credential.
SELECT
  n.nspname AS schema_name,
  p.proname AS function_name,
  pg_get_function_identity_arguments(p.oid) AS identity_arguments,
  md5(pg_get_functiondef(p.oid)) AS definition_md5,
  p.prosrc ILIKE '%authorization%' AS has_authorization_literal,
  p.prosrc ILIKE '%bearer %' AS has_bearer_literal,
  p.prosrc ILIKE '%functions/v1/%' AS calls_edge_url
FROM pg_proc p
JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE p.prokind = 'f'
  AND n.nspname NOT IN ('pg_catalog', 'information_schema')
  AND (
    p.prosrc ILIKE '%bearer %'
    OR p.prosrc ILIKE '%authorization%'
  )
ORDER BY n.nspname, p.proname, identity_arguments;

-- 12. Journal/domain function runtime counters. A zero is not lifetime proof.
WITH targets(schema_name, function_name) AS (
  VALUES
    ('public', 'insert_journal_with_everything_utc'),
    ('public', 'insert_journal_system'),
    ('private', '_journal_write_core'),
    ('public', 'create_mirror_journal_for_counterparty_utc'),
    ('public', 'cancel_journal_with_everything_utc'),
    ('public', 'create_debt_record'),
    ('public', 'fn_recover_journal_debt'),
    ('public', 'post_due_prepaid_amortization'),
    ('public', 'terminate_prepaid_rent'),
    ('public', 'create_deferred_expense'),
    ('public', 'post_due_deferred_amortization'),
    ('public', 'insert_employee_record_salary'),
    ('public', 'insert_salary_with_journals'),
    ('public', 'pay_employee_salary_all'),
    ('public', 'create_fixed_asset_record'),
    ('public', 'dispose_fixed_asset'),
    ('public', 'impair_fixed_asset'),
    ('public', 'post_due_depreciation'),
    ('public', 'process_all_depreciation'),
    ('public', 'fn_recover_journal_fixed_asset')
),
functions AS (
  SELECT
    n.nspname AS schema_name,
    p.proname AS function_name,
    pg_get_function_identity_arguments(p.oid) AS identity_arguments,
    md5(p.prosrc) AS source_hash
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  JOIN targets t
    ON t.schema_name = n.nspname
   AND t.function_name = p.proname
),
stats AS (
  SELECT schemaname, funcname, calls, total_time, self_time
  FROM pg_stat_user_functions
)
SELECT
  f.schema_name,
  f.function_name,
  f.identity_arguments,
  f.source_hash,
  coalesce(s.calls, 0) AS tracked_calls,
  coalesce(s.total_time, 0) AS tracked_total_time,
  coalesce(s.self_time, 0) AS tracked_self_time,
  s.funcname IS NOT NULL AS has_stats_row
FROM functions f
LEFT JOIN stats s
  ON s.schemaname = f.schema_name
 AND s.funcname = f.function_name
ORDER BY f.schema_name, f.function_name, f.identity_arguments;

-- 13. Runtime-stat observation window and retention quality.
SELECT
  current_setting('track_functions') AS track_functions,
  pg_postmaster_start_time() AS server_started_at,
  d.stats_reset AS database_stats_reset,
  s.stats_reset AS statement_stats_reset,
  s.dealloc AS statement_entries_deallocated,
  EXISTS (
    SELECT 1
    FROM pg_extension
    WHERE extname = 'pg_stat_statements'
  ) AS statement_stats_installed
FROM pg_stat_database d
CROSS JOIN pg_stat_statements_info s
WHERE d.datname = current_database();
