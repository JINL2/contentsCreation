/*
  Storebase ERP journal dependency DAG preflight — READ ONLY

  Purpose
  -------
  Freeze every hard and soft dependency that must be migrated before
  public.journal_entries.journal_type can be dropped.

  Safety
  ------
  Every executable statement is SELECT or WITH ... SELECT.
  Run all statements in one REPEATABLE READ, READ ONLY transaction supplied
  by the operator. Never replace the final DROP gate with CASCADE.
*/

-- 01. Column contract: type, nullability, default, comment, and position.
SELECT
  n.nspname AS table_schema,
  c.relname AS table_name,
  a.attname AS column_name,
  a.attnum AS ordinal_position,
  pg_catalog.format_type(a.atttypid, a.atttypmod) AS data_type,
  a.attnotnull AS not_null,
  pg_get_expr(ad.adbin, ad.adrelid, true) AS default_expression,
  col_description(c.oid, a.attnum) AS column_comment
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
JOIN pg_attribute a ON a.attrelid = c.oid
LEFT JOIN pg_attrdef ad
  ON ad.adrelid = a.attrelid
 AND ad.adnum = a.attnum
WHERE n.nspname = 'public'
  AND c.relname = 'journal_entries'
  AND a.attname IN ('journal_type', 'journal_detail_type')
  AND a.attnum > 0
  AND NOT a.attisdropped
ORDER BY a.attnum;

-- 02. Hard catalog dependencies recorded by pg_depend.
-- These block DROP ... RESTRICT. PL/pgSQL body references usually do not.
WITH target_columns AS (
  SELECT
    c.oid AS table_oid,
    a.attnum,
    a.attname AS column_name
  FROM pg_class c
  JOIN pg_namespace n ON n.oid = c.relnamespace
  JOIN pg_attribute a ON a.attrelid = c.oid
  WHERE n.nspname = 'public'
    AND c.relname = 'journal_entries'
    AND a.attname IN ('journal_type', 'journal_detail_type')
    AND a.attnum > 0
    AND NOT a.attisdropped
)
SELECT
  tc.column_name,
  d.deptype AS dependency_type,
  d.classid::regclass::text AS dependent_catalog,
  pg_describe_object(d.classid, d.objid, d.objsubid)
    AS dependent_object
FROM target_columns tc
JOIN pg_depend d
  ON d.refclassid = 'pg_class'::regclass
 AND d.refobjid = tc.table_oid
 AND d.refobjsubid = tc.attnum
ORDER BY tc.column_name, dependent_catalog, dependent_object;

-- 03. Soft function/procedure dependencies found in stored source text.
-- A zero result is required before contract/drop, even if DROP RESTRICT
-- reports no dependency.
WITH routines AS (
  SELECT
    p.oid,
    n.nspname AS routine_schema,
    p.proname AS routine_name,
    pg_get_function_identity_arguments(p.oid) AS identity_arguments,
    p.prokind,
    lower(pg_get_functiondef(p.oid)) AS definition
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE p.prokind IN ('f', 'p')
    AND n.nspname NOT IN (
      'pg_catalog',
      'information_schema',
      'pg_toast'
    )
)
SELECT
  routine_schema,
  routine_name,
  identity_arguments,
  CASE prokind WHEN 'p' THEN 'procedure' ELSE 'function' END AS routine_kind,
  md5(definition) AS definition_hash,
  definition LIKE '%journal_type%' AS journal_type_signal,
  definition LIKE '%journal_detail_type%' AS detail_type_signal,
  definition LIKE '%insert_journal_with_everything_utc%'
    AS public_writer_signal,
  definition LIKE '%_journal_write_core%' AS core_writer_signal,
  definition ~
    '\m(insert|update|delete)\s+(into\s+|from\s+)?(public\.)?journal_entries\M'
    AS direct_header_dml_signal,
  definition ~
    '\m(insert|update|delete)\s+(into\s+|from\s+)?(public\.)?journal_lines\M'
    AS direct_line_dml_signal
FROM routines
WHERE definition LIKE '%journal_type%'
   OR definition LIKE '%journal_detail_type%'
   OR definition LIKE '%insert_journal_with_everything_utc%'
   OR definition LIKE '%_journal_write_core%'
