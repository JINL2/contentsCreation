/*
  ERP journal period correction preflight — READ ONLY

  Project snapshot date: 2026-07-23

  Safety contract:
    - every executable statement in this file is SELECT or WITH ... SELECT;
    - no DDL, DML, RPC invocation, lock, transaction setting, or privilege change;
    - save every result with the deployment/change ticket;
    - rerun immediately before candidate preparation and before each batch;
    - this diagnostic uses UTC calendar date only:
        (entry_date_utc AT TIME ZONE 'UTC')::date
      Do not use it for a production correction until the accounting-date policy is
      explicitly approved.
*/

-- 01. Relevant function definitions and immutable hashes.
SELECT
  n.nspname AS schema_name,
  p.proname AS function_name,
  pg_get_function_identity_arguments(p.oid) AS identity_arguments,
  p.prosecdef AS security_definer,
  md5(pg_get_functiondef(p.oid)) AS definition_md5,
  pg_get_functiondef(p.oid) AS definition
FROM pg_proc p
JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE n.nspname IN ('public', 'private')
  AND p.prokind = 'f'
  AND (
    p.proname IN (
      '_journal_write_core',
      'insert_journal_with_everything_utc',
      'insert_journal_system',
      'cancel_journal_with_everything_utc',
      'create_mirror_journal_for_counterparty',
      'create_fiscal_year_for_new_company',
      'create_fiscal_periods_for_year',
      'check_cross_company_references',
      'get_deletion_guide'
    )
    OR pg_get_functiondef(p.oid) ILIKE '%fiscal_periods%'
    OR pg_get_functiondef(p.oid) ILIKE '%period_id%'
  )
ORDER BY n.nspname, p.proname, identity_arguments;

-- 02. Views/materialized views that mention period_id or fiscal periods.
SELECT
  n.nspname AS schema_name,
  c.relname AS object_name,
  c.relkind,
  md5(pg_get_viewdef(c.oid, true)) AS definition_md5,
  pg_get_viewdef(c.oid, true) AS definition
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE c.relkind IN ('v', 'm')
  AND n.nspname NOT IN ('pg_catalog', 'information_schema')
  AND (
    pg_get_viewdef(c.oid, true) ILIKE '%period_id%'
    OR pg_get_viewdef(c.oid, true) ILIKE '%fiscal_period%'
  )
ORDER BY n.nspname, c.relname;

-- 03. All journal_entries triggers and trigger-function hashes.
SELECT
  t.tgname AS trigger_name,
  pg_get_triggerdef(t.oid, true) AS trigger_definition,
  pn.nspname AS function_schema,
  p.proname AS function_name,
  md5(pg_get_functiondef(p.oid)) AS function_definition_md5,
  pg_get_functiondef(p.oid) AS function_definition
FROM pg_trigger t
JOIN pg_class c ON c.oid = t.tgrelid
JOIN pg_namespace n ON n.oid = c.relnamespace
JOIN pg_proc p ON p.oid = t.tgfoid
JOIN pg_namespace pn ON pn.oid = p.pronamespace
WHERE NOT t.tgisinternal
  AND n.nspname = 'public'
  AND c.relname = 'journal_entries'
ORDER BY t.tgname;

-- 04. Relevant constraints and indexes.
SELECT
  'constraint' AS object_type,
  con.conname AS object_name,
  pg_get_constraintdef(con.oid, true) AS definition
FROM pg_constraint con
WHERE con.conrelid = 'public.journal_entries'::regclass
  AND (
    pg_get_constraintdef(con.oid, true) ILIKE '%period%'
    OR pg_get_constraintdef(con.oid, true) ILIKE '%cancel%'
  )
UNION ALL
SELECT
  'index' AS object_type,
  indexname AS object_name,
  indexdef AS definition
FROM pg_indexes
WHERE schemaname = 'public'
  AND tablename = 'journal_entries'
  AND (
    indexdef ILIKE '%period%'
    OR indexdef ILIKE '%cancel%'
  )
