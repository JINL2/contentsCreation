/*
  ERP journal regression, concurrency, and cron preflight — READ ONLY

  Every executable statement is SELECT or WITH ... SELECT.
  Run the exact same file before and after a release.
  Never persist results in the production database from this file.
  Export results to the controlled release artifact instead.

  IMPORTANT:
  A release runner must execute all statements in one database session inside:
    BEGIN TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY;
    ... this file ...
    COMMIT;
  Transaction control is intentionally omitted so this file stays SELECT-only.
*/

-- 01. Environment required for canonical fingerprints.
SELECT
  current_setting('TimeZone') AS database_timezone,
  current_setting('server_version_num') AS server_version_num,
  EXISTS (
    SELECT 1
    FROM pg_extension
    WHERE extname = 'pgcrypto'
  ) AS pgcrypto_installed,
  EXISTS (
    SELECT 1
    FROM pg_extension
    WHERE extname = 'pg_cron'
  ) AS pg_cron_installed,
  (
    SELECT n.nspname
    FROM pg_extension e
    JOIN pg_namespace n ON n.oid = e.extnamespace
    WHERE e.extname = 'pgcrypto'
  ) AS pgcrypto_schema;

-- 02. Constraint definitions. Unexpected pre/post hash drift is a stop.
WITH scoped_tables(table_name) AS (
  VALUES
    ('journal_entries'),
    ('journal_lines'),
    ('fiscal_years'),
    ('fiscal_periods'),
    ('journal_change_log'),
    ('store_opening_staging')
)
SELECT
  n.nspname AS schema_name,
  c.relname AS table_name,
  con.conname AS constraint_name,
  CASE con.contype
    WHEN 'p' THEN 'PRIMARY KEY'
    WHEN 'f' THEN 'FOREIGN KEY'
    WHEN 'u' THEN 'UNIQUE'
    WHEN 'c' THEN 'CHECK'
    WHEN 'x' THEN 'EXCLUDE'
    ELSE con.contype::text
  END AS constraint_type,
  con.convalidated AS validated,
  md5(pg_get_constraintdef(con.oid, true)) AS definition_hash
FROM pg_constraint con
JOIN pg_class c ON c.oid = con.conrelid
JOIN pg_namespace n ON n.oid = c.relnamespace
JOIN scoped_tables s ON s.table_name = c.relname
WHERE n.nspname = 'public'
ORDER BY c.relname, constraint_type, con.conname;

-- 03. Index definitions and state.
WITH scoped_tables(table_name) AS (
  VALUES
    ('journal_entries'),
    ('journal_lines'),
    ('fiscal_years'),
    ('fiscal_periods'),
    ('journal_change_log'),
    ('store_opening_staging')
)
SELECT
  n.nspname AS schema_name,
  c.relname AS table_name,
  i.relname AS index_name,
  x.indisprimary AS is_primary,
  x.indisunique AS is_unique,
  x.indisvalid AS is_valid,
  x.indisready AS is_ready,
  md5(pg_get_indexdef(i.oid)) AS definition_hash
FROM pg_index x
JOIN pg_class c ON c.oid = x.indrelid
JOIN pg_namespace n ON n.oid = c.relnamespace
JOIN pg_class i ON i.oid = x.indexrelid
JOIN scoped_tables s ON s.table_name = c.relname
WHERE n.nspname = 'public'
ORDER BY c.relname, i.relname;

-- 04. Journal trigger definitions and trigger-function hashes.
SELECT
  tn.nspname AS table_schema,
  tc.relname AS table_name,
  t.tgname AS trigger_name,
  t.tgenabled AS enabled_state,
  fn.nspname AS function_schema,
  p.proname AS function_name,
  pg_get_function_identity_arguments(p.oid) AS identity_arguments,
  md5(pg_get_triggerdef(t.oid, true)) AS trigger_definition_hash,
  md5(pg_get_functiondef(p.oid)) AS function_definition_hash
FROM pg_trigger t
JOIN pg_class tc ON tc.oid = t.tgrelid
JOIN pg_namespace tn ON tn.oid = tc.relnamespace
JOIN pg_proc p ON p.oid = t.tgfoid
JOIN pg_namespace fn ON fn.oid = p.pronamespace
WHERE NOT t.tgisinternal
  AND tn.nspname = 'public'
  AND tc.relname IN ('journal_entries', 'journal_lines')
