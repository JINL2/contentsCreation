/*
  ERP journal prepaid/deferred amortization semantic preflight — READ ONLY

  Every executable statement is SELECT or WITH ... SELECT.
  Run all statements in one REPEATABLE READ, READ ONLY transaction.
  A schedule-count mismatch is reported as historical debt; this file does not
  assume that every inactive contract was completed by the monthly cron path.
*/

-- 01. Direct amortization functions and behavioral signals.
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
  src LIKE '%prepaid_rent%' AS prepaid_reference,
  src LIKE '%deferred_expense%' AS deferred_reference,
  src LIKE '%scheduled_journal_posting%' AS schedule_reference,
  src ~ '\minsert\s+into\s+(public\.)?prepaid_rent\M'
    AS inserts_prepaid,
  src ~ '\mupdate\s+(public\.)?prepaid_rent\M'
    AS updates_prepaid,
  src ~ '\minsert\s+into\s+(public\.)?deferred_expense\M'
    AS inserts_deferred,
  src ~ '\mupdate\s+(public\.)?deferred_expense\M'
    AS updates_deferred,
  src ~ '\minsert\s+into\s+(public\.)?scheduled_journal_posting\M'
    AS inserts_schedule,
  src ~ '\mupdate\s+(public\.)?scheduled_journal_posting\M'
    AS updates_schedule,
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
    OR src LIKE '%terminat%'
    OR src LIKE '%is_active%' AS lifecycle_signal
FROM functions
WHERE src LIKE '%prepaid_rent%'
   OR src LIKE '%deferred_expense%'
   OR src LIKE '%scheduled_journal_posting%'
   OR function_name IN (
     'post_due_prepaid_amortization',
     'post_due_deferred_amortization',
     'terminate_prepaid_rent',
     'create_deferred_expense'
   )
ORDER BY function_schema, function_name, function_arguments;

-- 02. Structural fingerprints for the three domain tables.
WITH target_tables(table_schema, table_name) AS (
  VALUES
    ('public', 'prepaid_rent'),
    ('public', 'deferred_expense'),
    ('public', 'scheduled_journal_posting')
),
relations AS (
  SELECT
    t.table_schema,
    t.table_name,
    c.oid,
    c.relrowsecurity,
    c.relforcerowsecurity
  FROM target_tables t
  JOIN pg_namespace n ON n.nspname = t.table_schema
  JOIN pg_class c ON c.relnamespace = n.oid AND c.relname = t.table_name
)
SELECT
  r.table_schema,
  r.table_name,
  r.relrowsecurity AS rls_enabled,
  r.relforcerowsecurity AS rls_forced,
  (
    SELECT md5(string_agg(
      concat_ws(
        '|',
        a.attnum::text,
        a.attname,
        pg_catalog.format_type(a.atttypid, a.atttypmod),
        a.attnotnull::text,
        coalesce(pg_get_expr(d.adbin, d.adrelid), '∅')
      ),
      E'\n' ORDER BY a.attnum
    ))
    FROM pg_attribute a
    LEFT JOIN pg_attrdef d
      ON d.adrelid = a.attrelid AND d.adnum = a.attnum
    WHERE a.attrelid = r.oid
      AND a.attnum > 0
      AND NOT a.attisdropped
  ) AS columns_hash,
  (
    SELECT md5(coalesce(string_agg(
      concat_ws('|', conname, contype, pg_get_constraintdef(oid, true)),
      E'\n' ORDER BY conname
    ), ''))
    FROM pg_constraint
    WHERE conrelid = r.oid
  ) AS constraints_hash,
  (
    SELECT md5(coalesce(string_agg(indexdef, E'\n' ORDER BY indexname), ''))
    FROM pg_indexes
    WHERE schemaname = r.table_schema AND tablename = r.table_name
  ) AS indexes_hash,
  (
    SELECT md5(coalesce(string_agg(
      concat_ws('|', t.tgname, pg_get_triggerdef(t.oid, true), md5(p.prosrc)),
      E'\n' ORDER BY t.tgname
    ), ''))
    FROM pg_trigger t
    JOIN pg_proc p ON p.oid = t.tgfoid
    WHERE t.tgrelid = r.oid AND NOT t.tgisinternal
  ) AS triggers_hash,
  (
    SELECT md5(coalesce(string_agg(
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
    ), ''))
    FROM pg_policies
    WHERE schemaname = r.table_schema AND tablename = r.table_name
  ) AS policies_hash,
  (
    SELECT md5(coalesce(string_agg(
      concat_ws('|', grantee, privilege_type, is_grantable),
      E'\n' ORDER BY grantee, privilege_type
    ), ''))
    FROM information_schema.role_table_grants
    WHERE table_schema = r.table_schema AND table_name = r.table_name
  ) AS grants_hash
