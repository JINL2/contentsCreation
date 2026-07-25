/*
  ERP journal caller inventory preflight — READ ONLY

  Every executable statement is SELECT or WITH ... SELECT.
  No query text, function body, credential, URL, business row, or free-text
  payload is returned. Runtime statement matches are signals, not proof of a
  specific external caller or proof of lifetime non-use.
*/

-- 01. DB object symbol coverage for legacy, canonical, writer, and domain terms.
WITH symbols(symbol_name, pattern) AS (
  VALUES
    ('journal_type', 'journal_type'),
    ('journal_detail_type', 'journal_detail_type'),
    ('erp_event_kind', 'erp_event_kind'),
    ('period_id', 'period_id'),
    ('public_writer', 'insert_journal_with_everything_utc'),
    ('system_writer', 'insert_journal_system'),
    ('core_writer', '_journal_write_core'),
    ('journal_entries', 'journal_entries'),
    ('journal_lines', 'journal_lines'),
    ('fixed_assets', 'fixed_assets'),
    ('prepaid_rent', 'prepaid_rent'),
    ('deferred_expense', 'deferred_expense'),
    ('employee_record_salary', 'employee_record_salary'),
    ('debts_receivable', 'debts_receivable')
),
objects AS (
  SELECT
    'function'::text AS object_kind,
    n.nspname AS object_schema,
    p.proname AS object_name,
    pg_get_function_identity_arguments(p.oid) AS identity_arguments,
    pg_get_functiondef(p.oid) AS definition,
    md5(pg_get_functiondef(p.oid)) AS definition_hash
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE p.prokind = 'f'
    AND n.nspname NOT IN ('pg_catalog', 'information_schema')

  UNION ALL

  SELECT
    CASE c.relkind WHEN 'v' THEN 'view' ELSE 'matview' END,
    n.nspname,
    c.relname,
    NULL,
    pg_get_viewdef(c.oid, true),
    md5(pg_get_viewdef(c.oid, true))
  FROM pg_class c
  JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE c.relkind IN ('v', 'm')
    AND n.nspname NOT IN ('pg_catalog', 'information_schema')
)
SELECT
  s.symbol_name,
  o.object_kind,
  count(*) AS matching_objects,
  md5(string_agg(
    concat_ws(
      '|',
      o.object_schema,
      o.object_name,
      coalesce(o.identity_arguments, '∅'),
      o.definition_hash
    ),
    E'\n'
    ORDER BY o.object_schema, o.object_name, o.identity_arguments
  )) AS matching_set_hash
FROM symbols s
JOIN objects o ON o.definition ILIKE '%' || s.pattern || '%'
GROUP BY s.symbol_name, o.object_kind
ORDER BY s.symbol_name, o.object_kind;

-- 02. Trigger execution surface and symbol flags on journal/domain tables.
WITH target_tables(table_schema, table_name) AS (
  VALUES
    ('public', 'journal_entries'),
    ('public', 'journal_lines'),
    ('public', 'debts_receivable'),
    ('public', 'debt_payments'),
    ('public', 'prepaid_rent'),
    ('public', 'deferred_expense'),
    ('public', 'employee_record_salary'),
    ('public', 'fixed_assets'),
    ('public', 'asset_impairments'),
    ('public', 'scheduled_journal_posting'),
    ('public', 'recurring_journals'),
    ('public', 'recurring_journal_lines')
)
SELECT
  tn.nspname AS table_schema,
  tc.relname AS table_name,
  t.tgname AS trigger_name,
  pn.nspname AS function_schema,
  p.proname AS function_name,
  md5(p.prosrc) AS function_source_hash,
  (t.tgtype & 4) <> 0 AS on_insert,
  (t.tgtype & 16) <> 0 AS on_update,
  (t.tgtype & 8) <> 0 AS on_delete,
  (t.tgtype & 2) <> 0 AS before_row,
  (t.tgtype & 1) <> 0 AS row_level,
  lower(p.prosrc) LIKE '%journal_type%' AS journal_type_signal,
  lower(p.prosrc) LIKE '%journal_detail_type%' AS detail_type_signal,
  lower(p.prosrc) LIKE '%erp_event_kind%' AS event_kind_signal,
  lower(p.prosrc) LIKE '%period_id%' AS period_signal,
  lower(p.prosrc) LIKE '%insert_journal_with_everything_utc%'
    AS public_writer_signal,
  lower(p.prosrc) LIKE '%insert_journal_system%'
    AS system_writer_signal,
  lower(p.prosrc) LIKE '%_journal_write_core%' AS core_writer_signal,
  lower(p.prosrc) ~
    '\\m(insert|update|delete)\\s+(into\\s+|from\\s+)?(public\\.)?journal_(entries|lines)\\M'
    AS direct_journal_dml_signal,
  coalesce(s.calls, 0) AS retained_function_calls