ORDER BY tc.relname, t.tgname;

-- 05. Effective write/call-path routine inventory without returning bodies.
WITH routines AS (
  SELECT
    p.oid,
    n.nspname,
    p.proname,
    p.prosecdef,
    pg_get_function_identity_arguments(p.oid) AS identity_arguments,
    pg_get_functiondef(p.oid) AS definition
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname IN ('public', 'private')
    AND p.prokind IN ('f', 'p')
),
classified AS (
  SELECT
    r.*,
    lower(r.definition) AS body_lower,
    (
      lower(r.definition) ~
        '(insert[[:space:]]+into|update|delete[[:space:]]+from)'
        '[[:space:]]+(public[.])?(journal_entries|journal_lines|'
        'store_opening_staging)'
    ) AS direct_journal_dml,
    (
      lower(r.definition) LIKE '%_journal_write_core%'
      OR lower(r.definition) LIKE '%insert_journal_with_everything_utc%'
      OR lower(r.definition) LIKE '%insert_journal_system%'
      OR lower(r.definition) LIKE '%cancel_journal_with_everything_utc%'
      OR lower(r.definition) LIKE '%_opening_write_journal%'
      OR lower(r.definition) LIKE '%_opening_cancel_journal%'
      OR lower(r.definition) LIKE '%run_owner_withdrawal_closing%'
      OR lower(r.definition) LIKE '%process_all_depreciation%'
      OR lower(r.definition) LIKE '%post_due_depreciation%'
      OR lower(r.definition) LIKE '%post_due_prepaid_amortization%'
      OR lower(r.definition) LIKE '%post_due_deferred_amortization%'
    ) AS calls_relevant_path
  FROM routines r
)
SELECT
  c.nspname AS schema_name,
  c.proname AS routine_name,
  c.identity_arguments,
  c.prosecdef AS security_definer,
  c.direct_journal_dml,
  c.calls_relevant_path,
  c.body_lower LIKE '%pg_advisory_%' AS uses_advisory_lock,
  c.body_lower ~ (
    'for[[:space:]]+(no[[:space:]]+key[[:space:]]+)?update|'
    'for[[:space:]]+(key[[:space:]]+)?share'
  ) AS uses_row_lock,
  c.body_lower LIKE '%on conflict%' AS uses_on_conflict,
  c.body_lower LIKE '%unique_violation%' AS handles_unique_violation,
  c.body_lower LIKE '%description%' AS references_description,
  c.body_lower LIKE '%source_ref_id%' AS references_source_ref,
  c.body_lower LIKE '%idempot%' AS references_idempotency,
  coalesce(s.calls, 0) AS observed_calls,
  md5(c.definition) AS definition_hash
FROM classified c
LEFT JOIN pg_stat_user_functions s ON s.funcid = c.oid
WHERE c.direct_journal_dml OR c.calls_relevant_path
ORDER BY c.nspname, c.proname, c.identity_arguments;

-- 06. Lock/idempotency coverage summary for the current routine surface.
WITH routines AS (
  SELECT
    p.oid,
    n.nspname,
    p.proname,
    lower(pg_get_functiondef(p.oid)) AS body_lower
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname IN ('public', 'private')
    AND p.prokind IN ('f', 'p')
),
classified AS (
  SELECT
    *,
    body_lower ~ (
      '(insert[[:space:]]+into|update|delete[[:space:]]+from)'
      '[[:space:]]+(public[.])?(journal_entries|journal_lines|'
      'store_opening_staging)'
    ) AS direct_journal_dml,
    (
      body_lower LIKE '%_journal_write_core%'
      OR body_lower LIKE '%insert_journal_with_everything_utc%'
      OR body_lower LIKE '%insert_journal_system%'
      OR body_lower LIKE '%cancel_journal_with_everything_utc%'
      OR body_lower LIKE '%_opening_write_journal%'
      OR body_lower LIKE '%_opening_cancel_journal%'
      OR body_lower LIKE '%run_owner_withdrawal_closing%'
      OR body_lower LIKE '%process_all_depreciation%'
      OR body_lower LIKE '%post_due_depreciation%'
      OR body_lower LIKE '%post_due_prepaid_amortization%'
      OR body_lower LIKE '%post_due_deferred_amortization%'
    ) AS calls_relevant_path
  FROM routines
),
surface AS (
  SELECT *
  FROM classified
  WHERE direct_journal_dml OR calls_relevant_path
)
SELECT
  count(*) AS relevant_routine_count,
  count(*) FILTER (WHERE direct_journal_dml) AS direct_dml_count,
  count(*) FILTER (
    WHERE body_lower LIKE '%pg_advisory_%'
  ) AS advisory_lock_count,
  count(*) FILTER (
    WHERE body_lower ~ (
      'for[[:space:]]+(no[[:space:]]+key[[:space:]]+)?update|'
      'for[[:space:]]+(key[[:space:]]+)?share'
    )
  ) AS row_lock_count,
  count(*) FILTER (
    WHERE body_lower LIKE '%on conflict%'
  ) AS on_conflict_count,
  count(*) FILTER (
    WHERE body_lower LIKE '%source_ref_id%'
       OR body_lower LIKE '%idempot%'
  ) AS source_or_idempotency_reference_count
