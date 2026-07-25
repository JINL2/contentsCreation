/*
  ERP journal debt semantic preflight — READ ONLY

  Every executable statement is SELECT or WITH ... SELECT.
  Run all statements in one REPEATABLE READ, READ ONLY transaction.
  This file does not treat an empty debt_payments table as proof of settlement.
*/

-- 01. Functions that reference debt balance or mutate debt rows.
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
  src LIKE '%remaining_amount%' AS remaining_reference,
  src ~ '\mupdate\s+(public\.)?debts_receivable\M'
    AS updates_debt,
  src ~ '\mremaining_amount\s*=' AS assigns_remaining,
  src ~ '\moriginal_amount\s*=' AS assigns_original,
  src ~ '\mstatus\s*=' AS assigns_status,
  src ~
    '\m(insert\s+into|update|delete\s+from)\s+(public\.)?debt_payments\M'
    AS mutates_debt_payments,
  src LIKE '%insert_journal_with_everything_utc%'
    AS calls_public_writer,
  src LIKE '%insert_journal_system%' AS calls_system_writer,
  src LIKE '%_journal_write_core%' AS calls_core,
  src LIKE '%for update%' AS row_lock_signal,
  src LIKE '%pg_advisory_%' AS advisory_lock_signal,
  src LIKE '%source_ref_id%' OR src LIKE '%client_request%'
    AS idempotency_signal,
  src LIKE '%cancel%' OR src LIKE '%revers%' AS cancellation_signal
FROM functions
WHERE src LIKE '%remaining_amount%'
   OR src ~ '\mupdate\s+(public\.)?debts_receivable\M'
   OR src LIKE '%debt_payments%'
ORDER BY function_schema, function_name, function_arguments;

-- 02. Original and remaining amount relationship.
SELECT
  count(*) AS debt_rows,
  count(*) FILTER (WHERE original_amount IS NULL) AS null_original,
  count(*) FILTER (WHERE remaining_amount IS NULL) AS null_remaining,
  count(*) FILTER (WHERE remaining_amount = original_amount) AS equal_amount,
  count(*) FILTER (WHERE remaining_amount < original_amount) AS lower_remaining,
  count(*) FILTER (WHERE remaining_amount > original_amount) AS higher_remaining,
  count(*) FILTER (WHERE original_amount < 0) AS negative_original,
  count(*) FILTER (WHERE remaining_amount < 0) AS negative_remaining,
  count(*) FILTER (WHERE original_amount = 0) AS zero_original,
  count(*) FILTER (WHERE remaining_amount = 0) AS zero_remaining,
  coalesce(sum(original_amount), 0::numeric) AS original_total,
  coalesce(sum(remaining_amount), 0::numeric) AS remaining_total,
  coalesce(sum(original_amount - remaining_amount), 0::numeric)
    AS original_remaining_delta
FROM public.debts_receivable;

-- 03. Non-identifying debt state distributions.
SELECT 'status'::text AS dimension, coalesce(status, '∅') AS value, count(*) AS rows
FROM public.debts_receivable
GROUP BY status

UNION ALL

SELECT 'direction', coalesce(direction, '∅'), count(*)
FROM public.debts_receivable
GROUP BY direction

UNION ALL

SELECT 'category', coalesce(category, '∅'), count(*)
FROM public.debts_receivable
GROUP BY category
ORDER BY dimension, value;

-- 04. Active-finalized journal-line allocation candidates per debt.
WITH active_lines AS (
  SELECT
    jl.debt_id,
    count(DISTINCT jl.journal_id) AS journal_refs,
    sum(greatest(jl.debit, jl.credit)) AS greatest_sum,
    sum(jl.debit) AS debit_sum,
    sum(jl.credit) AS credit_sum
  FROM public.journal_lines jl
  JOIN public.journal_entries je ON je.journal_id = jl.journal_id
  WHERE jl.debt_id IS NOT NULL
    AND jl.is_deleted = false
    AND je.is_deleted = false
    AND coalesce(je.is_draft, false) = false
  GROUP BY jl.debt_id
),
cohort AS (
  SELECT
    d.debt_id,
    d.original_amount,
    coalesce(a.journal_refs, 0) AS journal_refs,
    coalesce(a.greatest_sum, 0::numeric) AS greatest_sum,
    coalesce(a.debit_sum, 0::numeric) AS debit_sum,
    coalesce(a.credit_sum, 0::numeric) AS credit_sum
  FROM public.debts_receivable d
  LEFT JOIN active_lines a ON a.debt_id = d.debt_id
)
SELECT
  count(*) AS debt_rows,
  count(*) FILTER (WHERE journal_refs = 0) AS zero_journal_refs,
  count(*) FILTER (WHERE journal_refs = 1) AS one_journal_ref,
  count(*) FILTER (WHERE journal_refs > 1) AS multiple_journal_refs,
  count(*) FILTER (
    WHERE journal_refs > 0 AND original_amount = greatest_sum
  ) AS original_matches_greatest_sum,
  count(*) FILTER (
    WHERE journal_refs > 0 AND original_amount = debit_sum
  ) AS original_matches_debit_sum,
  count(*) FILTER (
    WHERE journal_refs > 0 AND original_amount = credit_sum
  ) AS original_matches_credit_sum,
  count(*) FILTER (
    WHERE journal_refs > 0
      AND original_amount = abs(debit_sum - credit_sum)
  ) AS original_matches_net_absolute,
  sum(greatest_sum) AS greatest_total,
  sum(debit_sum) AS debit_total,
  sum(credit_sum) AS credit_total,
  sum(abs(debit_sum - credit_sum)) AS net_absolute_total
