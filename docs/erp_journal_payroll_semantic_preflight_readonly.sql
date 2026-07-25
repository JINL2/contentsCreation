/*
  ERP journal payroll semantic preflight — READ ONLY

  Every executable statement is SELECT or WITH ... SELECT.
  Run all statements in one REPEATABLE READ, READ ONLY transaction.
  This file measures current behavior; it does not declare that every
  store mismatch or cancellation-linked salary is an accounting error.
*/

-- 01. Direct salary/payroll functions and behavioral signals.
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
  WHERE p.prokind = 'f'
    AND n.nspname IN ('public', 'private')
)
SELECT
  function_schema,
  function_name,
  function_arguments,
  security_definer,
  md5(prosrc) AS source_hash,
  src ~ '\minsert\s+into\s+(public\.)?employee_record_salary\M'
    AS inserts_salary,
  src ~ '\mupdate\s+(public\.)?employee_record_salary\M'
    AS updates_salary,
  src ~ '\mdelete\s+from\s+(public\.)?employee_record_salary\M'
    AS deletes_salary,
  src ~ '\minsert\s+into\s+(public\.)?journal_entries\M'
    AS inserts_journal_header,
  src ~ '\minsert\s+into\s+(public\.)?journal_lines\M'
    AS inserts_journal_lines,
  src LIKE '%insert_journal_with_everything_utc%'
    AS calls_public_writer,
  src LIKE '%insert_journal_system%' AS calls_system_writer,
  src LIKE '%_journal_write_core%' AS calls_core,
  src LIKE '%for update%' AS row_lock_signal,
  src LIKE '%pg_advisory_%' AS advisory_lock_signal,
  src LIKE '%source_ref_id%'
    OR src LIKE '%client_request%'
    OR src LIKE '%idempot%' AS idempotency_signal,
  src LIKE '%cancel%'
    OR src LIKE '%revers%'
    OR src LIKE '%is_deleted%' AS lifecycle_signal
FROM functions
WHERE src ~
  '(employee_record_salary|employee_record_salary_id|gross_amount|net_paid_amount|pay_employee_salary|insert_salary|monthly_payroll|payroll_)'
ORDER BY function_schema, function_name, function_arguments;

-- 02. Salary table, FK, index, trigger, RLS, and grant fingerprints.
WITH relation AS (
  SELECT 'public.employee_record_salary'::regclass AS oid
),
columns AS (
  SELECT string_agg(
    concat_ws(
      '|',
      a.attnum::text,
      a.attname,
      pg_catalog.format_type(a.atttypid, a.atttypmod),
      a.attnotnull::text,
      coalesce(pg_get_expr(d.adbin, d.adrelid), '∅')
    ),
    E'\n' ORDER BY a.attnum
  ) AS payload
  FROM relation r
  JOIN pg_attribute a ON a.attrelid = r.oid
  LEFT JOIN pg_attrdef d
    ON d.adrelid = a.attrelid AND d.adnum = a.attnum
  WHERE a.attnum > 0 AND NOT a.attisdropped
),
constraints AS (
  SELECT string_agg(
    concat_ws('|', c.conname, c.contype, pg_get_constraintdef(c.oid, true)),
    E'\n' ORDER BY c.conname
  ) AS payload
  FROM relation r
  JOIN pg_constraint c ON c.conrelid = r.oid
),
indexes AS (
  SELECT string_agg(indexdef, E'\n' ORDER BY indexname) AS payload
  FROM pg_indexes
  WHERE schemaname = 'public'
    AND tablename = 'employee_record_salary'
),
triggers AS (
  SELECT string_agg(
    concat_ws(
      '|',
      t.tgname,
      pg_get_triggerdef(t.oid, true),
      md5(p.prosrc)
    ),
    E'\n' ORDER BY t.tgname
  ) AS payload
  FROM relation r
  JOIN pg_trigger t ON t.tgrelid = r.oid
  JOIN pg_proc p ON p.oid = t.tgfoid
  WHERE NOT t.tgisinternal
),
policies AS (
  SELECT string_agg(
    concat_ws(
      '|',
      policyname,
      permissive,
      roles::text,
      cmd,
      coalesce(qual, '∅'),
      coalesce(with_check, '∅')
    ),
    E'\n' ORDER BY policyname
  ) AS payload
  FROM pg_policies
  WHERE schemaname = 'public'
    AND tablename = 'employee_record_salary'
),
grants AS (
  SELECT string_agg(
    concat_ws('|', grantee, privilege_type, is_grantable),
    E'\n' ORDER BY grantee, privilege_type
  ) AS payload
  FROM information_schema.role_table_grants
  WHERE table_schema = 'public'
    AND table_name = 'employee_record_salary'
)
SELECT
  c.relrowsecurity AS rls_enabled,
  c.relforcerowsecurity AS rls_forced,
  md5(coalesce(columns.payload, '')) AS columns_hash,
  md5(coalesce(constraints.payload, '')) AS constraints_hash,
  md5(coalesce(indexes.payload, '')) AS indexes_hash,
  md5(coalesce(triggers.payload, '')) AS triggers_hash,
  md5(coalesce(policies.payload, '')) AS policies_hash,
  md5(coalesce(grants.payload, '')) AS grants_hash