FROM surface;

-- 07. Relevant cron metadata. Command text is intentionally not returned.
WITH jobs AS (
  SELECT
    j.jobid,
    j.schedule,
    j.active,
    j.database,
    j.username,
    j.command,
    lower(j.command) AS command_lower
  FROM cron.job j
)
SELECT
  jobid,
  schedule,
  active,
  database,
  username,
  md5(command) AS command_hash,
  command_lower ~ 'journal|integrity' AS journal_or_integrity,
  command_lower ~ 'closing|year_end' AS closing,
  command_lower ~ 'depreciation' AS depreciation,
  command_lower ~ 'amortization|deferred' AS amortization_or_deferred,
  command_lower ~ 'opening' AS opening
FROM jobs
WHERE command_lower ~ (
  'journal|integrity|closing|year_end|depreciation|'
  'amortization|deferred|opening'
)
ORDER BY jobid;

-- 08. Relevant cron run history, without commands or return messages.
WITH relevant_jobs AS (
  SELECT j.jobid
  FROM cron.job j
  WHERE lower(j.command) ~ (
    'journal|integrity|closing|year_end|depreciation|'
    'amortization|deferred|opening'
  )
)
SELECT
  j.jobid,
  count(r.*) AS run_count,
  count(*) FILTER (WHERE r.status = 'succeeded') AS succeeded_count,
  count(*) FILTER (WHERE r.status = 'failed') AS failed_count,
  max(r.end_time) FILTER (WHERE r.status = 'succeeded') AS last_success_at,
  max(r.end_time) FILTER (WHERE r.status = 'failed') AS last_failure_at,
  count(*) FILTER (
    WHERE r.status = 'failed'
      AND r.start_time >= now() - interval '30 days'
  ) AS failures_last_30_days
FROM relevant_jobs j
LEFT JOIN cron.job_run_details r ON r.jobid = j.jobid
GROUP BY j.jobid
ORDER BY j.jobid;

-- 09. Strict-zero accounting invariants.
WITH active_headers AS (
  SELECT *
  FROM public.journal_entries
  WHERE is_deleted = false
    AND coalesce(is_draft, false) = false
),
active_lines AS (
  SELECT jl.*
  FROM public.journal_lines jl
  JOIN active_headers h ON h.journal_id = jl.journal_id
  WHERE jl.is_deleted = false
),
line_agg AS (
  SELECT
    journal_id,
    count(*) AS line_count,
    coalesce(sum(debit), 0::numeric) AS debit_total,
    coalesce(sum(credit), 0::numeric) AS credit_total
  FROM active_lines
  GROUP BY journal_id
)
SELECT
  (SELECT count(*) FROM active_headers) AS active_finalized_journals,
  (SELECT count(*) FROM active_lines) AS active_lines,
  count(*) FILTER (
    WHERE coalesce(la.line_count, 0) = 0
  ) AS orphan_headers,
  (
    SELECT count(*)
    FROM public.journal_lines jl
    LEFT JOIN active_headers h ON h.journal_id = jl.journal_id
    WHERE jl.is_deleted = false
      AND h.journal_id IS NULL
  ) AS orphan_lines,
  count(*) FILTER (
    WHERE coalesce(la.line_count, 0) < 2
  ) AS journals_with_fewer_than_two_lines,
  count(*) FILTER (
    WHERE coalesce(la.debit_total, 0) <> coalesce(la.credit_total, 0)
  ) AS imbalance_count,
  coalesce(
    sum(abs(coalesce(la.debit_total, 0) - coalesce(la.credit_total, 0)))
      FILTER (
        WHERE coalesce(la.debit_total, 0)
           <> coalesce(la.credit_total, 0)
      ),
    0::numeric
  ) AS total_absolute_imbalance,
  count(*) FILTER (
    WHERE h.txn_total_amount IS NOT NULL
      AND h.txn_total_amount <> coalesce(la.debit_total, 0)
  ) AS txn_total_vs_debit_mismatch_count
