/*
  ERP journal schedule occurrence and fixed-asset preflight — READ ONLY

  Every executable statement is SELECT or WITH ... SELECT.
  Run all statements in one REPEATABLE READ, READ ONLY transaction.
*/

-- 01. scheduled_journal_posting structural hashes.
WITH relation AS (
  SELECT c.oid
  FROM pg_class c
  JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE n.nspname = 'public'
    AND c.relname = 'scheduled_journal_posting'
    AND c.relkind IN ('r', 'p')
),
columns AS (
  SELECT
    md5(
      string_agg(
        a.attnum::text || ':' || a.attname || ':'
          || pg_catalog.format_type(a.atttypid, a.atttypmod)
          || ':' || a.attnotnull::text,
        E'\n'
        ORDER BY a.attnum
      )
    ) AS column_hash
  FROM relation r
  JOIN pg_attribute a ON a.attrelid = r.oid
  WHERE a.attnum > 0 AND NOT a.attisdropped
),
constraints AS (
  SELECT
    md5(
      string_agg(
        c.conname || ':' || pg_get_constraintdef(c.oid, true),
        E'\n'
        ORDER BY c.conname
      )
    ) AS constraint_hash
  FROM relation r
  JOIN pg_constraint c ON c.conrelid = r.oid
),
indexes AS (
  SELECT
    md5(
      string_agg(
        i.relname || ':' || pg_get_indexdef(i.oid),
        E'\n'
        ORDER BY i.relname
      )
    ) AS index_hash
  FROM relation r
  JOIN pg_index x ON x.indrelid = r.oid
  JOIN pg_class i ON i.oid = x.indexrelid
)
SELECT *
FROM columns
CROSS JOIN constraints
CROSS JOIN indexes;

-- 02. Schedule rows, amounts, and journal linkage by allowed type.
WITH allowed(schedule_type) AS (
  VALUES
    ('depreciation'),
    ('prepaid_amortization'),
    ('deferred_expense')
)
SELECT
  a.schedule_type,
  count(s.schedule_id) AS schedule_rows,
  coalesce(sum(s.amount), 0::numeric) AS amount_total,
  count(s.schedule_id) FILTER (WHERE s.journal_id IS NULL) AS null_journal_id,
  count(s.schedule_id) FILTER (
    WHERE s.journal_id IS NOT NULL AND je.journal_id IS NULL
  ) AS missing_journal,
  count(s.schedule_id) FILTER (
    WHERE s.journal_id IS NOT NULL AND coalesce(je.is_deleted, false)
  ) AS deleted_journal
FROM allowed a
LEFT JOIN public.scheduled_journal_posting s
  ON s.schedule_type = a.schedule_type
LEFT JOIN public.journal_entries je ON je.journal_id = s.journal_id
GROUP BY a.schedule_type
ORDER BY a.schedule_type;

-- 03. Inferred schedule-source mapping and ownership.
WITH mapped AS (
  SELECT
    s.schedule_type,
    s.schedule_id,
    s.journal_id,
    f.asset_id AS source_id,
    f.company_id AS source_company_id
  FROM public.scheduled_journal_posting s
  LEFT JOIN public.fixed_assets f ON f.asset_id = s.schedule_id
  WHERE s.schedule_type = 'depreciation'

  UNION ALL

  SELECT
    s.schedule_type,
    s.schedule_id,
    s.journal_id,
    p.prepaid_id,
    p.company_id
  FROM public.scheduled_journal_posting s
  LEFT JOIN public.prepaid_rent p ON p.prepaid_id = s.schedule_id
  WHERE s.schedule_type = 'prepaid_amortization'

  UNION ALL

  SELECT
    s.schedule_type,
    s.schedule_id,
    s.journal_id,
    d.deferred_id,
    d.company_id
  FROM public.scheduled_journal_posting s
  LEFT JOIN public.deferred_expense d ON d.deferred_id = s.schedule_id
  WHERE s.schedule_type = 'deferred_expense'
)
SELECT
  m.schedule_type,
  count(*) AS schedule_rows,
  count(*) FILTER (WHERE m.source_id IS NULL) AS missing_source,
  count(*) FILTER (
    WHERE m.source_id IS NOT NULL
      AND je.company_id IS DISTINCT FROM m.source_company_id
  ) AS cross_company,
  count(*) FILTER (
    WHERE je.source_ref_id = m.schedule_id
  ) AS journal_source_ref_equals_schedule_id,
  count(*) FILTER (WHERE je.source_ref_id IS NULL) AS journal_source_ref_null
FROM mapped m
LEFT JOIN public.journal_entries je ON je.journal_id = m.journal_id
GROUP BY m.schedule_type
ORDER BY m.schedule_type;

-- 04. PK duplicate and cross-type occurrence collision signals.
WITH duplicate_keys AS (
  SELECT schedule_type, schedule_id, period_month, count(*) AS row_count
  FROM public.scheduled_journal_posting
  GROUP BY schedule_type, schedule_id, period_month
  HAVING count(*) > 1
),
cross_type AS (
  SELECT
    schedule_id,
    period_month,
    count(DISTINCT schedule_type) AS type_count,
    count(*) AS row_count
  FROM public.scheduled_journal_posting
  GROUP BY schedule_id, period_month
  HAVING count(DISTINCT schedule_type) > 1
)
SELECT
  (SELECT count(*) FROM duplicate_keys) AS duplicate_key_groups,
  (
    SELECT coalesce(sum(row_count - 1), 0)
    FROM duplicate_keys
  ) AS duplicate_rows_beyond_first,
  (SELECT count(*) FROM cross_type) AS cross_type_collision_groups,
  (
    SELECT coalesce(sum(row_count), 0)
    FROM cross_type
  ) AS cross_type_collision_rows;

