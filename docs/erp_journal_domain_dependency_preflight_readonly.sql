/*
  ERP journal domain semantic dependency preflight — READ ONLY

  Every executable statement is SELECT or WITH ... SELECT.
  Run all statements in one REPEATABLE READ, READ ONLY transaction.
  Function bodies are represented by hashes and behavioral flags.
*/

-- 01. Structural hashes for domain and identity tables.
WITH target_tables(table_name) AS (
  VALUES
    ('debts_receivable'),
    ('debt_payments'),
    ('prepaid_rent'),
    ('deferred_expense'),
    ('employee_record_salary'),
    ('fixed_assets'),
    ('asset_impairments'),
    ('depreciation_process_log'),
    ('scheduled_journal_posting')
),
relations AS (
  SELECT c.oid, c.relname
  FROM target_tables t
  JOIN pg_class c ON c.relname = t.table_name
  JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE n.nspname = 'public'
    AND c.relkind IN ('r', 'p')
),
columns AS (
  SELECT
    r.oid,
    md5(
      string_agg(
        a.attname || ':' || pg_catalog.format_type(a.atttypid, a.atttypmod)
          || ':' || a.attnotnull::text,
        E'\n'
        ORDER BY a.attnum
      )
    ) AS column_hash
  FROM relations r
  JOIN pg_attribute a ON a.attrelid = r.oid
  WHERE a.attnum > 0 AND NOT a.attisdropped
  GROUP BY r.oid
),
constraints AS (
  SELECT
    r.oid,
    md5(
      coalesce(
        string_agg(
          c.conname || ':' || pg_get_constraintdef(c.oid, true),
          E'\n'
          ORDER BY c.conname
        ),
        ''
      )
    ) AS constraint_hash
  FROM relations r
  LEFT JOIN pg_constraint c ON c.conrelid = r.oid
  GROUP BY r.oid
),
indexes AS (
  SELECT
    r.oid,
    md5(
      coalesce(
        string_agg(
          i.relname || ':' || pg_get_indexdef(i.oid),
          E'\n'
          ORDER BY i.relname
        ),
        ''
      )
    ) AS index_hash
  FROM relations r
  LEFT JOIN pg_index x ON x.indrelid = r.oid
  LEFT JOIN pg_class i ON i.oid = x.indexrelid
  GROUP BY r.oid
)
SELECT
  r.relname AS table_name,
  c.column_hash,
  k.constraint_hash,
  i.index_hash
FROM relations r
JOIN columns c USING (oid)
JOIN constraints k USING (oid)
JOIN indexes i USING (oid)
ORDER BY r.relname;

-- 02. Domain foreign-key graph.
WITH target_tables(table_name) AS (
  VALUES
    ('debts_receivable'),
    ('debt_payments'),
    ('prepaid_rent'),
    ('deferred_expense'),
    ('employee_record_salary'),
    ('fixed_assets'),
    ('asset_impairments'),
    ('depreciation_process_log'),
    ('journal_lines'),
    ('journal_entries')
)
SELECT
  src.relname AS source_table,
  con.conname AS constraint_name,
  pg_get_constraintdef(con.oid, true) AS definition,
  dst.relname AS target_table
FROM pg_constraint con
JOIN pg_class src ON src.oid = con.conrelid
JOIN pg_namespace srcn ON srcn.oid = src.relnamespace
JOIN pg_class dst ON dst.oid = con.confrelid
WHERE con.contype = 'f'
  AND srcn.nspname = 'public'
  AND (
    src.relname IN (SELECT table_name FROM target_tables)
    OR dst.relname IN (SELECT table_name FROM target_tables)
  )
ORDER BY src.relname, con.conname;

-- 03. Trigger inventory on domain and journal tables.
WITH target_tables(table_name) AS (
  VALUES
    ('debts_receivable'),
    ('debt_payments'),
    ('prepaid_rent'),
    ('deferred_expense'),
    ('employee_record_salary'),
    ('fixed_assets'),
    ('asset_impairments'),
    ('depreciation_process_log'),
    ('journal_entries'),
    ('journal_lines')
)
SELECT
  c.relname AS table_name,
  t.tgname AS trigger_name,
  t.tgenabled AS enabled_mode,
  pn.nspname AS function_schema,
  p.proname AS function_name,
  pg_get_function_identity_arguments(p.oid) AS function_arguments,
  p.prosecdef AS security_definer,
  md5(p.prosrc) AS source_hash,
  md5(pg_get_triggerdef(t.oid, true)) AS trigger_definition_hash