ORDER BY object_type, object_name;

-- 05. Cron commands with direct textual dependencies.
SELECT
  jobid,
  jobname,
  schedule,
  active,
  command
FROM cron.job
WHERE command ILIKE ANY (
  ARRAY[
    '%journal_entries%',
    '%period_id%',
    '%fiscal_period%',
    '%_journal_write_core%',
    '%insert_journal_with_everything_utc%',
    '%cancel_journal_with_everything_utc%',
    '%mirror_journal%'
  ]
)
ORDER BY jobid;

-- 06. Current candidate population by cohort.
WITH entry_base AS (
  SELECT
    je.journal_id,
    je.company_id,
    (je.entry_date_utc AT TIME ZONE 'UTC')::date AS accounting_date,
    je.entry_date_utc,
    je.created_at_utc,
    je.store_id,
    je.journal_type,
    je.period_id AS old_period_id,
    je.is_deleted,
    COALESCE(je.is_draft, false) AS is_draft,
    COALESCE(je.is_auto_created, false) AS is_auto_created,
    c.is_test
  FROM public.journal_entries je
  LEFT JOIN public.companies c ON c.company_id = je.company_id
),
candidate AS (
  SELECT
    eb.journal_id,
    count(DISTINCT fp.period_id) AS candidate_count,
    (
      array_agg(fp.period_id ORDER BY fp.period_id)
      FILTER (WHERE fp.period_id IS NOT NULL)
    )[1] AS target_period_id
  FROM entry_base eb
  LEFT JOIN public.fiscal_years fy
    ON fy.company_id = eb.company_id
  LEFT JOIN public.fiscal_periods fp
    ON fp.fiscal_year_id = fy.fiscal_year_id
   AND eb.accounting_date BETWEEN fp.start_date AND fp.end_date
  GROUP BY eb.journal_id
),
classified AS (
  SELECT
    eb.*,
    cnd.candidate_count,
    cnd.target_period_id,
    eb.old_period_id IS NOT DISTINCT FROM cnd.target_period_id AS already_correct,
    cnd.candidate_count = 1
      AND eb.old_period_id IS DISTINCT FROM cnd.target_period_id AS would_change
  FROM entry_base eb
  JOIN candidate cnd USING (journal_id)
)
SELECT
  extract(year FROM accounting_date)::int AS accounting_year,
  is_test,
  is_deleted,
  is_draft,
  is_auto_created,
  count(*) AS journal_count,
  count(*) FILTER (WHERE candidate_count = 0) AS no_candidate,
  count(*) FILTER (WHERE candidate_count = 1) AS one_candidate,
  count(*) FILTER (WHERE candidate_count > 1) AS ambiguous,
  count(*) FILTER (
    WHERE candidate_count = 1 AND already_correct
  ) AS already_correct,
  count(*) FILTER (WHERE would_change) AS would_change
FROM classified
GROUP BY GROUPING SETS (
  (
    extract(year FROM accounting_date)::int,
    is_test,
    is_deleted,
    is_draft,
    is_auto_created
  ),
  ()
)
ORDER BY
  accounting_year NULLS LAST,
  is_test NULLS LAST,
  is_deleted NULLS LAST,
  is_draft NULLS LAST,
  is_auto_created NULLS LAST;