FROM target_tables tt
JOIN pg_namespace tn ON tn.nspname = tt.table_schema
JOIN pg_class tc
  ON tc.relnamespace = tn.oid
 AND tc.relname = tt.table_name
JOIN pg_trigger t ON t.tgrelid = tc.oid AND NOT t.tgisinternal
JOIN pg_proc p ON p.oid = t.tgfoid
JOIN pg_namespace pn ON pn.oid = p.pronamespace
LEFT JOIN pg_stat_user_functions s
  ON s.schemaname = pn.nspname AND s.funcname = p.proname
ORDER BY
  tn.nspname,
  tc.relname,
  t.tgname,
  pn.nspname,
  p.proname;

-- 03. Relevant routine ACL and retained runtime calls.
WITH functions AS (
  SELECT
    p.oid,
    n.nspname AS function_schema,
    p.proname AS function_name,
    pg_get_function_identity_arguments(p.oid) AS identity_arguments,
    md5(p.prosrc) AS source_hash,
    lower(p.prosrc) AS src
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE p.prokind = 'f'
    AND n.nspname IN ('public', 'private')
),
relevant AS (
  SELECT *
  FROM functions
  WHERE src ~
    '(journal_type|journal_detail_type|erp_event_kind|period_id|insert_journal_with_everything_utc|insert_journal_system|_journal_write_core|journal_entries|journal_lines)'
),
stats AS (
  SELECT schemaname, funcname, calls
  FROM pg_stat_user_functions
)
SELECT
  r.function_schema,
  r.function_name,
  r.identity_arguments,
  r.source_hash,
  has_function_privilege('anon', r.oid, 'EXECUTE') AS anon_execute,
  has_function_privilege('authenticated', r.oid, 'EXECUTE')
    AS authenticated_execute,
  has_function_privilege('service_role', r.oid, 'EXECUTE')
    AS service_role_execute,
  coalesce(s.calls, 0) AS retained_calls,
  r.src LIKE '%journal_type%' AS journal_type_signal,
  r.src LIKE '%journal_detail_type%' AS detail_type_signal,
  r.src LIKE '%erp_event_kind%' AS event_kind_signal,
  r.src LIKE '%period_id%' AS period_signal,
  r.src LIKE '%insert_journal_with_everything_utc%'
    AS public_writer_signal,
  r.src LIKE '%insert_journal_system%' AS system_writer_signal,
  r.src LIKE '%_journal_write_core%' AS core_writer_signal
FROM relevant r
LEFT JOIN stats s
  ON s.schemaname = r.function_schema AND s.funcname = r.function_name
ORDER BY
  coalesce(s.calls, 0) DESC,
  r.function_schema,
  r.function_name,
  r.identity_arguments;

-- 04. pg_stat_statements name-match signals without returning query text.
WITH targets(function_name) AS (
  VALUES
    ('insert_journal_with_everything_utc'),
    ('insert_journal_system'),
    ('_journal_write_core'),
    ('cancel_journal_with_everything_utc'),
    ('create_mirror_journal_for_counterparty_utc'),
    ('get_transaction_history'),
    ('get_transaction_history_utc_v2'),
    ('get_transaction_by_journal_id'),
    ('get_transaction_filter_options'),
    ('rpc_txn_history_summary'),
    ('get_location_stock_flow_v2_utc'),
    ('cash_ending_get_location_stock_flow'),
    ('post_due_depreciation'),
    ('process_all_depreciation'),
    ('post_due_prepaid_amortization'),
    ('post_due_deferred_amortization'),
    ('insert_employee_record_salary'),
    ('insert_salary_with_journals'),
    ('pay_employee_salary_all')
)
SELECT
  t.function_name,
  count(pss.queryid) AS matching_statement_entries,
  coalesce(sum(pss.calls), 0) AS matching_statement_calls,
  coalesce(sum(pss.rows), 0) AS matching_statement_rows
