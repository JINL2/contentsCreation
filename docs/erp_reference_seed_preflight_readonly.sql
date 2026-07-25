/*
  Storebase ERP reference seed / SSOT preflight — READ ONLY

  Scope:
    - public.journal_detail_types
    - public.erp_event_catalog
    - public.integrity_check_registry

  Returns metadata, counts, and hashes only. Run inside a REPEATABLE READ
  READ ONLY transaction when preserving release evidence.
*/

-- 01. Relation existence and protection metadata.
SELECT
  n.nspname AS table_schema,
  c.relname AS table_name,
  c.relkind,
  c.relrowsecurity AS rls_enabled,
  c.relforcerowsecurity AS rls_forced,
  c.reltuples::bigint AS estimated_rows
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = 'public'
  AND c.relname IN (
    'journal_detail_types',
    'erp_event_catalog',
    'integrity_check_registry'
  )
ORDER BY c.relname;

-- 02. Column contract, including dropped-slot schema-churn evidence.
SELECT
  a.attrelid::regclass::text AS table_name,
  a.attnum,
  a.attname AS column_name,
  a.attisdropped,
  CASE
    WHEN a.attisdropped THEN NULL
    ELSE format_type(a.atttypid, a.atttypmod)
  END AS data_type,
  CASE WHEN a.attisdropped THEN NULL ELSE a.attnotnull END AS not_null
FROM pg_attribute a
WHERE a.attrelid IN (
    'public.journal_detail_types'::regclass,
    'public.erp_event_catalog'::regclass,
    'public.integrity_check_registry'::regclass
  )
  AND a.attnum > 0
ORDER BY a.attrelid::regclass::text, a.attnum;

-- 03. PK/FK/CHECK contract.
SELECT
  con.conrelid::regclass::text AS table_name,
  con.conname,
  con.contype,
  pg_get_constraintdef(con.oid, true) AS definition
FROM pg_constraint con
WHERE con.conrelid IN (
    'public.journal_detail_types'::regclass,
    'public.erp_event_catalog'::regclass,
    'public.integrity_check_registry'::regclass
  )
ORDER BY con.conrelid::regclass::text, con.contype, con.conname;

-- 04. Deterministic content fingerprints. created_at is deployment metadata.
-- The canonical detail seed excludes the duplicate inverse event column.
SELECT
  'journal_detail_types' AS object_name,
  count(*) AS row_count,
  md5(string_agg(
    md5((to_jsonb(t) - 'created_at')::text),
    E'\n' ORDER BY kind
  )) AS physical_rowset_hash,
  md5(string_agg(
    md5((to_jsonb(t) - ARRAY['created_at', 'erp_event_kind'])::text),
    E'\n' ORDER BY kind
  )) AS canonical_seed_hash
FROM public.journal_detail_types t

UNION ALL

SELECT
  'erp_event_catalog',
  count(*),
  md5(string_agg(
    md5((to_jsonb(t) - 'created_at')::text),
    E'\n' ORDER BY erp_event_kind
  )),
  md5(string_agg(
    md5((to_jsonb(t) - 'created_at')::text),
    E'\n' ORDER BY erp_event_kind
  ))
FROM public.erp_event_catalog t

UNION ALL

SELECT
  'integrity_check_registry',
  count(*),
  md5(string_agg(
    md5((to_jsonb(t) - 'created_at')::text),
    E'\n' ORDER BY check_id
  )),
  md5(string_agg(
    md5((to_jsonb(t) - 'created_at')::text),
    E'\n' ORDER BY check_id
  ))
FROM public.integrity_check_registry t;

