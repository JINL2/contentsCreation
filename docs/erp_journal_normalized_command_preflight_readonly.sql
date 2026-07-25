/*
  ERP Journal NormalizedPostingCommand / Hash v1 preflight — READ ONLY

  Every executable statement is SELECT or WITH ... SELECT.
  No function source, business row, payload, credential, or free-text
  description is returned.
*/

-- 01. Canonical/current writer signatures and definition fingerprints.
SELECT
  n.nspname AS function_schema,
  p.proname AS function_name,
  pg_catalog.pg_get_function_identity_arguments(p.oid) AS identity_arguments,
  pg_catalog.pg_get_function_result(p.oid) AS result_type,
  p.prosecdef AS security_definer,
  pg_catalog.md5(p.prosrc) AS source_hash
FROM pg_catalog.pg_proc p
JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
WHERE n.nspname IN ('public', 'private')
  AND p.proname IN (
    'insert_journal_with_everything_utc',
    'insert_journal_system',
    '_journal_write_core',
    'cancel_journal_with_everything_utc',
    'create_mirror_journal_for_counterparty_utc'
  )
ORDER BY n.nspname, p.proname, identity_arguments;

-- 02. Core input-parameter usage counts; detects dead/changed parameters.
WITH args(arg_name) AS (
  VALUES
    ('p_base_amount'),
    ('p_company_id'),
    ('p_created_by'),
    ('p_description'),
    ('p_entry_date_utc'),
    ('p_lines'),
    ('p_counterparty_id'),
    ('p_if_cash_location_id'),
    ('p_store_id'),
    ('p_invoice_id'),
    ('p_if_mirror_cash_location_id'),
    ('p_employee_record_salary_id'),
    ('p_erp_event_kind'),
    ('p_source_ref_id'),
    ('p_source_ref_type')
),
target AS (
  SELECT pg_catalog.lower(p.prosrc) AS src
  FROM pg_catalog.pg_proc p
  JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'private'
    AND p.proname = '_journal_write_core'
)
SELECT
  a.arg_name AS parameter_name,
  (
    pg_catalog.length(t.src)
    - pg_catalog.length(pg_catalog.replace(t.src, a.arg_name, ''))
  ) / pg_catalog.length(a.arg_name) AS body_occurrences
FROM args a
CROSS JOIN target t
ORDER BY a.arg_name;

-- 03. Current writer behavior signals relevant to canonicalization.
WITH target AS (
  SELECT pg_catalog.lower(p.prosrc) AS src
  FROM pg_catalog.pg_proc p
  JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'private'
    AND p.proname = '_journal_write_core'
)
SELECT
  src LIKE '%base_amount, description%'
    AND src LIKE '%exchange_rate, total_debit, p_description%'
    AS header_base_from_total_debit_signal,
  src LIKE '%exchange_rate numeric := 1.0%'
    AS fixed_exchange_rate_one_signal,
  src LIKE '%select c.base_currency_id into currency_id%'
    AS company_base_currency_signal,
  src LIKE '%from fiscal_periods f%'
    AND src NOT LIKE '%f.company_id = p_company_id%'
    AS period_company_scope_missing_signal,
  src LIKE '%jsonb_array_length(p_lines) = 0%'
    AS only_nonempty_line_array_signal,
  src LIKE '%current_date%' AS current_date_default_signal,
  src LIKE '%now()%' AS wall_clock_default_signal,
  src LIKE '%gen_random_uuid()%' AS generated_identity_signal,
  src LIKE '%journal_detail_type%' AS header_detail_write_signal
FROM target;

-- 04. Currency precision-policy readiness.
WITH expected(column_name) AS (
  VALUES
    ('ledger_scale'),
    ('settlement_scale'),
    ('exchange_rate_scale'),
    ('rounding_mode'),
    ('policy_version'),
    ('effective_from'),
    ('effective_to')
),
actual AS (
  SELECT c.table_name, c.column_name
  FROM information_schema.columns c
  WHERE c.table_schema = 'public'
    AND (
      c.table_name = 'currency_types'
      OR c.table_name IN (
        'company_currency_accounting_policy',
        'currency_accounting_policy'
      )
    )
)
SELECT
  e.column_name,
  pg_catalog.count(a.column_name) AS matching_columns,
  pg_catalog.string_agg(a.table_name, ',' ORDER BY a.table_name)
    AS matching_tables
FROM expected e
LEFT JOIN actual a ON a.column_name = e.column_name
GROUP BY e.column_name
ORDER BY e.column_name;