FROM pg_trigger t
JOIN pg_class c ON c.oid = t.tgrelid
JOIN pg_namespace n ON n.oid = c.relnamespace
JOIN pg_proc p ON p.oid = t.tgfoid
JOIN pg_namespace pn ON pn.oid = p.pronamespace
WHERE NOT t.tgisinternal
  AND n.nspname = 'public'
  AND c.relname IN (SELECT table_name FROM target_tables)
ORDER BY c.relname, t.tgname;

-- 04. Function inventory and behavioral flags.
WITH functions AS (
  SELECT
    n.nspname AS function_schema,
    p.proname AS function_name,
    pg_get_function_identity_arguments(p.oid) AS function_arguments,
    p.prosecdef AS security_definer,
    p.prosrc,
    lower(p.prosrc) AS src
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname IN ('public', 'private')
),
matched AS (
  SELECT *
  FROM functions
  WHERE src ~
    '(debts_receivable|debt_payments|prepaid_rent|deferred_expense|employee_record_salary|fixed_assets|asset_impairments|depreciation_process_log|post_due_depreciation|post_due_prepaid_amortization|post_due_deferred_amortization)'
)
SELECT
  function_schema,
  function_name,
  function_arguments,
  security_definer,
  md5(prosrc) AS source_hash,
  src ~ '\minsert\s+into\s+(public\.)?journal_entries\M' AS direct_journal_header_insert,
  src ~ '\minsert\s+into\s+(public\.)?journal_lines\M' AS direct_journal_line_insert,
  src ~ '\minsert\s+into\s+(public\.)?debts_receivable\M' AS debt_insert,
  src ~ '\m(update|delete\s+from)\s+(public\.)?debts_receivable\M' AS debt_mutation,
  src ~ '\minsert\s+into\s+(public\.)?debt_payments\M' AS debt_payment_insert,
  src ~ '\minsert\s+into\s+(public\.)?prepaid_rent\M' AS prepaid_insert,
  src ~ '\m(update|delete\s+from)\s+(public\.)?prepaid_rent\M' AS prepaid_mutation,
  src ~ '\minsert\s+into\s+(public\.)?deferred_expense\M' AS deferred_insert,
  src ~ '\m(update|delete\s+from)\s+(public\.)?deferred_expense\M' AS deferred_mutation,
  src ~ '\minsert\s+into\s+(public\.)?employee_record_salary\M' AS salary_insert,
  src ~ '\m(update|delete\s+from)\s+(public\.)?employee_record_salary\M' AS salary_mutation,
  src ~ '\minsert\s+into\s+(public\.)?fixed_assets\M' AS asset_insert,
  src ~ '\m(update|delete\s+from)\s+(public\.)?fixed_assets\M' AS asset_mutation,
  src ~ '\minsert\s+into\s+(public\.)?asset_impairments\M' AS impairment_insert,
  src LIKE '%insert_journal_with_everything_utc%' AS calls_public_writer,
  src LIKE '%insert_journal_system%' AS calls_system_writer,
  src LIKE '%_journal_write_core%' AS calls_core,
  src LIKE '%for update%' AS row_lock_signal,
  src LIKE '%pg_advisory_%' AS advisory_lock_signal,
  src LIKE '%on conflict%' AS on_conflict_signal,
  src LIKE '%unique_violation%' AS unique_violation_signal
FROM matched
ORDER BY function_schema, function_name, function_arguments;

-- 05. Core writer definitions and default-argument compatibility.
SELECT
  n.nspname AS function_schema,
  p.proname AS function_name,
  pg_get_function_identity_arguments(p.oid) AS function_arguments,
  p.pronargs AS argument_count,
  p.pronargdefaults AS trailing_default_count,
  p.prosecdef AS security_definer,
  md5(p.prosrc) AS source_hash