-- 05. Event/detail ownership and 1:N relationship health.
SELECT
  (SELECT count(*) FROM public.journal_detail_types)
    AS detail_type_rows,
  (
    SELECT count(*) FROM public.journal_detail_types WHERE is_active
  ) AS active_detail_type_rows,
  (
    SELECT count(*)
    FROM public.journal_detail_types
    WHERE erp_event_kind IS NOT NULL
  ) AS duplicate_inverse_values,
  (SELECT count(*) FROM public.erp_event_catalog) AS event_catalog_rows,
  (
    SELECT count(*) FROM public.erp_event_catalog WHERE is_active
  ) AS active_event_catalog_rows,
  (
    SELECT count(*)
    FROM public.erp_event_catalog e
    LEFT JOIN public.journal_detail_types d
      ON d.kind = e.journal_detail_type
    WHERE d.kind IS NULL
  ) AS orphan_event_detail_refs,
  (
    SELECT count(*)
    FROM public.journal_detail_types d
    WHERE d.erp_event_kind IS NOT NULL
      AND NOT EXISTS (
        SELECT 1
        FROM public.erp_event_catalog e
        WHERE e.erp_event_kind = d.erp_event_kind
          AND e.journal_detail_type = d.kind
      )
  ) AS inverse_values_without_catalog_match,
  (
    SELECT count(*)
    FROM public.erp_event_catalog e
    JOIN public.journal_detail_types d
      ON d.kind = e.journal_detail_type
    WHERE d.erp_event_kind IS DISTINCT FROM e.erp_event_kind
  ) AS catalog_rows_not_represented_by_inverse,
  (
    SELECT count(*)
    FROM (
      SELECT journal_detail_type
      FROM public.erp_event_catalog
      GROUP BY journal_detail_type
      HAVING count(*) > 1
    ) multi
  ) AS detail_types_with_multiple_events,
  (
    SELECT count(*)
    FROM (
      SELECT erp_event_kind
      FROM public.erp_event_catalog
      GROUP BY erp_event_kind
      HAVING count(*) > 1
    ) dup
  ) AS duplicate_event_keys;

-- 06. Registry code-as-data and transitive legacy-view dependencies.
WITH legacy_views AS (
  SELECT viewname, definition
  FROM pg_views
  WHERE schemaname = 'public'
    AND lower(definition) ~ '\mjournal_type\M'
),
registry_edges AS (
  SELECT
    r.check_id,
    v.viewname,
    md5(r.count_sql) AS count_sql_hash,
    md5(v.definition) AS view_definition_hash
  FROM public.integrity_check_registry r
  JOIN legacy_views v
    ON lower(r.count_sql) LIKE '%' || lower(v.viewname) || '%'
)
SELECT
  (SELECT count(*) FROM public.integrity_check_registry)
    AS integrity_checks,
  (
    SELECT count(*)
    FROM public.integrity_check_registry
    WHERE enabled
  ) AS enabled_integrity_checks,
  (
    SELECT count(*)
    FROM public.integrity_check_registry
    WHERE is_baseline
  ) AS baseline_integrity_checks,
  (
    SELECT count(*)
    FROM public.integrity_check_registry
    WHERE lower(count_sql) ~ '\mjournal_type\M'
  ) AS direct_legacy_column_refs,
  count(*) AS registry_to_legacy_view_edges,
  count(DISTINCT check_id) AS affected_checks,
  count(DISTINCT viewname) AS affected_legacy_views
FROM registry_edges;

-- 07. Application routine consumers. Definition text is not returned.
WITH app_routines AS (
  SELECT
    n.nspname AS routine_schema,
    p.proname AS routine_name,
    pg_get_function_identity_arguments(p.oid) AS identity_arguments,
    lower(pg_get_functiondef(p.oid)) AS definition
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE p.prokind IN ('f', 'p')
    AND n.nspname IN ('public', 'private')
    AND NOT EXISTS (
      SELECT 1
      FROM pg_depend d
      WHERE d.classid = 'pg_proc'::regclass
        AND d.objid = p.oid
        AND d.refclassid = 'pg_extension'::regclass
        AND d.deptype = 'e'
    )
)
SELECT
  routine_schema,
  routine_name,
  identity_arguments,
  definition LIKE '%journal_detail_types%' AS detail_types_ref,
  definition LIKE '%erp_event_catalog%' AS event_catalog_ref,
  definition LIKE '%integrity_check_registry%' AS integrity_registry_ref,
  md5(definition) AS definition_hash
FROM app_routines
WHERE definition LIKE '%journal_detail_types%'
   OR definition LIKE '%erp_event_catalog%'
   OR definition LIKE '%integrity_check_registry%'
ORDER BY routine_schema, routine_name, identity_arguments;

-- 08. Remote migration-history coverage. Zero means the new baseline/seed
-- must supply that current object independently of historic replay.
SELECT
  count(*) FILTER (
    WHERE lower(array_to_string(statements, E'\n'))
      LIKE '%journal_detail_types%'
  ) AS detail_type_histories,
  count(*) FILTER (
    WHERE lower(array_to_string(statements, E'\n'))
      LIKE '%erp_event_catalog%'
  ) AS event_catalog_histories,
  count(*) FILTER (
    WHERE lower(array_to_string(statements, E'\n'))
      LIKE '%integrity_check_registry%'
  ) AS integrity_registry_histories
FROM supabase_migrations.schema_migrations;