FROM active_headers h
LEFT JOIN line_agg la ON la.journal_id = h.journal_id;

-- 10. Period debt baseline. Existing debt must not increase.
WITH active_headers AS (
  SELECT
    je.*,
    (je.entry_date_utc AT TIME ZONE 'UTC')::date AS accounting_date
  FROM public.journal_entries je
  WHERE je.is_deleted = false
    AND coalesce(je.is_draft, false) = false
),
candidate AS (
  SELECT
    h.journal_id,
    count(DISTINCT fp.period_id) AS candidate_count
  FROM active_headers h
  LEFT JOIN public.fiscal_years fy
    ON fy.company_id = h.company_id
  LEFT JOIN public.fiscal_periods fp
    ON fp.fiscal_year_id = fy.fiscal_year_id
   AND h.accounting_date BETWEEN fp.start_date AND fp.end_date
  GROUP BY h.journal_id
),
assigned AS (
  SELECT
    h.journal_id,
    h.period_id,
    fy.company_id AS assigned_period_company,
    fp.start_date,
    fp.end_date,
    h.company_id,
    h.accounting_date
  FROM active_headers h
  LEFT JOIN public.fiscal_periods fp ON fp.period_id = h.period_id
  LEFT JOIN public.fiscal_years fy
    ON fy.fiscal_year_id = fp.fiscal_year_id
)
SELECT
  count(*) AS active_finalized_journals,
  count(*) FILTER (WHERE a.period_id IS NOT NULL) AS assigned_periods,
  count(*) FILTER (WHERE a.period_id IS NULL) AS null_periods,
  count(*) FILTER (
    WHERE a.period_id IS NOT NULL
      AND a.assigned_period_company = a.company_id
  ) AS matching_company_assigned_periods,
  count(*) FILTER (
    WHERE a.period_id IS NOT NULL
      AND a.assigned_period_company IS DISTINCT FROM a.company_id
  ) AS cross_company_assigned_periods,
  count(*) FILTER (
    WHERE a.period_id IS NOT NULL
      AND a.assigned_period_company = a.company_id
      AND a.accounting_date NOT BETWEEN a.start_date AND a.end_date
  ) AS same_company_out_of_range_periods,
  count(*) FILTER (WHERE c.candidate_count = 0) AS zero_period_candidates,
  count(*) FILTER (WHERE c.candidate_count = 1) AS one_period_candidate,
  count(*) FILTER (WHERE c.candidate_count > 1) AS multiple_period_candidates
FROM assigned a
JOIN candidate c ON c.journal_id = a.journal_id;