-- 05. Fixed-asset disposal-journal relationship cohort.
WITH linked AS (
  SELECT
    f.asset_id,
    f.company_id,
    f.disposal_journal_id,
    je.journal_id,
    je.company_id AS journal_company_id,
    je.is_deleted
  FROM public.fixed_assets f
  LEFT JOIN public.journal_entries je
    ON je.journal_id = f.disposal_journal_id
),
duplicates AS (
  SELECT disposal_journal_id, count(*) AS row_count
  FROM public.fixed_assets
  WHERE disposal_journal_id IS NOT NULL
  GROUP BY disposal_journal_id
  HAVING count(*) > 1
)
SELECT
  count(*) AS asset_rows,
  count(*) FILTER (WHERE disposal_journal_id IS NOT NULL) AS linked_rows,
  count(*) FILTER (
    WHERE disposal_journal_id IS NOT NULL AND journal_id IS NULL
  ) AS missing_journal,
  count(*) FILTER (
    WHERE disposal_journal_id IS NOT NULL
      AND coalesce(is_deleted, false)
  ) AS deleted_journal,
  count(*) FILTER (
    WHERE disposal_journal_id IS NOT NULL
      AND journal_company_id IS DISTINCT FROM company_id
  ) AS cross_company,
  (SELECT count(*) FROM duplicates) AS duplicate_groups,
  (
    SELECT coalesce(sum(row_count - 1), 0)
    FROM duplicates
  ) AS duplicate_rows_beyond_first
FROM linked;

-- 06. Deferred source identity cohort.
WITH source_groups AS (
  SELECT source_ref_id, count(*) AS row_count
  FROM public.deferred_expense
  WHERE source_ref_id IS NOT NULL
  GROUP BY source_ref_id
),
matched AS (
  SELECT
    d.deferred_id,
    d.company_id,
    d.source_ref_id,
    count(je.journal_id) AS journal_matches,
    count(je.journal_id) FILTER (WHERE je.is_deleted) AS deleted_matches,
    count(je.journal_id) FILTER (
      WHERE je.company_id IS DISTINCT FROM d.company_id
    ) AS cross_company_matches
  FROM public.deferred_expense d
  LEFT JOIN public.journal_entries je
    ON je.source_ref_id = d.source_ref_id
  GROUP BY d.deferred_id, d.company_id, d.source_ref_id
)
SELECT
  count(*) AS deferred_rows,
  count(*) FILTER (WHERE source_ref_id IS NULL) AS null_source_ref,
  count(*) FILTER (WHERE source_ref_id IS NOT NULL) AS nonnull_source_ref,
  (
    SELECT count(*)
    FROM source_groups
    WHERE row_count > 1
  ) AS duplicate_source_groups,
  (
    SELECT coalesce(sum(row_count - 1), 0)
    FROM source_groups
    WHERE row_count > 1
  ) AS duplicate_rows_beyond_first,
  count(*) FILTER (
    WHERE source_ref_id IS NOT NULL AND journal_matches = 0
  ) AS missing_journal_match,
  count(*) FILTER (WHERE journal_matches > 1) AS multiple_journal_matches,
  coalesce(sum(deleted_matches), 0) AS deleted_journal_matches,
  coalesce(sum(cross_company_matches), 0) AS cross_company_matches
FROM matched;

-- 07. Accumulated-depreciation projection hashes and row counts.
SELECT
  'v_depreciation_summary'::text AS object_name,
  md5(pg_get_viewdef('public.v_depreciation_summary'::regclass, true))
    AS definition_hash,
  (SELECT count(*) FROM public.v_depreciation_summary) AS row_count

UNION ALL

SELECT
  'v_depreciation_schedule',
  md5(pg_get_viewdef('public.v_depreciation_schedule'::regclass, true)),
  (SELECT count(*) FROM public.v_depreciation_schedule)

UNION ALL

SELECT
  'v_fa_over_depreciated',
  md5(pg_get_viewdef('public.v_fa_over_depreciated'::regclass, true)),
  (SELECT count(*) FROM public.v_fa_over_depreciated)

UNION ALL

SELECT
  'v_monthly_depreciation_summary',
  md5(
    pg_get_viewdef(
      'public.v_monthly_depreciation_summary'::regclass,
      true
    )
  ),
  (SELECT count(*) FROM public.v_monthly_depreciation_summary)
ORDER BY object_name;

-- 08. Fixed-asset linkage surface. Accumulated value is derived, not stored.
SELECT
  (SELECT count(*) FROM public.fixed_assets) AS fixed_asset_rows,
  (
    SELECT count(*)
    FROM public.fixed_assets
    WHERE related_journal_line_id IS NOT NULL
  ) AS acquisition_link_rows,
  (
    SELECT count(*)
    FROM public.journal_lines
    WHERE fixed_asset_id IS NOT NULL
  ) AS all_fixed_asset_line_rows,
  (
    SELECT count(*)
    FROM public.journal_lines
    WHERE fixed_asset_id IS NOT NULL
      AND is_deleted = false
  ) AS active_fixed_asset_line_rows,
  (
    SELECT count(DISTINCT fixed_asset_id)
    FROM public.journal_lines
    WHERE fixed_asset_id IS NOT NULL
      AND is_deleted = false
  ) AS active_fixed_assets_on_lines,
  (
    SELECT count(*)
    FROM public.recurring_journal_lines
    WHERE fixed_asset_id IS NOT NULL
  ) AS recurring_fixed_asset_line_rows,
  (
    SELECT count(DISTINCT fixed_asset_id)
    FROM public.recurring_journal_lines
    WHERE fixed_asset_id IS NOT NULL
  ) AS recurring_fixed_assets;