FROM targets t
LEFT JOIN pg_stat_statements pss
  ON lower(pss.query) LIKE '%' || lower(t.function_name) || '%'
GROUP BY t.function_name
ORDER BY matching_statement_calls DESC, t.function_name;

-- 05. Direct table DML statement signals without returning SQL or row data.
WITH target_tables(table_name) AS (
  VALUES
    ('journal_entries'),
    ('journal_lines'),
    ('debts_receivable'),
    ('debt_payments'),
    ('prepaid_rent'),
    ('deferred_expense'),
    ('employee_record_salary'),
    ('fixed_assets'),
    ('asset_impairments'),
    ('scheduled_journal_posting'),
    ('recurring_journals'),
    ('recurring_journal_lines')
),
operations(operation, pattern) AS (
  VALUES
    ('insert', 'insert into'),
    ('update', 'update'),
    ('delete', 'delete from')
)
SELECT
  t.table_name,
  o.operation,
  count(pss.queryid) AS matching_statement_entries,
  coalesce(sum(pss.calls), 0) AS matching_statement_calls,
  coalesce(sum(pss.rows), 0) AS matching_statement_rows
FROM target_tables t
CROSS JOIN operations o
LEFT JOIN pg_stat_statements pss
  ON lower(pss.query)
    LIKE '%' || o.pattern || '%' || t.table_name || '%'
GROUP BY t.table_name, o.operation
ORDER BY t.table_name, o.operation;

-- 06. Direct column/query-shape signals; absence is not proof of no client use.
WITH symbols(symbol_name) AS (
  VALUES
    ('journal_type'),
    ('journal_detail_type'),
    ('erp_event_kind'),
    ('period_id')
)
SELECT
  s.symbol_name,
  count(pss.queryid) AS matching_statement_entries,
  coalesce(sum(pss.calls), 0) AS matching_statement_calls,
  coalesce(sum(pss.rows), 0) AS matching_statement_rows,
  count(pss.queryid) FILTER (
    WHERE lower(pss.query) LIKE '%journal_entries%'
  ) AS journal_entry_statement_entries,
  coalesce(sum(pss.calls) FILTER (
    WHERE lower(pss.query) LIKE '%journal_entries%'
  ), 0) AS journal_entry_statement_calls
FROM symbols s
LEFT JOIN pg_stat_statements pss
  ON lower(pss.query) LIKE '%' || s.symbol_name || '%'
GROUP BY s.symbol_name
ORDER BY s.symbol_name;

-- 07. Cron caller flags without returning commands, URLs, or credentials.
SELECT
  jobid,
  schedule,
  active,
  command ILIKE '%insert_journal_with_everything_utc%'
    AS public_writer_signal,
  command ILIKE '%insert_journal_system%' AS system_writer_signal,
  command ILIKE '%post_due_depreciation%' AS depreciation_signal,
  command ILIKE '%process_all_depreciation%' AS legacy_depreciation_signal,
  command ILIKE '%post_due_prepaid_amortization%' AS prepaid_signal,
  command ILIKE '%post_due_deferred_amortization%' AS deferred_signal,
  command ILIKE '%journal_type%' AS journal_type_signal,
  command ILIKE '%journal_detail_type%' AS detail_type_signal,
  md5(command) AS command_hash
FROM cron.job
WHERE command ~*
  '(journal|depreciation|amortization|payroll|salary|debt|fixed_asset|prepaid|deferred)'
ORDER BY jobid;

-- 08. Observation-window quality for interpreting runtime-zero claims.
SELECT
  current_setting('track_functions') AS track_functions,
  pg_postmaster_start_time() AS server_started_at,
  d.stats_reset AS database_stats_reset,
  s.stats_reset AS statement_stats_reset,
  s.dealloc AS statement_entries_deallocated,
  (
    SELECT count(DISTINCT snapshot_date)
    FROM maintenance.usage_snapshot
  ) AS retained_snapshot_days,
  (
    SELECT count(*)
    FROM maintenance.dependency_edge
  ) AS collected_dependency_edges,
  (
    SELECT count(*)
    FROM maintenance.app_rpc_usage
  ) AS collected_app_rpc_usage