FROM relations r
ORDER BY r.table_schema, r.table_name;

-- 03. Domain row state and stored calculator conformance.
SELECT
  'prepaid'::text AS domain,
  count(*) AS domain_rows,
  count(*) FILTER (WHERE is_active) AS active_rows,
  count(*) FILTER (WHERE NOT is_active) AS inactive_rows,
  count(*) FILTER (WHERE initial_journal_id IS NULL)
    AS missing_initial_journal,
  count(*) FILTER (
    WHERE extract(day FROM start_month) <> 1
       OR extract(day FROM end_month) <> 1
  ) AS non_month_start_rows,
  count(*) FILTER (
    WHERE end_month
      <> (start_month + ((period_months - 1) * interval '1 month'))::date
  ) AS end_month_formula_mismatch,
  count(*) FILTER (
    WHERE monthly_amount <> round(total_amount / period_months, 0)
  ) AS monthly_formula_mismatch,
  count(*) FILTER (
    WHERE last_amount
      <> total_amount - monthly_amount * (period_months - 1)
  ) AS residual_formula_mismatch,
  count(*) FILTER (
    WHERE months_processed < 0 OR months_processed > period_months
  ) AS processed_range_mismatch,
  coalesce(sum(total_amount), 0::numeric) AS total_amount,
  coalesce(sum(monthly_amount), 0::numeric) AS monthly_amount_total,
  coalesce(sum(last_amount), 0::numeric) AS last_amount_total
FROM public.prepaid_rent

UNION ALL

SELECT
  'deferred',
  count(*),
  count(*) FILTER (WHERE is_active),
  count(*) FILTER (WHERE NOT is_active),
  count(*) FILTER (WHERE initial_journal_id IS NULL),
  count(*) FILTER (
    WHERE extract(day FROM start_month) <> 1
       OR extract(day FROM end_month) <> 1
  ),
  count(*) FILTER (
    WHERE end_month
      <> (start_month + ((period_months - 1) * interval '1 month'))::date
  ),
  count(*) FILTER (
    WHERE monthly_amount <> round(total_amount / period_months, 0)
  ),
  count(*) FILTER (
    WHERE last_amount
      <> total_amount - monthly_amount * (period_months - 1)
  ),
  count(*) FILTER (
    WHERE months_processed < 0 OR months_processed > period_months
  ),
  coalesce(sum(total_amount), 0::numeric),
  coalesce(sum(monthly_amount), 0::numeric),
  coalesce(sum(last_amount), 0::numeric)
FROM public.deferred_expense
ORDER BY domain;

-- 04. months_processed projection versus durable schedule rows.
WITH domain_rows AS (
  SELECT
    'prepaid_amortization'::text AS schedule_type,
    prepaid_id AS schedule_id,
    total_amount,
    period_months,
    monthly_amount,
    last_amount,
    months_processed,
    is_active
  FROM public.prepaid_rent

  UNION ALL

  SELECT
    'deferred_expense',
    deferred_id,
    total_amount,
    period_months,
    monthly_amount,
    last_amount,
    months_processed,
    is_active
  FROM public.deferred_expense
),
posted AS (
  SELECT
    schedule_type,
    schedule_id,
    count(*) AS posted_periods,
    coalesce(sum(amount), 0::numeric) AS posted_amount
  FROM public.scheduled_journal_posting
  WHERE schedule_type IN ('prepaid_amortization', 'deferred_expense')
  GROUP BY schedule_type, schedule_id
),
reconciled AS (
  SELECT
    d.*,
    coalesce(p.posted_periods, 0) AS posted_periods,
    coalesce(p.posted_amount, 0::numeric) AS posted_amount,
    CASE
      WHEN d.months_processed <= 0 THEN 0::numeric
      WHEN d.months_processed >= d.period_months THEN d.total_amount
      ELSE d.monthly_amount * d.months_processed
    END AS processed_projection
  FROM domain_rows d
  LEFT JOIN posted p
    ON p.schedule_type = d.schedule_type AND p.schedule_id = d.schedule_id
)
SELECT
  schedule_type,
  count(*) AS domain_rows,
  count(*) FILTER (WHERE months_processed <> posted_periods)
    AS processed_count_mismatch,
  count(*) FILTER (WHERE processed_projection <> posted_amount)
    AS processed_amount_mismatch,
  count(*) FILTER (
    WHERE NOT is_active
      AND months_processed >= period_months
      AND posted_amount <> total_amount
  ) AS inactive_complete_not_schedule_reconciled,
  count(*) FILTER (WHERE posted_amount > total_amount) AS overposted_rows,
  sum(processed_projection) AS processed_projection_total,
  sum(posted_amount) AS scheduled_posted_total,
  sum(processed_projection - posted_amount) AS projection_schedule_delta