-- 07. Trigger-side-effect preflight for rows that would change.
WITH entry_base AS (
  SELECT
    je.*,
    (je.entry_date_utc AT TIME ZONE 'UTC')::date AS accounting_date
  FROM public.journal_entries je
),
candidate AS (
  SELECT
    eb.journal_id,
    count(DISTINCT fp.period_id) AS candidate_count,
    (
      array_agg(fp.period_id ORDER BY fp.period_id)
      FILTER (WHERE fp.period_id IS NOT NULL)
    )[1] AS target_period_id
  FROM entry_base eb
  LEFT JOIN public.fiscal_years fy
    ON fy.company_id = eb.company_id
  LEFT JOIN public.fiscal_periods fp
    ON fp.fiscal_year_id = fy.fiscal_year_id
   AND eb.accounting_date BETWEEN fp.start_date AND fp.end_date
  GROUP BY eb.journal_id
),
impact AS (
  SELECT eb.*, cnd.target_period_id
  FROM entry_base eb
  JOIN candidate cnd USING (journal_id)
  WHERE cnd.candidate_count = 1
    AND eb.period_id IS DISTINCT FROM cnd.target_period_id
)
SELECT
  count(*) AS would_change,
  count(*) FILTER (
    WHERE is_deleted IS NOT TRUE
      AND store_id IS NULL
      AND (
        journal_type IS NULL
        OR journal_type NOT IN ('closing', 'adjustment')
      )
  ) AS predicted_store_trigger_blockers,
  count(*) FILTER (WHERE created_at_utc IS NULL) AS created_at_utc_null,
  count(*) FILTER (WHERE entry_date_utc IS NULL) AS entry_date_utc_null,
  count(*) FILTER (WHERE period_id IS NULL) AS old_period_null,
  pg_size_pretty(pg_total_relation_size('public.journal_change_log')) AS audit_table_size,
  (SELECT count(*) FROM public.journal_change_log) AS current_audit_row_count
FROM impact;

-- 08. Existing period ownership/date violations, independently of candidate coverage.
SELECT
  count(*) AS journal_count,
  count(*) FILTER (WHERE je.period_id IS NULL) AS period_null,
  count(*) FILTER (
    WHERE je.period_id IS NOT NULL
      AND fy.company_id IS DISTINCT FROM je.company_id
  ) AS period_owned_by_other_company,
  count(*) FILTER (
    WHERE je.period_id IS NOT NULL
      AND (
        (je.entry_date_utc AT TIME ZONE 'UTC')::date < fp.start_date
        OR (je.entry_date_utc AT TIME ZONE 'UTC')::date > fp.end_date
      )
  ) AS accounting_date_outside_stored_period
FROM public.journal_entries je
LEFT JOIN public.fiscal_periods fp ON fp.period_id = je.period_id
LEFT JOIN public.fiscal_years fy ON fy.fiscal_year_id = fp.fiscal_year_id;