-- 11. Cancellation relationship, amount, dimension, and currency invariants.
WITH active_headers AS (
  SELECT *
  FROM public.journal_entries
  WHERE is_deleted = false
    AND coalesce(is_draft, false) = false
),
forward AS (
  SELECT
    o.journal_id AS original_id,
    o.company_id AS original_company,
    o.currency_id AS original_currency,
    o.cancellation_journal_id AS cancellation_id,
    c.company_id AS cancellation_company,
    c.currency_id AS cancellation_currency,
    c.cancels_journal_id AS reverse_original_id
  FROM active_headers o
  LEFT JOIN active_headers c
    ON c.journal_id = o.cancellation_journal_id
  WHERE o.cancellation_journal_id IS NOT NULL
),
original_dimensions AS (
  SELECT
    f.original_id,
    jsonb_build_array(
      jl.account_id,
      jl.store_id,
      jl.counterparty_id,
      jl.fixed_asset_id,
      jl.debt_id,
      jl.cash_location_id,
      jl.prepaid_rent_id,
      jl.employee_record_salary_id,
      jl.inventory_impairment_id
    ) AS dimension_key,
    sum(jl.debit) AS debit_total,
    sum(jl.credit) AS credit_total
  FROM forward f
  JOIN public.journal_lines jl ON jl.journal_id = f.original_id
  WHERE jl.is_deleted = false
  GROUP BY f.original_id, dimension_key
),
cancellation_dimensions AS (
  SELECT
    f.original_id,
    jsonb_build_array(
      jl.account_id,
      jl.store_id,
      jl.counterparty_id,
      jl.fixed_asset_id,
      jl.debt_id,
      jl.cash_location_id,
      jl.prepaid_rent_id,
      jl.employee_record_salary_id,
      jl.inventory_impairment_id
    ) AS dimension_key,
    sum(jl.debit) AS debit_total,
    sum(jl.credit) AS credit_total
  FROM forward f
  JOIN public.journal_lines jl ON jl.journal_id = f.cancellation_id
  WHERE jl.is_deleted = false
  GROUP BY f.original_id, dimension_key
),
dimension_compare AS (
  SELECT
    coalesce(o.original_id, c.original_id) AS original_id,
    coalesce(o.dimension_key, c.dimension_key) AS dimension_key,
    o.debit_total AS original_debit,
    o.credit_total AS original_credit,
    c.debit_total AS cancellation_debit,
    c.credit_total AS cancellation_credit
  FROM original_dimensions o
  FULL JOIN cancellation_dimensions c
    ON c.original_id = o.original_id
   AND c.dimension_key = o.dimension_key
),
pair_mismatch AS (
  SELECT DISTINCT original_id
  FROM dimension_compare
  WHERE original_debit IS DISTINCT FROM cancellation_credit
     OR original_credit IS DISTINCT FROM cancellation_debit
),
duplicate_forward AS (
  SELECT cancellation_journal_id
  FROM active_headers
  WHERE cancellation_journal_id IS NOT NULL
  GROUP BY cancellation_journal_id
  HAVING count(*) > 1
),
duplicate_reverse AS (
  SELECT cancels_journal_id
  FROM active_headers
  WHERE cancels_journal_id IS NOT NULL
  GROUP BY cancels_journal_id
  HAVING count(*) > 1
)
SELECT
  (SELECT count(*) FROM forward) AS forward_pair_count,
  (
    SELECT count(*)
    FROM forward
    WHERE reverse_original_id IS DISTINCT FROM original_id
       OR cancellation_company IS DISTINCT FROM original_company
  ) AS relationship_or_company_mismatch_count,
  (SELECT count(*) FROM pair_mismatch) AS antisymmetry_mismatch_count,
  (
    SELECT count(*)
    FROM forward
    WHERE cancellation_currency IS DISTINCT FROM original_currency
  ) AS currency_mismatch_count,
  (SELECT count(*) FROM duplicate_forward)
    AS duplicate_forward_target_groups,
  (SELECT count(*) FROM duplicate_reverse)
    AS duplicate_reverse_target_groups;

-- 12. Current source/idempotency coverage.
WITH active_headers AS (
  SELECT *
  FROM public.journal_entries
  WHERE is_deleted = false
    AND coalesce(is_draft, false) = false
)
SELECT
  count(*) AS active_finalized_journals,
  count(*) FILTER (
    WHERE source_ref_id IS NOT NULL
  ) AS with_source_ref_id,
  count(*) FILTER (
    WHERE erp_event_kind IS NOT NULL
  ) AS with_erp_event_kind,
  count(*) FILTER (
    WHERE source_ref_id IS NOT NULL
      AND erp_event_kind IS NOT NULL
  ) AS with_company_event_source_tuple,
  count(*) FILTER (
    WHERE origin = 'system'
  ) AS origin_system,
  count(*) FILTER (
    WHERE cancellation_journal_id IS NOT NULL
  ) AS cancellation_forward_links,
  count(*) FILTER (
    WHERE cancels_journal_id IS NOT NULL
  ) AS cancellation_reverse_links
FROM active_headers;