ORDER BY routine_schema, routine_name, identity_arguments;

-- 04. View/materialized-view dependencies and output contracts.
WITH views AS (
  SELECT
    n.nspname AS view_schema,
    c.relname AS view_name,
    c.relkind,
    lower(pg_get_viewdef(c.oid, true)) AS definition
  FROM pg_class c
  JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE c.relkind IN ('v', 'm')
    AND n.nspname NOT IN (
      'pg_catalog',
      'information_schema',
      'pg_toast'
    )
)
SELECT
  view_schema,
  view_name,
  CASE relkind WHEN 'm' THEN 'materialized_view' ELSE 'view' END AS view_kind,
  md5(definition) AS definition_hash,
  definition LIKE '%journal_type%' AS journal_type_signal,
  definition LIKE '%journal_detail_type%' AS detail_type_signal
FROM views
WHERE definition LIKE '%journal_type%'
   OR definition LIKE '%journal_detail_type%'
ORDER BY view_schema, view_name;

-- 05. Trigger surface, including UPDATE OF column bindings.
SELECT
  tn.nspname AS table_schema,
  tc.relname AS table_name,
  t.tgname AS trigger_name,
  t.tgenabled AS enabled_mode,
  pn.nspname AS function_schema,
  p.proname AS function_name,
  pg_get_function_identity_arguments(p.oid) AS function_arguments,
  md5(pg_get_triggerdef(t.oid, true)) AS trigger_definition_hash,
  pg_get_triggerdef(t.oid, true) ILIKE '%journal_type%'
    AS trigger_binds_journal_type,
  pg_get_triggerdef(t.oid, true) ILIKE '%journal_detail_type%'
    AS trigger_binds_detail_type,
  lower(p.prosrc) LIKE '%journal_type%' AS body_reads_journal_type,
  lower(p.prosrc) LIKE '%journal_detail_type%' AS body_reads_detail_type
FROM pg_trigger t
JOIN pg_class tc ON tc.oid = t.tgrelid
JOIN pg_namespace tn ON tn.oid = tc.relnamespace
JOIN pg_proc p ON p.oid = t.tgfoid
JOIN pg_namespace pn ON pn.oid = p.pronamespace
WHERE NOT t.tgisinternal
  AND tn.nspname = 'public'
  AND tc.relname IN ('journal_entries', 'journal_lines')
ORDER BY tc.relname, t.tgname;

-- 06. Constraint, index, policy, and default surface.
WITH relation AS (
  SELECT c.oid
  FROM pg_class c
  JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE n.nspname = 'public'
    AND c.relname = 'journal_entries'
),
objects AS (
  SELECT
    'constraint'::text AS object_kind,
    con.conname AS object_name,
    pg_get_constraintdef(con.oid, true) AS definition
  FROM relation r
  JOIN pg_constraint con ON con.conrelid = r.oid

  UNION ALL

  SELECT
    'index',
    i.relname,
    pg_get_indexdef(i.oid)
  FROM relation r
  JOIN pg_index x ON x.indrelid = r.oid
  JOIN pg_class i ON i.oid = x.indexrelid

  UNION ALL

  SELECT
    'policy',
    pol.polname,
    concat_ws(
      ' ',
      pg_get_expr(pol.polqual, pol.polrelid, true),
      pg_get_expr(pol.polwithcheck, pol.polrelid, true)
    )
  FROM relation r
  JOIN pg_policy pol ON pol.polrelid = r.oid

  UNION ALL

  SELECT
    'default',
    a.attname,
    pg_get_expr(ad.adbin, ad.adrelid, true)
  FROM relation r
  JOIN pg_attribute a ON a.attrelid = r.oid
  JOIN pg_attrdef ad
    ON ad.adrelid = a.attrelid
   AND ad.adnum = a.attnum
)
SELECT
  object_kind,
  object_name,
  md5(coalesce(definition, '')) AS definition_hash,
  lower(coalesce(definition, '')) LIKE '%journal_type%'
    AS journal_type_signal,
  lower(coalesce(definition, '')) LIKE '%journal_detail_type%'
    AS detail_type_signal