-- 09. Cancellation-pair relationship and candidate coverage.
WITH pairs AS (
  SELECT
    a.journal_id AS original_id,
    b.journal_id AS cancellation_id,
    a.company_id AS original_company_id,
    b.company_id AS cancellation_company_id,
    (a.entry_date_utc AT TIME ZONE 'UTC')::date AS original_date,
    (b.entry_date_utc AT TIME ZONE 'UTC')::date AS cancellation_date,
    a.period_id AS original_period_id,
    b.period_id AS cancellation_period_id,
    a.is_deleted AS original_deleted,
    b.is_deleted AS cancellation_deleted,
    COALESCE(a.is_auto_created, false) AS original_auto,
    COALESCE(b.is_auto_created, false) AS cancellation_auto,
    b.cancels_journal_id = a.journal_id AS reciprocal
  FROM public.journal_entries a
  JOIN public.journal_entries b
    ON b.journal_id = a.cancellation_journal_id
),
candidates AS (
  SELECT
    p.*,
    oc.candidate_count AS original_candidate_count,
    oc.period_id AS original_candidate_period_id,
    cc.candidate_count AS cancellation_candidate_count,
    cc.period_id AS cancellation_candidate_period_id
  FROM pairs p
  LEFT JOIN LATERAL (
    SELECT
      count(*)::int AS candidate_count,
      (array_agg(fp.period_id ORDER BY fp.period_id))[1] AS period_id
    FROM public.fiscal_years fy
    JOIN public.fiscal_periods fp
      ON fp.fiscal_year_id = fy.fiscal_year_id
    WHERE fy.company_id = p.original_company_id
      AND p.original_date BETWEEN fp.start_date AND fp.end_date
  ) oc ON true
  LEFT JOIN LATERAL (
    SELECT
      count(*)::int AS candidate_count,
      (array_agg(fp.period_id ORDER BY fp.period_id))[1] AS period_id
    FROM public.fiscal_years fy
    JOIN public.fiscal_periods fp
      ON fp.fiscal_year_id = fy.fiscal_year_id
    WHERE fy.company_id = p.cancellation_company_id
      AND p.cancellation_date BETWEEN fp.start_date AND fp.end_date
  ) cc ON true
)
SELECT
  count(*) AS canonical_pairs,
  count(*) FILTER (WHERE reciprocal) AS reciprocal_pairs,
  count(*) FILTER (WHERE NOT reciprocal) AS nonreciprocal_pairs,
  count(*) FILTER (
    WHERE original_company_id <> cancellation_company_id
  ) AS cross_company_pairs,
  count(*) FILTER (WHERE original_date = cancellation_date) AS same_date_pairs,
  count(*) FILTER (WHERE original_date <> cancellation_date) AS different_date_pairs,
  count(*) FILTER (
    WHERE original_period_id IS DISTINCT FROM cancellation_period_id
  ) AS different_current_period_pairs,
  count(*) FILTER (
    WHERE original_candidate_count = 0
      AND cancellation_candidate_count = 0
  ) AS neither_has_candidate,
  count(*) FILTER (
    WHERE (original_candidate_count = 1)
       <> (cancellation_candidate_count = 1)
  ) AS exactly_one_has_candidate,
  count(*) FILTER (
    WHERE original_candidate_count = 1
      AND cancellation_candidate_count = 1
  ) AS both_have_one_candidate,
  count(*) FILTER (
    WHERE original_candidate_count > 1
       OR cancellation_candidate_count > 1
  ) AS any_ambiguous,
  count(*) FILTER (
    WHERE original_deleted = false
      AND cancellation_deleted = false
  ) AS both_active,
  count(*) FILTER (
    WHERE original_deleted <> cancellation_deleted
  ) AS mixed_deleted,
  count(*) FILTER (
    WHERE original_deleted = true
      AND cancellation_deleted = true
  ) AS both_deleted,
  count(*) FILTER (
    WHERE original_auto <> cancellation_auto
  ) AS mixed_auto
FROM candidates;

-- 10. Cancellation line antisymmetry summary.
-- A non-zero result is a hold condition. This compares account/store and amounts;
-- extend the dimension key when the approved posting contract adds dimensions.
WITH original_lines AS (
  SELECT
    je.journal_id,
    je.cancellation_journal_id,
    jl.account_id,
    je.store_id,
    sum(jl.debit) AS debit,
    sum(jl.credit) AS credit
  FROM public.journal_entries je
  JOIN public.journal_lines jl ON jl.journal_id = je.journal_id
  WHERE je.cancellation_journal_id IS NOT NULL
    AND jl.is_deleted = false
  GROUP BY
    je.journal_id,
    je.cancellation_journal_id,
    jl.account_id,
    je.store_id
),
cancellation_lines AS (
  SELECT
    je.journal_id,
    je.cancels_journal_id,
    jl.account_id,
    je.store_id,
    sum(jl.debit) AS debit,
    sum(jl.credit) AS credit
  FROM public.journal_entries je
  JOIN public.journal_lines jl ON jl.journal_id = je.journal_id
  WHERE je.cancels_journal_id IS NOT NULL
    AND jl.is_deleted = false
  GROUP BY
    je.journal_id,
    je.cancels_journal_id,
    jl.account_id,
    je.store_id
),
comparison AS (
  SELECT
    coalesce(o.journal_id, c.cancels_journal_id) AS original_id,
    coalesce(o.cancellation_journal_id, c.journal_id) AS cancellation_id,
    coalesce(o.account_id, c.account_id) AS account_id,
    coalesce(o.store_id, c.store_id) AS store_id,
    o.debit AS original_debit,
    o.credit AS original_credit,
    c.debit AS cancellation_debit,
    c.credit AS cancellation_credit
  FROM original_lines o
  FULL JOIN cancellation_lines c
    ON c.cancels_journal_id = o.journal_id
   AND c.journal_id = o.cancellation_journal_id
   AND c.account_id = o.account_id
   AND c.store_id IS NOT DISTINCT FROM o.store_id
)
SELECT
  count(*) AS compared_dimension_rows,
  count(*) FILTER (
    WHERE original_debit IS NULL OR cancellation_credit IS NULL
  ) AS missing_original_or_reversal_dimension,
  count(*) FILTER (
    WHERE original_debit IS DISTINCT FROM cancellation_credit
       OR original_credit IS DISTINCT FROM cancellation_debit
  ) AS amount_antisymmetry_mismatch,
  (
    SELECT count(*)
    FROM public.journal_entries original
    JOIN public.journal_entries cancellation
      ON cancellation.journal_id = original.cancellation_journal_id
     AND cancellation.cancels_journal_id = original.journal_id
    WHERE original.currency_id IS DISTINCT FROM cancellation.currency_id
  ) AS pair_currency_mismatch