FROM relation r
JOIN pg_class c ON c.oid = r.oid
CROSS JOIN columns
CROSS JOIN constraints
CROSS JOIN indexes
CROSS JOIN triggers
CROSS JOIN policies
CROSS JOIN grants;

-- 03. Salary amount equation and non-negative/null baseline.
SELECT
  count(*) AS salary_rows,
  count(*) FILTER (WHERE is_deleted) AS deleted_rows,
  count(*) FILTER (WHERE NOT is_deleted) AS active_rows,
  count(*) FILTER (
    WHERE net_paid_amount
      = gross_amount + bonus_amount - deduction_amount - tax_amount
  ) AS net_formula_matches,
  count(*) FILTER (
    WHERE gross_amount + bonus_amount
      = net_paid_amount + deduction_amount + tax_amount
  ) AS balance_formula_matches,
  count(*) FILTER (
    WHERE gross_amount < 0
       OR bonus_amount < 0
       OR deduction_amount < 0
       OR tax_amount < 0
       OR net_paid_amount < 0
       OR payable_amount < 0
  ) AS any_negative_amount,
  count(*) FILTER (
    WHERE payable_amount IS NOT NULL
      AND payable_amount = tax_amount
  ) AS payable_equals_tax,
  count(*) FILTER (WHERE payable_amount IS NULL) AS null_payable,
  sum(gross_amount) AS gross_total,
  sum(bonus_amount) AS bonus_total,
  sum(deduction_amount) AS deduction_total,
  sum(tax_amount) AS tax_total,
  sum(net_paid_amount) AS net_paid_total,
  coalesce(sum(payable_amount), 0::numeric) AS payable_total
FROM public.employee_record_salary;

-- 04. Tax and soft-delete lifecycle state.
SELECT
  count(*) AS salary_rows,
  count(*) FILTER (WHERE is_tax_paid) AS tax_paid_rows,
  count(*) FILTER (WHERE NOT is_tax_paid) AS tax_unpaid_rows,
  count(*) FILTER (WHERE paid_tax_at IS NOT NULL) AS paid_tax_at_rows,
  count(*) FILTER (
    WHERE is_tax_paid IS DISTINCT FROM (paid_tax_at IS NOT NULL)
  ) AS tax_state_timestamp_mismatch,
  count(*) FILTER (WHERE is_deleted) AS deleted_rows,
  count(*) FILTER (WHERE is_deleted AND deleted_at IS NULL)
    AS deleted_without_timestamp,
  count(*) FILTER (WHERE is_deleted AND deleted_by IS NULL)
    AS deleted_without_actor,
  count(*) FILTER (WHERE NOT is_deleted AND deleted_at IS NOT NULL)
    AS active_with_deleted_timestamp,
  count(*) FILTER (WHERE NOT is_deleted AND deleted_by IS NOT NULL)
    AS active_with_deleted_actor
FROM public.employee_record_salary;

-- 05. Active non-draft salary-linked journal allocation shape.
WITH active_lines AS (
  SELECT
    jl.employee_record_salary_id AS salary_id,
    jl.journal_id,
    jl.debit,
    jl.credit,
    jl.store_id AS line_store_id,
    je.company_id AS journal_company_id,
    je.store_id AS journal_store_id,
    s.company_id AS salary_company_id,
    s.store_id AS salary_store_id
  FROM public.journal_lines jl
  JOIN public.journal_entries je ON je.journal_id = jl.journal_id
  JOIN public.employee_record_salary s
    ON s.employee_record_salary_id = jl.employee_record_salary_id
  WHERE jl.employee_record_salary_id IS NOT NULL
    AND NOT jl.is_deleted
    AND NOT je.is_deleted
    AND NOT coalesce(je.is_draft, false)
),
per_journal AS (
  SELECT
    salary_id,
    journal_id,
    count(*) AS linked_lines,
    sum(debit) AS debit_total,
    sum(credit) AS credit_total
  FROM active_lines
  GROUP BY salary_id, journal_id
),
per_salary AS (
  SELECT
    salary_id,
    count(*) AS journals,
    sum(linked_lines) AS linked_lines
  FROM per_journal
  GROUP BY salary_id
)
SELECT
  (SELECT count(*) FROM public.employee_record_salary) AS salary_rows,
  count(*) AS linked_salary_rows,
  count(*) FILTER (WHERE journals = 1) AS one_journal_salary_rows,
  count(*) FILTER (WHERE journals = 2) AS two_journal_salary_rows,
  count(*) FILTER (WHERE journals BETWEEN 3 AND 5)
    AS three_to_five_journal_salary_rows,
  count(*) FILTER (WHERE journals > 5) AS over_five_journal_salary_rows,
  (SELECT count(*) FROM per_journal) AS linked_journals,
  (SELECT sum(linked_lines) FROM per_journal) AS linked_lines,
  (SELECT count(*) FROM per_journal WHERE linked_lines = 2)
    AS two_line_journals,
  (SELECT count(*) FROM per_journal WHERE debit_total = credit_total)
    AS balanced_linked_journals,
  (SELECT sum(debit_total) FROM per_journal) AS debit_total,
  (SELECT sum(credit_total) FROM per_journal) AS credit_total