FROM pg_stat_database d
CROSS JOIN pg_stat_statements_info s
WHERE d.datname = current_database();

-- 09. Workflow caller migration-readiness matrix.
WITH targets(cohort, function_name) AS (
  VALUES
    ('C1_inventory_source', 'fn_cost_layer_decrease'),
    ('C1_inventory_source', 'fn_cost_layer_increase'),
    ('C1_inventory_source', 'fn_inventory_post_journal'),
    ('C1_inventory_source', 'inventory_create_invoice_v8'),
    ('C1_inventory_source', 'inventory_import_excel_with_journal_v1'),
    ('C1_inventory_source', 'inventory_import_pos_with_journal_v1'),
    ('C1_inventory_source', 'inventory_refund_invoice_v7'),
    ('C1_inventory_source', 'inventory_rollback_session_v3'),
    ('C1_inventory_source', 'inventory_submit_session_v7'),
    ('C1_inventory_source', 'record_inventory_impairment_v3'),
    ('C2_manual_compat', 'fn_confirm_journal_draft'),
    ('C2_manual_compat', 'create_transaction_from_template'),
    ('C2_manual_compat', 'create_past_expense'),
    ('C3_contract', 'create_deferred_expense'),
    ('C3_contract', 'record_unearned_revenue'),
    ('C4_payroll', 'insert_salary_with_journals'),
    ('C4_payroll', 'pay_employee_salary_all'),
    ('C5_schedule', 'post_due_prepaid_amortization'),
    ('C5_schedule', 'post_due_deferred_amortization'),
    ('C5_schedule', 'post_due_depreciation'),
    ('C6_fixed_asset', 'impair_fixed_asset'),
    ('C6_fixed_asset', 'dispose_fixed_asset'),
    ('C7_open_close', 'store_commit_opening_ledger'),
    ('C7_open_close', 'run_owner_withdrawal_closing'),
    ('C8_mirror', 'create_mirror_journal_for_counterparty_utc')
),
functions AS (
  SELECT
    p.oid,
    n.nspname AS function_schema,
    p.proname AS function_name,
    pg_get_function_identity_arguments(p.oid) AS identity_arguments,
    p.prosecdef AS security_definer,
    lower(p.prosrc) AS src,
    md5(p.prosrc) AS source_hash
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE p.prokind = 'f'
    AND n.nspname IN ('public', 'private')
),
stats AS (
  SELECT schemaname, funcname, calls
  FROM pg_stat_user_functions
)
SELECT
  t.cohort,
  f.function_schema,
  t.function_name,
  f.identity_arguments,
  f.source_hash,
  f.security_definer,
  coalesce(s.calls, 0) AS retained_calls,
  f.src LIKE '%insert_journal_with_everything_utc%'
    AS public_writer_signal,
  f.src LIKE '%insert_journal_system%' AS system_writer_signal,
  f.src LIKE '%_journal_write_core%' AS core_writer_signal,
  f.src ~
    '\\minsert\\s+into\\s+(public\\.)?journal_(entries|lines)\\M'
    AS direct_journal_insert_signal,
  f.src LIKE '%source_ref_id%' AS source_identity_signal,
  f.src LIKE '%client_request%' OR f.src LIKE '%command_id%'
    AS request_identity_signal,
  f.src LIKE '%for update%' AS row_lock_signal,
  f.src LIKE '%pg_advisory_%' AS advisory_lock_signal,
  f.src LIKE '%on conflict%' OR f.src LIKE '%unique_violation%'
    AS unique_claim_signal,
  f.src ~
    '(debts_receivable|debt_payments|prepaid_rent|deferred_expense|employee_record_salary|fixed_assets|asset_impairments|scheduled_journal_posting)'
    AS domain_effect_signal
FROM targets t
LEFT JOIN functions f ON f.function_name = t.function_name
LEFT JOIN stats s
  ON s.schemaname = f.function_schema AND s.funcname = f.function_name
ORDER BY t.cohort, t.function_name, f.identity_arguments;