-- 13. Classification/global fingerprint.
WITH active_headers AS (
  SELECT *
  FROM public.journal_entries
  WHERE is_deleted = false
    AND coalesce(is_draft, false) = false
),
header_group AS (
  SELECT
    coalesce(h.origin, '∅') AS origin,
    coalesce(h.flow, '∅') AS flow,
    coalesce(h.journal_type, '∅') AS journal_type,
    coalesce(h.journal_detail_type, '∅') AS journal_detail_type,
    coalesce(h.source_ref_type, '∅') AS source_ref_type,
    coalesce(h.erp_event_kind, '∅') AS erp_event_kind,
    (h.cancellation_journal_id IS NOT NULL) AS has_cancellation,
    (h.cancels_journal_id IS NOT NULL) AS is_cancellation,
    count(DISTINCT h.journal_id) AS journal_count,
    coalesce(sum(h.txn_total_amount), 0::numeric) AS header_amount_total
  FROM active_headers h
  GROUP BY
    coalesce(h.origin, '∅'),
    coalesce(h.flow, '∅'),
    coalesce(h.journal_type, '∅'),
    coalesce(h.journal_detail_type, '∅'),
    coalesce(h.source_ref_type, '∅'),
    coalesce(h.erp_event_kind, '∅'),
    has_cancellation,
    is_cancellation
),
line_group AS (
  SELECT
    coalesce(h.origin, '∅') AS origin,
    coalesce(h.flow, '∅') AS flow,
    coalesce(h.journal_type, '∅') AS journal_type,
    coalesce(h.journal_detail_type, '∅') AS journal_detail_type,
    coalesce(h.source_ref_type, '∅') AS source_ref_type,
    coalesce(h.erp_event_kind, '∅') AS erp_event_kind,
    (h.cancellation_journal_id IS NOT NULL) AS has_cancellation,
    (h.cancels_journal_id IS NOT NULL) AS is_cancellation,
    count(l.line_id) AS line_count,
    coalesce(sum(l.debit), 0::numeric) AS debit_total,
    coalesce(sum(l.credit), 0::numeric) AS credit_total,
    coalesce(sum(l.debit - l.credit), 0::numeric) AS signed_total,
    coalesce(sum(l.debit + l.credit), 0::numeric) AS gross_activity
  FROM active_headers h
  JOIN public.journal_lines l ON l.journal_id = h.journal_id
  WHERE l.is_deleted = false
  GROUP BY
    coalesce(h.origin, '∅'),
    coalesce(h.flow, '∅'),
    coalesce(h.journal_type, '∅'),
    coalesce(h.journal_detail_type, '∅'),
    coalesce(h.source_ref_type, '∅'),
    coalesce(h.erp_event_kind, '∅'),
    has_cancellation,
    is_cancellation
),
grouped AS (
  SELECT
    h.origin,
    h.flow,
    h.journal_type,
    h.journal_detail_type,
    h.source_ref_type,
    h.erp_event_kind,
    h.has_cancellation,
    h.is_cancellation,
    h.journal_count,
    l.line_count,
    l.debit_total,
    l.credit_total,
    l.signed_total,
    l.gross_activity,
    h.header_amount_total
  FROM header_group h
  JOIN line_group l USING (
    origin,
    flow,
    journal_type,
    journal_detail_type,
    source_ref_type,
    erp_event_kind,
    has_cancellation,
    is_cancellation
  )
),
serialized AS (
  SELECT
    concat_ws(
      '|',
      origin,
      flow,
      journal_type,
      journal_detail_type,
      source_ref_type,
      erp_event_kind,
      has_cancellation::text,
      is_cancellation::text,
      journal_count::text,
      line_count::text,
      debit_total::text,
      credit_total::text,
      signed_total::text,
      gross_activity::text,
      header_amount_total::text
    ) AS payload
  FROM grouped
)
SELECT
  count(*) AS grouped_row_count,
  md5(string_agg(payload, E'\n' ORDER BY payload)) AS fingerprint
FROM serialized;

