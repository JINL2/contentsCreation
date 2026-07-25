/*
  Storebase Supabase branch replay preflight — READ ONLY

  This script audits remote migration-history statements without returning
  raw SQL, secrets, URLs, UUID values, or business rows.

  Context
  -------
  Supabase data-less branches run migrations before seed data. A production
  data correction that requires existing rows can therefore make every
  data-less branch fail even when the current production schema is healthy.
*/

-- 01. History size and local-rebuild scale.
SELECT
  count(*) AS migration_count,
  min(version) AS first_version,
  max(version) AS last_version,
  sum(cardinality(statements)) AS statement_count,
  pg_size_pretty(sum(pg_column_size(statements))) AS statement_storage
FROM supabase_migrations.schema_migrations;

-- 02. Risk profile. Function-body DML/RAISE can create false positives, so
-- this is a candidate inventory rather than a verdict.
WITH migrations AS (
  SELECT
    version,
    name,
    lower(array_to_string(statements, E'\n')) AS sql_text,
    md5(array_to_string(statements, E'\n')) AS statement_hash,
    pg_column_size(statements) AS statement_bytes
  FROM supabase_migrations.schema_migrations
),
flags AS (
  SELECT
    version,
    name,
    statement_hash,
    statement_bytes,
    sql_text ~ '\m(insert|update|delete)\M' AS dml_signal,
    sql_text ~ '\mdo\s+\$' AS do_block_signal,
    sql_text ~ '\mraise\s+exception\M' AS raise_exception_signal,
    sql_text ~ '\mcron\.(schedule|unschedule|alter_job)\M' AS cron_signal,
    sql_text ~ '\mvault\.' AS vault_signal,
    sql_text ~ '\mnet\.http_' AS pg_net_signal,
    sql_text ~
      '\mcreate\s+(unique\s+)?index\s+concurrently\M'
      AS concurrent_index_signal,
    sql_text ~
      '\m(drop\s+(table|column|function|view|trigger)|truncate)\M'
      AS destructive_ddl_signal,
    sql_text ~
      '[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}'
      AS uuid_literal_signal,
    sql_text ~ '\m(if\s+not\s+found|row_count|strict)\M'
      AS data_assertion_signal,
    sql_text ~
      '\m(if|where)\b[^;]{0,200}\b(count|row_count|v_[a-z0-9_]+)\s*(=|<>|>)\s*0\b'
      AS zero_count_guard_signal
  FROM migrations
)
SELECT
  version,
  name,
  statement_hash,
  statement_bytes,
  dml_signal,
  do_block_signal,
  raise_exception_signal,
  cron_signal,
  vault_signal,
  pg_net_signal,
  concurrent_index_signal,
  destructive_ddl_signal,
  uuid_literal_signal,
  data_assertion_signal,
  zero_count_guard_signal
FROM flags
WHERE
  (
    dml_signal
    AND do_block_signal
    AND raise_exception_signal
    AND (uuid_literal_signal OR data_assertion_signal)
  )
  OR cron_signal
  OR vault_signal
  OR pg_net_signal
  OR concurrent_index_signal
ORDER BY version;

-- 03. Confirmed data-less branch blocker observed on 2026-07-24.
-- Expected immutable identity at the time of audit:
--   version: 20260703094410
--   hash:    67ef654a2c1042f05b2a671e353f99ff
WITH blocker AS (
  SELECT
    version,
    name,
    lower(array_to_string(statements, E'\n')) AS sql_text,
    md5(array_to_string(statements, E'\n')) AS statement_hash
  FROM supabase_migrations.schema_migrations
  WHERE version = '20260703094410'
)
SELECT
  count(*) = 1 AS version_exists_once,
  min(name) AS migration_name,
  min(statement_hash) AS statement_hash,
  bool_and(statement_hash = '67ef654a2c1042f05b2a671e353f99ff')
    AS hash_matches_audit,
  bool_and(sql_text LIKE '%v_layers = 0%') AS zero_layer_abort_condition,
  bool_and(sql_text LIKE '%abort_layer_ledger_mismatch%')
    AS named_abort_signal,
  bool_and(sql_text LIKE '%inventory_current_stock%')
    AS requires_preexisting_stock_rows,
  bool_and(sql_text LIKE '%inventory_cost_settings%')
    AS writes_company_scoped_setting
FROM blocker;

-- 04. Migration-history name/version duplicates.
SELECT
  version,
  count(*) AS duplicate_count
FROM supabase_migrations.schema_migrations
GROUP BY version
HAVING count(*) > 1
ORDER BY version;

-- 05. Operations omitted by `supabase migration squash` and therefore
-- requiring an explicit post-baseline manifest.
WITH migrations AS (
  SELECT
    version,
    name,
    lower(array_to_string(statements, E'\n')) AS sql_text,
    md5(array_to_string(statements, E'\n')) AS statement_hash
  FROM supabase_migrations.schema_migrations
)
SELECT
  version,
  name,
  statement_hash,
  sql_text ~ '\mcron\.(schedule|unschedule|alter_job)\M' AS cron_signal,
  sql_text ~ '\mvault\.' AS vault_signal,
  sql_text ~ '\mstorage\.(buckets|objects)\M' AS storage_signal,
  sql_text ~ '\m(insert|update|delete)\M' AS dml_signal
FROM migrations
WHERE sql_text ~
  '(\mcron\.(schedule|unschedule|alter_job)\M|\mvault\.|\mstorage\.(buckets|objects)\M)'
ORDER BY version;