FROM objects
WHERE lower(coalesce(definition, '')) LIKE '%journal_type%'
   OR lower(coalesce(definition, '')) LIKE '%journal_detail_type%'
ORDER BY object_kind, object_name;

-- 07. Dynamic/name-only dependencies held by integrity_check_registry.
-- These are invisible to pg_depend and can break after a view rename/drop.
SELECT
  check_id,
  category,
  severity,
  enabled,
  is_baseline,
  md5(count_sql) AS count_sql_hash,
  lower(count_sql) LIKE '%journal_type%' AS journal_type_signal,
  lower(count_sql) LIKE '%journal_detail_type%' AS detail_type_signal,
  lower(count_sql) LIKE '%v_integrity_%' AS integrity_view_signal
FROM public.integrity_check_registry
WHERE lower(count_sql) LIKE '%journal%'
   OR lower(count_sql) LIKE '%v_integrity_%'
ORDER BY sort_order, check_id;

-- 08. Cron dependencies. Do not update cron.job directly.
SELECT
  jobid,
  jobname,
  schedule,
  active,
  md5(command) AS command_hash,
  lower(command) LIKE '%run_year_end_closing_cron%'
    AS year_end_closing_signal,
  lower(command) LIKE '%fn_integrity_journal_check_run%'
    AS integrity_runner_signal,
  lower(command) LIKE '%post_due_depreciation%'
    AS depreciation_signal,
  lower(command) LIKE '%journal_type%' AS journal_type_signal
FROM cron.job
WHERE lower(command) ~
  '(journal|closing|depreciat|integrity)'
ORDER BY jobid;

-- 09. Known call edges. Text matching is a soft edge and must be reviewed.
WITH routines AS (
  SELECT
    n.nspname AS caller_schema,
    p.proname AS caller_name,
    pg_get_function_identity_arguments(p.oid) AS caller_arguments,
    lower(pg_get_functiondef(p.oid)) AS definition
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE p.prokind IN ('f', 'p')
    AND n.nspname IN ('public', 'private')
),
callees(callee_schema, callee_name) AS (
  VALUES
    ('public', 'insert_journal_with_everything_utc'),
    ('private', '_journal_write_core'),
    ('public', 'insert_journal_system'),
    ('public', 'run_owner_withdrawal_closing'),
    ('public', 'fn_integrity_journal_check_run'),
    ('public', 'post_due_depreciation')
)
SELECT
  r.caller_schema,
  r.caller_name,
  r.caller_arguments,
  c.callee_schema,
  c.callee_name
FROM routines r
CROSS JOIN callees c
WHERE r.definition LIKE '%' || lower(c.callee_name) || '%'
  AND NOT (
    r.caller_schema = c.callee_schema
    AND r.caller_name = c.callee_name
  )
ORDER BY
  c.callee_schema,
  c.callee_name,
  r.caller_schema,
  r.caller_name,
  r.caller_arguments;

-- 10. Active data semantic matrix. Aggregate counts only; no business row
-- identifiers or free text are returned.
SELECT
  coalesce(journal_type, '∅') AS legacy_journal_type,
  coalesce(journal_detail_type, '∅') AS detail_type,
  coalesce(erp_event_kind, '∅') AS event_kind,
  coalesce(source_ref_type, '∅') AS source_ref_type,
  count(*) AS journal_count,
  count(*) FILTER (WHERE period_id IS NULL) AS null_period_count,
  count(*) FILTER (WHERE store_id IS NULL) AS null_header_store_count
FROM public.journal_entries
WHERE NOT is_deleted
GROUP BY
  journal_type,
  journal_detail_type,
  erp_event_kind,
  source_ref_type
ORDER BY
  legacy_journal_type,
  detail_type,
  event_kind,
  source_ref_type;