-- 14. Company fingerprint.
WITH active_headers AS (
  SELECT *
  FROM public.journal_entries
  WHERE is_deleted = false
    AND coalesce(is_draft, false) = false
),
active_lines AS (
  SELECT jl.*
  FROM public.journal_lines jl
  JOIN active_headers h ON h.journal_id = jl.journal_id
  WHERE jl.is_deleted = false
),
grouped AS (
  SELECT
    h.company_id,
    count(DISTINCT h.journal_id) AS journal_count,
    count(l.line_id) AS line_count,
    sum(l.debit) AS debit_total,
    sum(l.credit) AS credit_total,
    sum(l.debit - l.credit) AS signed_total,
    sum(l.debit + l.credit) AS gross_activity
  FROM active_headers h
  JOIN active_lines l ON l.journal_id = h.journal_id
  GROUP BY h.company_id
),
serialized AS (
  SELECT concat_ws(
    '|',
    company_id::text,
    journal_count::text,
    line_count::text,
    debit_total::text,
    credit_total::text,
    signed_total::text,
    gross_activity::text
  ) AS payload
  FROM grouped
)
SELECT
  count(*) AS grouped_row_count,
  md5(string_agg(payload, E'\n' ORDER BY payload)) AS fingerprint
FROM serialized;

-- 15. Company + accounting-date fingerprint.
WITH active_headers AS (
  SELECT
    je.*,
    (je.entry_date_utc AT TIME ZONE 'UTC')::date AS accounting_date
  FROM public.journal_entries je
  WHERE je.is_deleted = false
    AND coalesce(je.is_draft, false) = false
),
grouped AS (
  SELECT
    h.company_id,
    h.accounting_date,
    count(DISTINCT h.journal_id) AS journal_count,
    count(l.line_id) AS line_count,
    sum(l.debit) AS debit_total,
    sum(l.credit) AS credit_total,
    sum(l.debit - l.credit) AS signed_total
  FROM active_headers h
  JOIN public.journal_lines l ON l.journal_id = h.journal_id
  WHERE l.is_deleted = false
  GROUP BY h.company_id, h.accounting_date
),
serialized AS (
  SELECT concat_ws(
    '|',
    company_id::text,
    accounting_date::text,
    journal_count::text,
    line_count::text,
    debit_total::text,
    credit_total::text,
    signed_total::text
  ) AS payload
  FROM grouped
)
SELECT
  count(*) AS grouped_row_count,
  md5(string_agg(payload, E'\n' ORDER BY payload)) AS fingerprint
FROM serialized;

-- 16. Company + period fingerprint.
WITH active_headers AS (
  SELECT *
  FROM public.journal_entries
  WHERE is_deleted = false
    AND coalesce(is_draft, false) = false
),
grouped AS (
  SELECT
    h.company_id,
    h.period_id,
    count(DISTINCT h.journal_id) AS journal_count,
    count(l.line_id) AS line_count,
    sum(l.debit) AS debit_total,
    sum(l.credit) AS credit_total,
    sum(l.debit - l.credit) AS signed_total
  FROM active_headers h
  JOIN public.journal_lines l ON l.journal_id = h.journal_id
  WHERE l.is_deleted = false
  GROUP BY h.company_id, h.period_id
),
serialized AS (
  SELECT concat_ws(
    '|',
    company_id::text,
    coalesce(period_id::text, '∅'),
    journal_count::text,
    line_count::text,
    debit_total::text,
    credit_total::text,
    signed_total::text
  ) AS payload
  FROM grouped
)
SELECT
  count(*) AS grouped_row_count,
  md5(string_agg(payload, E'\n' ORDER BY payload)) AS fingerprint
FROM serialized;

-- 17. Company + account fingerprint.
WITH active_headers AS (
  SELECT *
  FROM public.journal_entries
  WHERE is_deleted = false
    AND coalesce(is_draft, false) = false
),
grouped AS (
  SELECT
    h.company_id,
    l.account_id,
    count(DISTINCT h.journal_id) AS journal_count,
    count(l.line_id) AS line_count,
    sum(l.debit) AS debit_total,
    sum(l.credit) AS credit_total,
    sum(l.debit - l.credit) AS signed_total
  FROM active_headers h
  JOIN public.journal_lines l ON l.journal_id = h.journal_id
  WHERE l.is_deleted = false
  GROUP BY h.company_id, l.account_id
),
serialized AS (
  SELECT concat_ws(
    '|',
    company_id::text,
    account_id::text,
    journal_count::text,
    line_count::text,
    debit_total::text,
    credit_total::text,
    signed_total::text
  ) AS payload
  FROM grouped
)
SELECT
  count(*) AS grouped_row_count,
  md5(string_agg(payload, E'\n' ORDER BY payload)) AS fingerprint