-- 05. Currency-specific active journal/line scale baseline.
WITH company_counts AS (
  SELECT
    ct.currency_code,
    pg_catalog.count(DISTINCT c.company_id) AS company_count
  FROM public.currency_types ct
  JOIN public.companies c ON c.base_currency_id = ct.currency_id
  GROUP BY ct.currency_code
),
journal_stats AS (
  SELECT
    ct.currency_code,
    pg_catalog.count(DISTINCT je.journal_id) AS journal_count,
    pg_catalog.count(jl.line_id) AS line_count,
    coalesce(
      pg_catalog.max(
        greatest(
          pg_catalog.scale(jl.debit),
          pg_catalog.scale(jl.credit)
        )
      ),
      0
    ) AS max_line_scale,
    pg_catalog.count(jl.line_id) FILTER (
      WHERE jl.debit <> pg_catalog.trunc(jl.debit)
         OR jl.credit <> pg_catalog.trunc(jl.credit)
    ) AS non_integer_lines,
    pg_catalog.count(jl.line_id) FILTER (
      WHERE greatest(
        pg_catalog.scale(jl.debit),
        pg_catalog.scale(jl.credit)
      ) > 2
    ) AS scale_gt_2_lines
  FROM public.currency_types ct
  JOIN public.journal_entries je
    ON je.currency_id = ct.currency_id
   AND NOT je.is_deleted
  LEFT JOIN public.journal_lines jl
    ON jl.journal_id = je.journal_id
   AND NOT jl.is_deleted
  GROUP BY ct.currency_code
)
SELECT
  coalesce(c.currency_code, j.currency_code) AS currency_code,
  coalesce(c.company_count, 0) AS companies,
  coalesce(j.journal_count, 0) AS active_journals,
  coalesce(j.line_count, 0) AS active_lines,
  coalesce(j.max_line_scale, 0) AS max_line_scale,
  coalesce(j.non_integer_lines, 0) AS non_integer_lines,
  coalesce(j.scale_gt_2_lines, 0) AS scale_gt_2_lines
FROM company_counts c
FULL JOIN journal_stats j USING (currency_code)
ORDER BY currency_code;

-- 06. Time/state-dependent default signals in posting/domain functions.
WITH targets(function_name) AS (
  VALUES
    ('_journal_write_core'),
    ('insert_journal_with_everything_utc'),
    ('create_mirror_journal_for_counterparty_utc'),
    ('create_past_expense'),
    ('create_deferred_expense'),
    ('insert_salary_with_journals'),
    ('pay_employee_salary_all'),
    ('post_due_prepaid_amortization'),
    ('post_due_deferred_amortization'),
    ('post_due_depreciation'),
    ('impair_fixed_asset'),
    ('dispose_fixed_asset')
),
functions AS (
  SELECT
    n.nspname AS function_schema,
    p.proname AS function_name,
    pg_catalog.lower(p.prosrc) AS src,
    pg_catalog.md5(p.prosrc) AS source_hash
  FROM pg_catalog.pg_proc p
  JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname IN ('public', 'private')
)
SELECT
  t.function_name,
  f.function_schema,
  f.source_hash,
  f.src LIKE '%current_date%' AS current_date_signal,
  f.src LIKE '%now()%' OR f.src LIKE '%clock_timestamp()%'
    AS wall_clock_signal,
  f.src LIKE '%gen_random_uuid()%' AS generated_uuid_signal,
  f.src LIKE '%current_setting(%' AS session_setting_signal,
  f.src LIKE '%asia/ho_chi_minh%' AS timezone_default_signal
FROM targets t
LEFT JOIN functions f ON f.function_name = t.function_name
ORDER BY t.function_name, f.function_schema;

-- 07. Journal-line canonical fields and constraint fingerprint.
WITH columns AS (
  SELECT
    c.column_name,
    c.udt_name,
    c.is_nullable,
    c.column_default,
    c.ordinal_position
  FROM information_schema.columns c
  WHERE c.table_schema = 'public'
    AND c.table_name = 'journal_lines'
),
constraints AS (
  SELECT
    con.conname,
    con.contype,
    pg_catalog.pg_get_constraintdef(con.oid, true) AS definition
  FROM pg_catalog.pg_constraint con
  JOIN pg_catalog.pg_class c ON c.oid = con.conrelid
  JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
  WHERE n.nspname = 'public'
    AND c.relname = 'journal_lines'
)
SELECT
  (
    SELECT pg_catalog.md5(pg_catalog.string_agg(
      pg_catalog.concat_ws(
        '|', column_name, udt_name, is_nullable, coalesce(column_default, '∅')
      ),
      E'\n' ORDER BY ordinal_position
    ))
    FROM columns
  ) AS column_set_hash,
  (
    SELECT pg_catalog.md5(pg_catalog.string_agg(
      conname || ':' || contype::text || ':' || definition,
      E'\n' ORDER BY conname
    ))
    FROM constraints
  ) AS constraint_set_hash,
  (SELECT pg_catalog.count(*) FROM columns) AS column_count,
  (SELECT pg_catalog.count(*) FROM constraints) AS constraint_count,
  (
    SELECT pg_catalog.count(*)
    FROM columns
    WHERE column_name IN (
      'account_id',
      'debit',
      'credit',
      'description',
      'store_id',
      'counterparty_id',
      'cash_location_id',
      'fixed_asset_id',
      'debt_id',
      'prepaid_rent_id',
      'employee_record_salary_id',
      'inventory_impairment_id'
    )
  ) AS canonical_field_coverage;