-- 11. Final contract/drop gate. Every reference/unresolved count must be zero.
-- Existing non-null legacy values are informational; do not UPDATE historical
-- or active journals merely to make the column null before DROP.
WITH routine_refs AS (
  SELECT count(*)::bigint AS n
  FROM pg_proc p
  JOIN pg_namespace ns ON ns.oid = p.pronamespace
  WHERE p.prokind IN ('f', 'p')
    AND ns.nspname NOT IN (
      'pg_catalog',
      'information_schema',
      'pg_toast'
    )
    AND pg_get_functiondef(p.oid) ILIKE '%journal_type%'
),
view_refs AS (
  SELECT count(*)::bigint AS n
  FROM pg_class c
  JOIN pg_namespace ns ON ns.oid = c.relnamespace
  WHERE c.relkind IN ('v', 'm')
    AND ns.nspname NOT IN (
      'pg_catalog',
      'information_schema',
      'pg_toast'
    )
    AND pg_get_viewdef(c.oid, true) ILIKE '%journal_type%'
),
trigger_refs AS (
  SELECT count(*)::bigint AS n
  FROM pg_trigger t
  JOIN pg_class c ON c.oid = t.tgrelid
  JOIN pg_namespace ns ON ns.oid = c.relnamespace
  JOIN pg_proc p ON p.oid = t.tgfoid
  WHERE NOT t.tgisinternal
    AND (
      pg_get_triggerdef(t.oid, true) ILIKE '%journal_type%'
      OR p.prosrc ILIKE '%journal_type%'
    )
),
registry_refs AS (
  SELECT count(*)::bigint AS n
  FROM public.integrity_check_registry
  WHERE count_sql ILIKE '%journal_type%'
),
registry_view_names AS (
  SELECT
    r.check_id,
    lower(m.captured[1]) AS view_name
  FROM public.integrity_check_registry r
  CROSS JOIN LATERAL regexp_matches(
    r.count_sql,
    '\m(v_integrity_[a-zA-Z0-9_]+)\M',
    'g'
  ) AS m(captured)
),
registry_missing_views AS (
  SELECT count(*)::bigint AS n
  FROM registry_view_names
  WHERE to_regclass(format('public.%I', view_name)) IS NULL
),
registry_legacy_views AS (
  SELECT count(*)::bigint AS n
  FROM registry_view_names rv
  JOIN pg_class c ON c.relname = rv.view_name
  JOIN pg_namespace ns
    ON ns.oid = c.relnamespace
   AND ns.nspname = 'public'
  WHERE c.relkind IN ('v', 'm')
    AND pg_get_viewdef(c.oid, true) ILIKE '%journal_type%'
),
cron_refs AS (
  SELECT count(*)::bigint AS n
  FROM cron.job
  WHERE command ILIKE '%journal_type%'
),
active_legacy_values AS (
  SELECT count(*)::bigint AS n
  FROM public.journal_entries
  WHERE NOT is_deleted
    AND journal_type IS NOT NULL
),
active_legacy_without_detail AS (
  SELECT count(*)::bigint AS n
  FROM public.journal_entries
  WHERE NOT is_deleted
    AND journal_type IS NOT NULL
    AND journal_detail_type IS NULL
),
active_missing_detail AS (
  SELECT count(*)::bigint AS n
  FROM public.journal_entries
  WHERE NOT is_deleted
    AND journal_detail_type IS NULL
)
SELECT 'routine_legacy_refs' AS gate, n, n = 0 AS passed FROM routine_refs
UNION ALL
SELECT 'view_legacy_refs', n, n = 0 FROM view_refs
UNION ALL
SELECT 'trigger_legacy_refs', n, n = 0 FROM trigger_refs
UNION ALL
SELECT 'integrity_registry_legacy_refs', n, n = 0 FROM registry_refs
UNION ALL
SELECT 'integrity_registry_missing_views', n, n = 0
FROM registry_missing_views
UNION ALL
SELECT 'integrity_registry_legacy_views', n, n = 0
FROM registry_legacy_views
UNION ALL
SELECT 'cron_direct_legacy_refs', n, n = 0 FROM cron_refs
UNION ALL
SELECT 'active_legacy_without_detail', n, n = 0
FROM active_legacy_without_detail
UNION ALL
SELECT 'active_missing_detail', n, n = 0 FROM active_missing_detail
UNION ALL
SELECT 'info_active_legacy_values', n, true FROM active_legacy_values
ORDER BY gate;