FROM cohort;

-- 05. Linked-company, related-journal, deletion, and cancellation cohorts.
SELECT
  count(*) AS debt_rows,
  count(*) FILTER (WHERE d.linked_company_id IS NOT NULL)
    AS linked_company_rows,
  count(*) FILTER (WHERE d.linked_company_id IS NULL)
    AS unlinked_company_rows,
  count(*) FILTER (WHERE d.linked_company_store_id IS NOT NULL)
    AS linked_company_store_rows,
  count(*) FILTER (WHERE d.related_journal_id IS NOT NULL)
    AS related_journal_rows,
  count(*) FILTER (
    WHERE d.related_journal_id IS NOT NULL AND je.journal_id IS NULL
  ) AS dangling_related_journal,
  count(*) FILTER (WHERE d.is_active) AS active_debts,
  count(*) FILTER (WHERE NOT d.is_active) AS inactive_debts,
  count(*) FILTER (WHERE coalesce(je.is_deleted, false))
    AS deleted_related_journal,
  count(*) FILTER (WHERE coalesce(je.is_draft, false))
    AS draft_related_journal,
  count(*) FILTER (
    WHERE je.cancellation_journal_id IS NOT NULL
       OR je.cancels_journal_id IS NOT NULL
  ) AS cancellation_linked_related_journal,
  count(*) FILTER (
    WHERE d.linked_company_id IS NOT NULL
      AND coalesce(je.is_deleted, false)
  ) AS linked_company_deleted_journal,
  count(*) FILTER (
    WHERE d.linked_company_id IS NULL
      AND coalesce(je.is_deleted, false)
  ) AS unlinked_company_deleted_journal
FROM public.debts_receivable d
LEFT JOIN public.journal_entries je ON je.journal_id = d.related_journal_id;

-- 06. Multi-journal debt overlap with cancellation and linked-company cohorts.
WITH refs AS (
  SELECT debt_id, count(DISTINCT journal_id) AS journal_refs
  FROM public.journal_lines jl
  JOIN public.journal_entries je USING (journal_id)
  WHERE jl.debt_id IS NOT NULL
    AND jl.is_deleted = false
    AND je.is_deleted = false
    AND coalesce(je.is_draft, false) = false
  GROUP BY debt_id
),
cohort AS (
  SELECT
    d.debt_id,
    r.journal_refs,
    d.linked_company_id IS NOT NULL AS linked_company,
    je.cancellation_journal_id IS NOT NULL
      OR je.cancels_journal_id IS NOT NULL AS cancellation_linked
  FROM public.debts_receivable d
  JOIN refs r ON r.debt_id = d.debt_id
  LEFT JOIN public.journal_entries je ON je.journal_id = d.related_journal_id
  WHERE r.journal_refs > 1
)
SELECT
  count(*) AS multi_journal_debts,
  count(*) FILTER (WHERE linked_company) AS linked_company_multi,
  count(*) FILTER (WHERE cancellation_linked) AS cancellation_linked_multi,
  count(*) FILTER (WHERE linked_company AND cancellation_linked)
    AS linked_and_cancellation_multi
FROM cohort;

-- 07. Raw payment coverage. No accepted-payment semantics are assumed.
WITH payment_totals AS (
  SELECT debt_id, count(*) AS payment_rows, sum(amount) AS payment_total
  FROM public.debt_payments
  GROUP BY debt_id
),
accepted_columns AS (
  SELECT count(*) AS column_count
  FROM information_schema.columns
  WHERE table_schema = 'public'
    AND table_name = 'debt_payments'
    AND column_name IN (
      'status',
      'payment_status',
      'accepted',
      'is_accepted',
      'approved',
      'is_approved'
    )
)
SELECT
  (SELECT count(*) FROM public.debt_payments) AS payment_rows,
  (SELECT coalesce(sum(amount), 0::numeric) FROM public.debt_payments)
    AS payment_total,
  count(*) FILTER (WHERE p.debt_id IS NOT NULL) AS debts_with_payments,
  count(*) FILTER (WHERE p.debt_id IS NULL) AS debts_without_payments,
  count(*) FILTER (
    WHERE d.original_amount - coalesce(p.payment_total, 0::numeric)
      = d.remaining_amount
  ) AS raw_formula_matches,
  (SELECT column_count FROM accepted_columns) AS accepted_state_columns
FROM public.debts_receivable d
LEFT JOIN payment_totals p ON p.debt_id = d.debt_id;

-- 08. Opaque debt semantic fingerprint.
WITH payloads AS (
  SELECT concat_ws(
    '|',
    debt_id::text,
    company_id::text,
    coalesce(store_id::text, '∅'),
    direction,
    category,
    account_id::text,
    original_amount::text,
    remaining_amount::text,
    coalesce(status, '∅'),
    is_active::text,
    coalesce(related_journal_id::text, '∅'),
    coalesce(linked_company_id::text, '∅'),
    coalesce(linked_company_store_id::text, '∅')
  ) AS payload
  FROM public.debts_receivable
)
SELECT
  count(*) AS debt_rows,
  md5(string_agg(payload, E'\n' ORDER BY payload)) AS fingerprint
FROM payloads;