-- 08. ERP event-catalog SSOT fingerprint and duplicate checks.
WITH grouped AS (
  SELECT
    erp_event_kind,
    pg_catalog.count(*) FILTER (WHERE is_active) AS active_count
  FROM public.erp_event_catalog
  GROUP BY erp_event_kind
)
SELECT
  (
    SELECT pg_catalog.count(*)
    FROM public.erp_event_catalog
    WHERE is_active
  ) AS active_event_count,
  pg_catalog.count(*) FILTER (WHERE active_count > 1)
    AS duplicate_active_event_groups,
  (
    SELECT pg_catalog.md5(pg_catalog.string_agg(
      pg_catalog.concat_ws(
        '|', erp_event_kind, journal_detail_type, module, is_active::text
      ),
      E'\n' ORDER BY erp_event_kind
    ))
    FROM public.erp_event_catalog
  ) AS catalog_fingerprint
FROM grouped;

-- 09. Workflow identity/request/lock readiness aggregate.
WITH targets(cohort, function_name) AS (
  VALUES
    ('C1_inventory', 'fn_cost_layer_decrease'),
    ('C1_inventory', 'fn_cost_layer_increase'),
    ('C1_inventory', 'fn_inventory_post_journal'),
    ('C1_inventory', 'inventory_create_invoice_v8'),
    ('C1_inventory', 'inventory_import_excel_with_journal_v1'),
    ('C1_inventory', 'inventory_import_pos_with_journal_v1'),
    ('C1_inventory', 'inventory_refund_invoice_v7'),
    ('C1_inventory', 'inventory_rollback_session_v3'),
    ('C1_inventory', 'inventory_submit_session_v7'),
    ('C1_inventory', 'record_inventory_impairment_v3'),
    ('C2_manual', 'fn_confirm_journal_draft'),
    ('C2_manual', 'create_transaction_from_template'),
    ('C2_manual', 'create_past_expense'),
    ('C3_contract', 'create_deferred_expense'),
    ('C3_contract', 'record_unearned_revenue'),
    ('C4_payroll', 'insert_salary_with_journals'),
    ('C4_payroll', 'pay_employee_salary_all'),
    ('C5_schedule', 'post_due_prepaid_amortization'),
    ('C5_schedule', 'post_due_deferred_amortization'),
    ('C5_schedule', 'post_due_depreciation'),
    ('C6_asset', 'impair_fixed_asset'),
    ('C6_asset', 'dispose_fixed_asset'),
    ('C7_open_close', 'store_commit_opening_ledger'),
    ('C7_open_close', 'run_owner_withdrawal_closing'),
    ('C8_mirror', 'create_mirror_journal_for_counterparty_utc')
),
functions AS (
  SELECT
    n.nspname AS function_schema,
    p.proname AS function_name,
    pg_catalog.lower(p.prosrc) AS src
  FROM pg_catalog.pg_proc p
  JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname IN ('public', 'private')
),
signals AS (
  SELECT
    t.cohort,
    t.function_name,
    f.function_schema,
    f.src LIKE '%source_ref_id%' AS source_identity,
    f.src LIKE '%client_request%' OR f.src LIKE '%command_id%'
      OR f.src LIKE '%request_id%' AS request_identity,
    f.src LIKE '%pg_advisory_%' AS advisory_lock,
    f.src LIKE '%on conflict%' OR f.src LIKE '%unique_violation%'
      AS unique_claim
  FROM targets t
  LEFT JOIN functions f ON f.function_name = t.function_name
)
SELECT
  cohort,
  pg_catalog.count(*) AS target_definitions,
  pg_catalog.count(*) FILTER (WHERE function_schema IS NULL)
    AS missing_definitions,
  pg_catalog.count(*) FILTER (WHERE source_identity)
    AS source_identity_count,
  pg_catalog.count(*) FILTER (WHERE request_identity)
    AS request_identity_count,
  pg_catalog.count(*) FILTER (WHERE advisory_lock)
    AS advisory_lock_count,
  pg_catalog.count(*) FILTER (WHERE unique_claim)
    AS unique_claim_count
FROM signals
GROUP BY cohort
ORDER BY cohort;

-- 10. Future canonical-policy/normalizer object conflicts; false before install.
WITH expected(object_kind, object_name) AS (
  VALUES
    ('relation', 'company_currency_accounting_policy'),
    ('relation', 'posting_identity_namespaces'),
    ('relation', 'posting_result_roles'),
    ('function', 'normalize_posting_input_v1'),
    ('function', 'build_execution_plan_v1'),
    ('function', 'canonical_posting_json_v1')
),
actual AS (
  SELECT
    'relation'::text AS object_kind,
    c.relname AS object_name
  FROM pg_catalog.pg_class c
  JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
  WHERE n.nspname IN ('public', 'private')

  UNION ALL

  SELECT
    'function',
    p.proname
  FROM pg_catalog.pg_proc p
  JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname IN ('public', 'private')
)
SELECT
  e.object_kind,
  e.object_name,
  (a.object_name IS NOT NULL) AS already_exists
FROM expected e
LEFT JOIN actual a
  ON a.object_kind = e.object_kind
 AND a.object_name = e.object_name
ORDER BY e.object_kind, e.object_name;