FROM reconciled
GROUP BY schedule_type
ORDER BY schedule_type;

-- 05. Schedule occurrence, domain, journal, ownership, and amount integrity.
WITH schedules AS (
  SELECT
    sjp.schedule_type,
    sjp.schedule_id,
    sjp.period_month,
    sjp.journal_id,
    sjp.amount,
    je.journal_id AS target_journal_id,
    je.company_id AS journal_company_id,
    je.store_id AS journal_store_id,
    je.is_deleted AS journal_deleted,
    je.is_draft AS journal_draft,
    je.source_ref_id,
    CASE
      WHEN sjp.schedule_type = 'prepaid_amortization' THEN p.company_id
      WHEN sjp.schedule_type = 'deferred_expense' THEN d.company_id
    END AS domain_company_id,
    CASE
      WHEN sjp.schedule_type = 'prepaid_amortization' THEN p.store_id
      WHEN sjp.schedule_type = 'deferred_expense' THEN d.store_id
    END AS domain_store_id,
    CASE
      WHEN sjp.schedule_type = 'prepaid_amortization' THEN p.prepaid_id
      WHEN sjp.schedule_type = 'deferred_expense' THEN d.deferred_id
    END AS target_domain_id,
    CASE
      WHEN sjp.schedule_type = 'prepaid_amortization'
        THEN CASE WHEN sjp.period_month >= p.end_month
          THEN p.last_amount ELSE p.monthly_amount END
      WHEN sjp.schedule_type = 'deferred_expense'
        THEN CASE WHEN sjp.period_month >= d.end_month
          THEN d.last_amount ELSE d.monthly_amount END
    END AS expected_amount
  FROM public.scheduled_journal_posting sjp
  LEFT JOIN public.prepaid_rent p
    ON sjp.schedule_type = 'prepaid_amortization'
   AND p.prepaid_id = sjp.schedule_id
  LEFT JOIN public.deferred_expense d
    ON sjp.schedule_type = 'deferred_expense'
   AND d.deferred_id = sjp.schedule_id
  LEFT JOIN public.journal_entries je ON je.journal_id = sjp.journal_id
  WHERE sjp.schedule_type IN ('prepaid_amortization', 'deferred_expense')
)
SELECT
  schedule_type,
  count(*) AS schedule_rows,
  count(*) FILTER (WHERE target_domain_id IS NULL) AS missing_domain,
  count(*) FILTER (WHERE target_journal_id IS NULL) AS missing_journal,
  count(*) FILTER (WHERE coalesce(journal_deleted, false))
    AS deleted_journal,
  count(*) FILTER (WHERE coalesce(journal_draft, false)) AS draft_journal,
  count(*) FILTER (
    WHERE domain_company_id IS DISTINCT FROM journal_company_id
  ) AS company_mismatch,
  count(*) FILTER (
    WHERE domain_store_id IS DISTINCT FROM journal_store_id
  ) AS store_mismatch,
  count(*) FILTER (WHERE amount IS DISTINCT FROM expected_amount)
    AS amount_mismatch,
  count(*) FILTER (WHERE source_ref_id IS NULL)
    AS missing_journal_source_ref
FROM schedules
GROUP BY schedule_type
ORDER BY schedule_type;