FROM comparison;

-- 11. Stable accounting fingerprint that must not change after a period-only update.
-- Store this result before and after every cohort.
SELECT
  je.company_id,
  jl.account_id,
  je.store_id,
  je.currency_id,
  count(DISTINCT je.journal_id) AS journal_count,
  count(jl.line_id) AS line_count,
  sum(jl.debit) AS debit_total,
  sum(jl.credit) AS credit_total,
  sum(jl.debit - jl.credit) AS net_total
FROM public.journal_entries je
JOIN public.journal_lines jl ON jl.journal_id = je.journal_id
WHERE je.is_deleted = false
  AND COALESCE(je.is_draft, false) = false
  AND jl.is_deleted = false
GROUP BY
  je.company_id,
  jl.account_id,
  je.store_id,
  je.currency_id
ORDER BY
  je.company_id,
  jl.account_id,
  je.store_id NULLS FIRST,
  je.currency_id;

-- 12. Current vs simulated proposed period fingerprint.
-- This does not update data. Export both scopes and have accounting approve the
-- period redistribution before any correction.
WITH entry_base AS (
  SELECT
    je.*,
    (je.entry_date_utc AT TIME ZONE 'UTC')::date AS accounting_date
  FROM public.journal_entries je
),
candidate AS (
  SELECT
    eb.journal_id,
    count(DISTINCT fp.period_id) AS candidate_count,
    (
      array_agg(fp.period_id ORDER BY fp.period_id)
      FILTER (WHERE fp.period_id IS NOT NULL)
    )[1] AS target_period_id
  FROM entry_base eb
  LEFT JOIN public.fiscal_years fy
    ON fy.company_id = eb.company_id
  LEFT JOIN public.fiscal_periods fp
    ON fp.fiscal_year_id = fy.fiscal_year_id
   AND eb.accounting_date BETWEEN fp.start_date AND fp.end_date
  GROUP BY eb.journal_id
),
resolved AS (
  SELECT
    eb.*,
    cnd.candidate_count,
    CASE
      WHEN cnd.candidate_count = 1 THEN cnd.target_period_id
      ELSE eb.period_id
    END AS proposed_period_id
  FROM entry_base eb
  JOIN candidate cnd USING (journal_id)
),
scopes AS (
  SELECT 'CURRENT'::text AS scope, r.*, r.period_id AS scoped_period_id
  FROM resolved r
  UNION ALL
  SELECT 'PROPOSED'::text AS scope, r.*, r.proposed_period_id AS scoped_period_id
  FROM resolved r
)
SELECT
  s.scope,
  s.company_id,
  s.scoped_period_id AS period_id,
  jl.account_id,
  s.store_id,
  s.currency_id,
  count(DISTINCT s.journal_id) AS journal_count,
  count(jl.line_id) AS line_count,
  sum(jl.debit) AS debit_total,
  sum(jl.credit) AS credit_total,
  sum(jl.debit - jl.credit) AS net_total