FROM serialized;

-- 18. Company + store fingerprint.
WITH active_headers AS (
  SELECT *
  FROM public.journal_entries
  WHERE is_deleted = false
    AND coalesce(is_draft, false) = false
),
grouped AS (
  SELECT
    h.company_id,
    h.store_id,
    count(DISTINCT h.journal_id) AS journal_count,
    count(l.line_id) AS line_count,
    sum(l.debit) AS debit_total,
    sum(l.credit) AS credit_total,
    sum(l.debit - l.credit) AS signed_total
  FROM active_headers h
  JOIN public.journal_lines l ON l.journal_id = h.journal_id
  WHERE l.is_deleted = false
  GROUP BY h.company_id, h.store_id
),
serialized AS (
  SELECT concat_ws(
    '|',
    company_id::text,
    coalesce(store_id::text, '∅'),
    journal_count::text,
    line_count::text,
    debit_total::text,
    credit_total::text,
    signed_total::text
  ) AS payload
  FROM grouped
)
SELECT
  count(*) AS grouped_row_count,
  md5(string_agg(payload, E'\n' ORDER BY payload)) AS fingerprint
FROM serialized;

-- 19. Company + currency fingerprint.
WITH active_headers AS (
  SELECT *
  FROM public.journal_entries
  WHERE is_deleted = false
    AND coalesce(is_draft, false) = false
),
grouped AS (
  SELECT
    h.company_id,
    h.currency_id,
    count(DISTINCT h.journal_id) AS journal_count,
    count(l.line_id) AS line_count,
    sum(l.debit) AS debit_total,
    sum(l.credit) AS credit_total,
    sum(l.debit - l.credit) AS signed_total
  FROM active_headers h
  JOIN public.journal_lines l ON l.journal_id = h.journal_id
  WHERE l.is_deleted = false
  GROUP BY h.company_id, h.currency_id
),
serialized AS (
  SELECT concat_ws(
    '|',
    company_id::text,
    coalesce(currency_id::text, '∅'),
    journal_count::text,
    line_count::text,
    debit_total::text,
    credit_total::text,
    signed_total::text
  ) AS payload
  FROM grouped
)
SELECT
  count(*) AS grouped_row_count,
  md5(string_agg(payload, E'\n' ORDER BY payload)) AS fingerprint
FROM serialized;

-- 20. Detail + event + lifecycle fingerprint.
WITH active_headers AS (
  SELECT *
  FROM public.journal_entries
  WHERE is_deleted = false
    AND coalesce(is_draft, false) = false
),
grouped AS (
  SELECT
    h.journal_detail_type,
    h.erp_event_kind,
    h.origin,
    h.flow,
    (h.cancellation_journal_id IS NOT NULL) AS has_cancellation,
    (h.cancels_journal_id IS NOT NULL) AS is_cancellation,
    count(DISTINCT h.journal_id) AS journal_count,
    count(l.line_id) AS line_count,
    sum(l.debit) AS debit_total,
    sum(l.credit) AS credit_total,
    sum(l.debit - l.credit) AS signed_total
  FROM active_headers h
  JOIN public.journal_lines l ON l.journal_id = h.journal_id
  WHERE l.is_deleted = false
  GROUP BY
    h.journal_detail_type,
    h.erp_event_kind,
    h.origin,
    h.flow,
    has_cancellation,
    is_cancellation
),
serialized AS (
  SELECT concat_ws(
    '|',
    coalesce(journal_detail_type, '∅'),
    coalesce(erp_event_kind, '∅'),
    coalesce(origin, '∅'),
    coalesce(flow, '∅'),
    has_cancellation::text,
    is_cancellation::text,
    journal_count::text,
    line_count::text,
    debit_total::text,
    credit_total::text,
    signed_total::text
  ) AS payload
  FROM grouped
)
SELECT
  count(*) AS grouped_row_count,
  md5(string_agg(payload, E'\n' ORDER BY payload)) AS fingerprint
FROM serialized;