-- 06. Initial/periodic journal source identity and prepaid line tagging.
WITH journal_links AS (
  SELECT
    'prepaid'::text AS domain,
    'initial'::text AS stage,
    p.prepaid_id AS domain_id,
    p.initial_journal_id AS journal_id
  FROM public.prepaid_rent p

  UNION ALL

  SELECT
    'prepaid',
    'periodic',
    sjp.schedule_id,
    sjp.journal_id
  FROM public.scheduled_journal_posting sjp
  WHERE sjp.schedule_type = 'prepaid_amortization'

  UNION ALL

  SELECT
    'deferred',
    'initial',
    d.deferred_id,
    d.initial_journal_id
  FROM public.deferred_expense d

  UNION ALL

  SELECT
    'deferred',
    'periodic',
    sjp.schedule_id,
    sjp.journal_id
  FROM public.scheduled_journal_posting sjp
  WHERE sjp.schedule_type = 'deferred_expense'
),
summaries AS (
  SELECT
    l.domain,
    l.stage,
    l.domain_id,
    l.journal_id,
    je.source_ref_id,
    je.source_ref_type,
    je.erp_event_kind,
    count(jl.line_id) AS journal_lines,
    count(jl.line_id) FILTER (
      WHERE l.domain = 'prepaid'
        AND jl.prepaid_rent_id = l.domain_id
    ) AS matching_prepaid_lines
  FROM journal_links l
  LEFT JOIN public.journal_entries je ON je.journal_id = l.journal_id
  LEFT JOIN public.journal_lines jl
    ON jl.journal_id = l.journal_id AND NOT jl.is_deleted
  GROUP BY
    l.domain,
    l.stage,
    l.domain_id,
    l.journal_id,
    je.source_ref_id,
    je.source_ref_type,
    je.erp_event_kind
)
SELECT
  domain,
  stage,
  count(*) AS linked_domain_rows,
  count(*) FILTER (WHERE journal_id IS NULL) AS missing_journal_link,
  count(*) FILTER (WHERE source_ref_id IS NULL) AS missing_source_ref_id,
  count(*) FILTER (WHERE source_ref_type IS NULL) AS missing_source_ref_type,
  count(*) FILTER (WHERE erp_event_kind IS NULL) AS missing_erp_event_kind,
  sum(journal_lines) AS journal_lines,
  sum(matching_prepaid_lines) AS matching_prepaid_lines,
  count(*) FILTER (
    WHERE domain = 'prepaid'
      AND journal_lines > 0
      AND matching_prepaid_lines <> journal_lines
  ) AS partially_or_untagged_prepaid_journals
FROM summaries
GROUP BY domain, stage
ORDER BY domain, stage;

-- 07. Account-side signatures for initial and periodic postings.
WITH journal_links AS (
  SELECT
    'prepaid'::text AS domain,
    'initial'::text AS stage,
    initial_journal_id AS journal_id
  FROM public.prepaid_rent

  UNION ALL

  SELECT 'prepaid', 'periodic', journal_id
  FROM public.scheduled_journal_posting
  WHERE schedule_type = 'prepaid_amortization'

  UNION ALL

  SELECT 'deferred', 'initial', initial_journal_id
  FROM public.deferred_expense

  UNION ALL

  SELECT 'deferred', 'periodic', journal_id
  FROM public.scheduled_journal_posting
  WHERE schedule_type = 'deferred_expense'
),
lines AS (
  SELECT
    l.domain,
    l.stage,
    a.account_code,
    CASE
      WHEN jl.debit > 0 THEN 'D'
      WHEN jl.credit > 0 THEN 'C'
      ELSE 'Z'
    END AS side,
    jl.debit,
    jl.credit
  FROM journal_links l
  JOIN public.journal_lines jl
    ON jl.journal_id = l.journal_id AND NOT jl.is_deleted
  JOIN public.accounts a ON a.account_id = jl.account_id
)
SELECT
  domain,
  stage,
  account_code,
  side,
  count(*) AS linked_lines,
  sum(debit) AS debit_total,
  sum(credit) AS credit_total
FROM lines
GROUP BY domain, stage, account_code, side
ORDER BY domain, stage, account_code, side;

-- 08. Opaque domain and schedule fingerprints.
WITH payloads AS (
  SELECT
    'prepaid'::text AS domain,
    concat_ws(
      '|',
      prepaid_id::text,
      company_id::text,
      store_id::text,
      prepaid_account_id::text,
      expense_account_id::text,
      total_amount::text,
      period_months::text,
      start_month::text,
      end_month::text,
      monthly_amount::text,
      last_amount::text,
      months_processed::text,
      coalesce(initial_journal_id::text, '∅'),
      is_active::text
    ) AS payload
  FROM public.prepaid_rent

  UNION ALL

  SELECT
    'deferred',
    concat_ws(
      '|',
      deferred_id::text,
      company_id::text,
      store_id::text,
      prepaid_account_id::text,
      expense_account_id::text,
      total_amount::text,
      period_months::text,
      start_month::text,
      end_month::text,
      monthly_amount::text,
      last_amount::text,
      months_processed::text,
      coalesce(initial_journal_id::text, '∅'),
      coalesce(source_ref_id::text, '∅'),
      is_active::text
    )
  FROM public.deferred_expense

  UNION ALL

  SELECT
    'schedule',
    concat_ws(
      '|',
      schedule_type,
      schedule_id::text,
      period_month::text,
      coalesce(journal_id::text, '∅'),
      coalesce(amount::text, '∅')
    )
  FROM public.scheduled_journal_posting
)
SELECT
  domain,
  count(*) AS payload_rows,
  md5(string_agg(payload, E'\n' ORDER BY payload)) AS fingerprint
FROM payloads
GROUP BY domain
ORDER BY domain;