FROM per_salary;

-- 06. Ownership/store mismatch and cancellation overlap.
WITH active_lines AS (
  SELECT
    jl.employee_record_salary_id AS salary_id,
    jl.store_id AS line_store_id,
    je.store_id AS journal_store_id,
    je.company_id AS journal_company_id,
    je.cancellation_journal_id,
    je.cancels_journal_id,
    s.company_id AS salary_company_id,
    s.store_id AS salary_store_id,
    s.is_deleted AS salary_deleted
  FROM public.journal_lines jl
  JOIN public.journal_entries je ON je.journal_id = jl.journal_id
  JOIN public.employee_record_salary s
    ON s.employee_record_salary_id = jl.employee_record_salary_id
  WHERE jl.employee_record_salary_id IS NOT NULL
    AND NOT jl.is_deleted
    AND NOT je.is_deleted
    AND NOT coalesce(je.is_draft, false)
)
SELECT
  count(*) AS active_linked_lines,
  count(DISTINCT salary_id) AS linked_salary_rows,
  count(*) FILTER (
    WHERE salary_company_id IS DISTINCT FROM journal_company_id
  ) AS company_mismatch_lines,
  count(*) FILTER (
    WHERE line_store_id IS NOT NULL
      AND salary_store_id IS DISTINCT FROM line_store_id
  ) AS salary_line_store_mismatch,
  count(*) FILTER (
    WHERE journal_store_id IS NOT NULL
      AND salary_store_id IS DISTINCT FROM journal_store_id
  ) AS salary_journal_store_mismatch,
  count(*) FILTER (WHERE salary_deleted) AS deleted_salary_lines,
  count(DISTINCT salary_id) FILTER (WHERE salary_deleted)
    AS deleted_salary_rows,
  count(*) FILTER (
    WHERE cancellation_journal_id IS NOT NULL
       OR cancels_journal_id IS NOT NULL
  ) AS cancellation_linked_lines,
  count(*) FILTER (
    WHERE salary_deleted
      AND (
        cancellation_journal_id IS NOT NULL
        OR cancels_journal_id IS NOT NULL
      )
  ) AS deleted_and_cancellation_linked_lines,
  count(*) FILTER (
    WHERE salary_deleted
      AND cancellation_journal_id IS NULL
      AND cancels_journal_id IS NULL
  ) AS deleted_without_cancellation_lines
FROM active_lines;

-- 07. Account-side signatures for salary-linked active journals.
WITH active_lines AS (
  SELECT
    a.account_code,
    a.account_type,
    a.category_tag,
    a.statement_category,
    a.statement_detail_category,
    a.account_group,
    jl.debit,
    jl.credit
  FROM public.journal_lines jl
  JOIN public.journal_entries je ON je.journal_id = jl.journal_id
  JOIN public.accounts a ON a.account_id = jl.account_id
  WHERE jl.employee_record_salary_id IS NOT NULL
    AND NOT jl.is_deleted
    AND NOT je.is_deleted
    AND NOT coalesce(je.is_draft, false)
)
SELECT
  account_code,
  account_type,
  category_tag,
  statement_category,
  statement_detail_category,
  account_group,
  count(*) AS linked_lines,
  count(*) FILTER (WHERE debit > 0) AS debit_lines,
  count(*) FILTER (WHERE credit > 0) AS credit_lines,
  sum(debit) AS debit_total,
  sum(credit) AS credit_total
FROM active_lines
GROUP BY
  account_code,
  account_type,
  category_tag,
  statement_category,
  statement_detail_category,
  account_group
ORDER BY account_code;

-- 08. Opaque payroll semantic fingerprint.
WITH payloads AS (
  SELECT concat_ws(
    '|',
    s.employee_record_salary_id::text,
    s.company_id::text,
    s.store_id::text,
    s.user_id::text,
    s.period_month::text,
    s.cash_location_id::text,
    s.currency_id::text,
    s.gross_amount::text,
    s.bonus_amount::text,
    s.deduction_amount::text,
    s.tax_amount::text,
    s.net_paid_amount::text,
    coalesce(s.payable_amount::text, '∅'),
    s.is_tax_paid::text,
    s.is_deleted::text
  ) AS payload
  FROM public.employee_record_salary s
)
SELECT
  count(*) AS salary_rows,
  md5(string_agg(payload, E'\n' ORDER BY payload)) AS fingerprint
FROM payloads;