FROM scopes s
JOIN public.journal_lines jl ON jl.journal_id = s.journal_id
WHERE s.is_deleted = false
  AND COALESCE(s.is_draft, false) = false
  AND jl.is_deleted = false
GROUP BY
  s.scope,
  s.company_id,
  s.scoped_period_id,
  jl.account_id,
  s.store_id,
  s.currency_id
ORDER BY
  s.scope,
  s.company_id,
  s.scoped_period_id NULLS FIRST,
  jl.account_id,
  s.store_id NULLS FIRST,
  s.currency_id;

-- 13. Immutable candidate-mapping export.
-- This is diagnostic output only. It intentionally emits IDs so an approved
-- deployment artifact can be built. Never turn this SELECT into an ad-hoc UPDATE.
WITH entry_base AS (
  SELECT
    je.journal_id,
    je.company_id,
    (je.entry_date_utc AT TIME ZONE 'UTC')::date AS accounting_date,
    je.entry_date_utc,
    je.created_at_utc,
    je.period_id AS old_period_id,
    je.is_deleted,
    COALESCE(je.is_draft, false) AS is_draft,
    COALESCE(je.is_auto_created, false) AS is_auto_created,
    je.cancellation_journal_id,
    je.cancels_journal_id,
    md5(
      concat_ws(
        '|',
        je.journal_id::text,
        je.company_id::text,
        coalesce(je.period_id::text, '<NULL>'),
        coalesce(je.entry_date_utc::text, '<NULL>'),
        coalesce(je.created_at_utc::text, '<NULL>'),
        je.is_deleted::text,
        coalesce(je.is_draft, false)::text
      )
    ) AS source_row_md5
  FROM public.journal_entries je
),
candidate AS (
  SELECT
    eb.journal_id,
    count(DISTINCT fp.period_id) AS candidate_count,
    (
      array_agg(fp.period_id ORDER BY fp.period_id)
      FILTER (WHERE fp.period_id IS NOT NULL)
    )[1] AS target_period_id
  FROM entry_base eb
  LEFT JOIN public.fiscal_years fy
    ON fy.company_id = eb.company_id
  LEFT JOIN public.fiscal_periods fp
    ON fp.fiscal_year_id = fy.fiscal_year_id
   AND eb.accounting_date BETWEEN fp.start_date AND fp.end_date
  GROUP BY eb.journal_id
)
SELECT
  eb.journal_id,
  eb.company_id,
  eb.accounting_date,
  eb.old_period_id,
  cnd.target_period_id,
  cnd.candidate_count,
  eb.is_deleted,
  eb.is_draft,
  eb.is_auto_created,
  eb.cancellation_journal_id,
  eb.cancels_journal_id,
  eb.source_row_md5,
  CASE
    WHEN eb.cancellation_journal_id IS NOT NULL
      OR eb.cancels_journal_id IS NOT NULL THEN 'CANCELLATION_PAIR'
    WHEN eb.is_deleted THEN 'DELETED'
    WHEN eb.is_draft THEN 'DRAFT'
    WHEN eb.is_auto_created THEN 'AUTO_CREATED'
    ELSE 'ACTIVE_FINAL'
  END AS cohort
FROM entry_base eb
JOIN candidate cnd USING (journal_id)
WHERE cnd.candidate_count = 1
  AND eb.old_period_id IS DISTINCT FROM cnd.target_period_id
ORDER BY cohort, eb.company_id, eb.accounting_date, eb.journal_id;

-- 14. Database-side caller telemetry, when pg_stat_statements retains it.
-- Absence here does not prove absence of REST/API/Edge/BI consumers.
SELECT
  calls,
  rows,
  total_exec_time,
  left(query, 1000) AS query_sample
FROM extensions.pg_stat_statements
WHERE query ILIKE ANY (
  ARRAY[
    '%period_id%',
    '%fiscal_period%',
    '%v_journal_entries_with_attachments%',
    '%insert_journal_with_everything_utc%',
    '%cancel_journal_with_everything_utc%'
  ]
)
ORDER BY total_exec_time DESC
LIMIT 200;