FROM pg_proc p
JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE (n.nspname, p.proname) IN (
  ('private', '_journal_write_core'),
  ('public', 'insert_journal_with_everything_utc'),
  ('public', 'insert_journal_system'),
  ('public', 'create_mirror_journal_for_counterparty_utc'),
  ('public', 'cancel_journal_with_everything_utc')
)
ORDER BY n.nspname, p.proname, function_arguments;

-- 06. Domain cron commands and schedule.
SELECT
  jobid,
  jobname,
  schedule,
  active,
  md5(command) AS command_hash,
  command ~* '(post_due_depreciation|process_all_depreciation)' AS depreciation_signal,
  command ~* 'post_due_prepaid_amortization' AS prepaid_signal,
  command ~* 'post_due_deferred_amortization' AS deferred_signal,
  command ~* '(debt|salary|payroll|impair)' AS other_domain_signal
FROM cron.job
WHERE command ~*
  '(debt|prepaid|deferred|salary|payroll|fixed_asset|asset_impair|depreciat)'
ORDER BY jobid;

-- 07. Idempotency and relationship gates.
WITH checks AS (
  SELECT
    'journal_erp_idempotency_index'::text AS gate,
    EXISTS (
      SELECT 1
      FROM pg_indexes
      WHERE schemaname = 'public'
        AND tablename = 'journal_entries'
        AND indexname = 'idx_je_erp_idempotency'
    ) AS passed

  UNION ALL

  SELECT
    'scheduled_posting_primary_key',
    EXISTS (
      SELECT 1
      FROM pg_constraint con
      JOIN pg_class c ON c.oid = con.conrelid
      JOIN pg_namespace n ON n.oid = c.relnamespace
      WHERE n.nspname = 'public'
        AND c.relname = 'scheduled_journal_posting'
        AND con.contype = 'p'
        AND pg_get_constraintdef(con.oid, true)
          ILIKE '%schedule_type%schedule_id%period_month%'
    )

  UNION ALL

  SELECT
    'salary_active_period_unique',
    EXISTS (
      SELECT 1
      FROM pg_indexes
      WHERE schemaname = 'public'
        AND tablename = 'employee_record_salary'
        AND indexdef ILIKE 'CREATE UNIQUE INDEX%'
        AND indexdef ILIKE '%company_id%'
        AND indexdef ILIKE '%user_id%'
        AND indexdef ILIKE '%store_id%'
        AND indexdef ILIKE '%period_month%'
    )

  UNION ALL

  SELECT
    'fixed_asset_disposal_journal_fk',
    EXISTS (
      SELECT 1
      FROM pg_constraint con
      JOIN pg_class c ON c.oid = con.conrelid
      JOIN pg_namespace n ON n.oid = c.relnamespace
      WHERE n.nspname = 'public'
        AND c.relname = 'fixed_assets'
        AND con.contype = 'f'
        AND pg_get_constraintdef(con.oid, true)
          ILIKE '%(disposal_journal_id)%journal_entries%'
    )

  UNION ALL

  SELECT
    'deferred_source_ref_unique',
    EXISTS (
      SELECT 1
      FROM pg_indexes
      WHERE schemaname = 'public'
        AND tablename = 'deferred_expense'
        AND indexdef ILIKE 'CREATE UNIQUE INDEX%'
        AND indexdef ILIKE '%source_ref_id%'
    )
)
SELECT *
FROM checks
ORDER BY gate;

-- 08. Explicit ambiguity gates.
WITH function_sources AS (
  SELECT lower(p.prosrc) AS src
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname IN ('public', 'private')
),
signals AS (
  SELECT
    'debt_payment_writer_count'::text AS signal,
    count(*) FILTER (
      WHERE src ~ '\minsert\s+into\s+(public\.)?debt_payments\M'
    )::bigint AS signal_count
  FROM function_sources

  UNION ALL

  SELECT
    'depreciation_engine_count',
    count(*)::bigint
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public'
    AND p.proname IN ('post_due_depreciation', 'process_all_depreciation')

  UNION ALL

  SELECT
    'legacy_depreciation_direct_journal_dml',
    count(*) FILTER (
      WHERE p.proname = 'process_all_depreciation'
        AND lower(p.prosrc) ~
          '\minsert\s+into\s+(public\.)?journal_(entries|lines)\M'
    )::bigint
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public'
)
SELECT *
FROM signals
ORDER BY signal;

