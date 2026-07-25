/*
  ERP journal fixed-asset/depreciation semantic preflight — READ ONLY

  Every executable statement is SELECT or WITH ... SELECT.
  Run all statements in one REPEATABLE READ, READ ONLY transaction.
  The engine shadow mirrors current behavior; it does not approve the current
  acquisition-month, rounding, impairment, or accumulated-balance policy.
*/

-- 01. Direct fixed-asset/depreciation functions and behavioral signals.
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
  src ~ '\minsert\s+into\s+(public\.)?fixed_assets\M'
    AS inserts_fixed_asset,
  src ~ '\mupdate\s+(public\.)?fixed_assets\M'
    AS updates_fixed_asset,
  src ~ '\minsert\s+into\s+(public\.)?asset_impairments\M'
    AS inserts_impairment,
  src ~ '\minsert\s+into\s+(public\.)?scheduled_journal_posting\M'
    AS claims_schedule,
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
  src LIKE '%unique_violation%' AS unique_claim_signal,
  src ~ '\mje\.entry_date\M' AS references_legacy_entry_date,
  src LIKE '%is_active%'
    OR src LIKE '%impaired_at%'
    OR src LIKE '%disposed_at%'
    OR src LIKE '%cancel%'
    OR src LIKE '%recover%' AS lifecycle_signal
FROM functions
WHERE src ~
  '(fixed_assets|fixed_asset_id|asset_impairments|depreciation|disposal_journal_id)'
   OR function_name IN ('post_due_depreciation', 'process_all_depreciation')
ORDER BY function_schema, function_name, function_arguments;

-- 02. Structural fingerprints for the fixed-asset persistence surface.
WITH target_tables(table_schema, table_name) AS (
  VALUES
    ('public', 'fixed_assets'),
    ('public', 'asset_impairments'),
    ('public', 'depreciation_methods'),
    ('public', 'recurring_journals'),
    ('public', 'recurring_journal_lines'),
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
  JOIN pg_class c
    ON c.relnamespace = n.oid
   AND c.relname = t.table_name
   AND c.relkind IN ('r', 'p')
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
  ) AS policies_hash
FROM relations r
ORDER BY r.table_schema, r.table_name;

-- 03. Asset state, calculator inputs, and the two accumulated-value readings.
WITH expense_accumulated AS (
  SELECT
    jl.fixed_asset_id AS asset_id,
    sum(jl.debit) AS amount
  FROM public.journal_lines jl
  JOIN public.journal_entries je ON je.journal_id = jl.journal_id
  JOIN public.accounts a ON a.account_id = jl.account_id
  WHERE jl.fixed_asset_id IS NOT NULL
    AND a.account_code = '7100'
    AND NOT jl.is_deleted
    AND NOT je.is_deleted
  GROUP BY jl.fixed_asset_id
),
contra_accumulated AS (
  SELECT
    jl.fixed_asset_id AS asset_id,
    sum(jl.credit) AS amount
  FROM public.journal_lines jl
  JOIN public.journal_entries je ON je.journal_id = jl.journal_id
  JOIN public.accounts a ON a.account_id = jl.account_id
  WHERE jl.fixed_asset_id IS NOT NULL
    AND a.account_code = '1600'
    AND NOT jl.is_deleted
    AND NOT je.is_deleted
  GROUP BY jl.fixed_asset_id
),
assets AS (
  SELECT
    f.*,
    f.acquisition_cost - coalesce(f.salvage_value, 0) AS depreciable_base,
    CASE
      WHEN f.useful_life_years > 0
        THEN round(
          (f.acquisition_cost - coalesce(f.salvage_value, 0))
            / (f.useful_life_years * 12),
          0
        )
    END AS straight_line_monthly,
    coalesce(e.amount, 0::numeric) AS expense_accumulated,
    coalesce(c.amount, 0::numeric) AS contra_accumulated
  FROM public.fixed_assets f
  LEFT JOIN expense_accumulated e ON e.asset_id = f.asset_id
  LEFT JOIN contra_accumulated c ON c.asset_id = f.asset_id
)
SELECT
  count(*) AS asset_rows,
  count(*) FILTER (WHERE is_active IS TRUE) AS active_rows,
  count(*) FILTER (WHERE is_active IS FALSE) AS inactive_rows,
  count(*) FILTER (WHERE is_active IS NULL) AS null_active_state,
  count(*) FILTER (WHERE is_active IS TRUE AND store_id IS NULL)
    AS active_without_store,
  count(*) FILTER (WHERE acquisition_cost <= 0) AS nonpositive_cost,
  count(*) FILTER (WHERE useful_life_years <= 0)
    AS nonpositive_useful_life,
  count(*) FILTER (
    WHERE coalesce(salvage_value, 0) < 0
       OR coalesce(salvage_value, 0) > acquisition_cost
  ) AS invalid_salvage_value,
  count(*) FILTER (WHERE depreciable_base < 0)
    AS negative_depreciable_base,
  count(*) FILTER (
    WHERE depreciable_base > 0 AND straight_line_monthly <= 0
  ) AS positive_base_rounded_to_zero,
  count(*) FILTER (
    WHERE impaired_at IS NULL AND impaired_value IS NOT NULL
       OR impaired_at IS NOT NULL AND impaired_value IS NULL
  ) AS impairment_state_mismatch,
  count(*) FILTER (
    WHERE disposed_at IS NULL AND disposal_journal_id IS NOT NULL
       OR disposed_at IS NOT NULL AND disposal_journal_id IS NULL
  ) AS disposal_state_link_mismatch,
  count(*) FILTER (
    WHERE expense_accumulated <> contra_accumulated
  ) AS accumulated_reading_mismatch_assets,
  sum(expense_accumulated) AS expense_debit_accumulated_total,
  sum(contra_accumulated) AS contra_credit_accumulated_total,
  count(*) FILTER (
    WHERE expense_accumulated > greatest(depreciable_base, 0)
       OR contra_accumulated > greatest(depreciable_base, 0)
  ) AS over_depreciated_assets
FROM assets;

-- 04. Depreciation occurrence, journal, ownership, source, and amount integrity.
WITH schedule_lines AS (
  SELECT
    sjp.schedule_id AS asset_id,
    sjp.period_month,
    sjp.journal_id,
    sjp.amount,
    f.company_id AS asset_company_id,
    f.store_id AS asset_store_id,
    je.journal_id AS target_journal_id,
    je.company_id AS journal_company_id,
    je.store_id AS journal_store_id,
    je.is_deleted AS journal_deleted,
    je.is_draft AS journal_draft,
    je.source_ref_id,
    je.source_ref_type,
    je.erp_event_kind,
    coalesce(sum(jl.debit) FILTER (
      WHERE jl.fixed_asset_id = f.asset_id
    ), 0::numeric) AS asset_debit,
    coalesce(sum(jl.credit) FILTER (
      WHERE jl.fixed_asset_id = f.asset_id
    ), 0::numeric) AS asset_credit
  FROM public.scheduled_journal_posting sjp
  LEFT JOIN public.fixed_assets f ON f.asset_id = sjp.schedule_id
  LEFT JOIN public.journal_entries je ON je.journal_id = sjp.journal_id
  LEFT JOIN public.journal_lines jl
    ON jl.journal_id = sjp.journal_id AND NOT jl.is_deleted
  WHERE sjp.schedule_type = 'depreciation'
  GROUP BY
    sjp.schedule_id,
    sjp.period_month,
    sjp.journal_id,
    sjp.amount,
    f.company_id,
    f.store_id,
    je.journal_id,
    je.company_id,
    je.store_id,
    je.is_deleted,
    je.is_draft,
    je.source_ref_id,
    je.source_ref_type,
    je.erp_event_kind
),
duplicate_keys AS (
  SELECT schedule_id, period_month, count(*) AS row_count
  FROM public.scheduled_journal_posting
  WHERE schedule_type = 'depreciation'
  GROUP BY schedule_id, period_month
  HAVING count(*) > 1
)
SELECT
  count(*) AS schedule_rows,
  count(DISTINCT asset_id) AS scheduled_assets,
  coalesce(sum(amount), 0::numeric) AS schedule_amount,
  count(*) FILTER (WHERE asset_company_id IS NULL) AS missing_asset,
  count(*) FILTER (WHERE target_journal_id IS NULL) AS missing_journal,
  count(*) FILTER (WHERE coalesce(journal_deleted, false))
    AS deleted_journal,
  count(*) FILTER (WHERE coalesce(journal_draft, false)) AS draft_journal,
  count(*) FILTER (
    WHERE journal_company_id IS DISTINCT FROM asset_company_id
  ) AS company_mismatch,
  count(*) FILTER (
    WHERE journal_store_id IS DISTINCT FROM asset_store_id
  ) AS store_mismatch,
  count(*) FILTER (WHERE amount <= 0) AS nonpositive_amount,
  count(*) FILTER (
    WHERE asset_debit IS DISTINCT FROM amount
       OR asset_credit IS DISTINCT FROM amount
  ) AS journal_amount_shape_mismatch,
  count(*) FILTER (WHERE source_ref_id IS NULL) AS missing_source_ref_id,
  count(*) FILTER (WHERE source_ref_type IS NULL)
    AS missing_source_ref_type,
  count(*) FILTER (WHERE erp_event_kind IS NULL)
    AS missing_erp_event_kind,
  (SELECT count(*) FROM duplicate_keys) AS duplicate_asset_month_groups
FROM schedule_lines;

-- 05. Acquisition linkage, amount, ownership, lifecycle, and uniqueness.
WITH linked AS (
  SELECT
    f.asset_id,
    f.company_id AS asset_company_id,
    f.store_id AS asset_store_id,
    f.account_id AS asset_account_id,
    f.acquisition_cost,
    f.related_journal_line_id,
    jl.line_id,
    jl.account_id AS line_account_id,
    jl.store_id AS line_store_id,
    jl.debit,
    jl.credit,
    jl.is_deleted AS line_deleted,
    je.journal_id,
    je.company_id AS journal_company_id,
    je.is_deleted AS journal_deleted
  FROM public.fixed_assets f
  LEFT JOIN public.journal_lines jl
    ON jl.line_id = f.related_journal_line_id
  LEFT JOIN public.journal_entries je ON je.journal_id = jl.journal_id
  WHERE f.related_journal_line_id IS NOT NULL
),
duplicates AS (
  SELECT related_journal_line_id, count(*) AS row_count
  FROM public.fixed_assets
  WHERE related_journal_line_id IS NOT NULL
  GROUP BY related_journal_line_id
  HAVING count(*) > 1
)
SELECT
  count(*) AS linked_assets,
  count(*) FILTER (WHERE line_id IS NULL) AS missing_related_line,
  count(*) FILTER (
    WHERE coalesce(line_deleted, false)
       OR coalesce(journal_deleted, false)
  ) AS deleted_acquisition_link,
  count(*) FILTER (
    WHERE line_id IS NOT NULL
      AND acquisition_cost <> greatest(debit, credit)
  ) AS acquisition_amount_mismatch,
  coalesce(sum(
    abs(acquisition_cost - greatest(debit, credit))
  ) FILTER (
    WHERE line_id IS NOT NULL
      AND acquisition_cost <> greatest(debit, credit)
  ), 0::numeric) AS acquisition_absolute_delta,
  count(*) FILTER (
    WHERE line_id IS NOT NULL
      AND line_account_id IS DISTINCT FROM asset_account_id
  ) AS acquisition_account_mismatch,
  count(*) FILTER (
    WHERE line_id IS NOT NULL
      AND journal_company_id IS DISTINCT FROM asset_company_id
  ) AS acquisition_company_mismatch,
  count(*) FILTER (
    WHERE line_id IS NOT NULL
      AND line_store_id IS DISTINCT FROM asset_store_id
  ) AS acquisition_store_mismatch,
  (SELECT count(*) FROM duplicates) AS duplicate_related_line_groups
FROM linked;

-- 06. Shadow comparison: canonical month-end schedule versus legacy templates.
WITH params AS (
  SELECT
    (date_trunc('month', current_date) - interval '1 month')::date
      AS target_month
),
expense_accumulated AS (
  SELECT
    jl.fixed_asset_id AS asset_id,
    sum(jl.debit) AS accumulated_amount
  FROM public.journal_lines jl
  JOIN public.journal_entries je ON je.journal_id = jl.journal_id
  JOIN public.accounts a ON a.account_id = jl.account_id
  WHERE jl.fixed_asset_id IS NOT NULL
    AND a.account_code = '7100'
    AND NOT jl.is_deleted
    AND NOT je.is_deleted
  GROUP BY jl.fixed_asset_id
),
scheduled_engine AS (
  SELECT
    f.asset_id,
    f.company_id,
    f.store_id,
    p.target_month,
    f.acquisition_date,
    f.acquisition_cost - coalesce(f.salvage_value, 0)
      AS depreciable_base,
    round(
      (f.acquisition_cost - coalesce(f.salvage_value, 0))
        / (f.useful_life_years * 12),
      0
    ) AS monthly_amount,
    coalesce(e.accumulated_amount, 0::numeric) AS accumulated_amount
  FROM public.fixed_assets f
  CROSS JOIN params p
  LEFT JOIN expense_accumulated e ON e.asset_id = f.asset_id
  WHERE f.is_active IS TRUE
    AND f.store_id IS NOT NULL
    AND f.impaired_at IS NULL
    AND f.useful_life_years > 0
    AND f.acquisition_cost IS NOT NULL
    AND f.acquisition_date
      <= (p.target_month + interval '1 month - 1 day')::date
    AND f.acquisition_cost - coalesce(f.salvage_value, 0) > 0
    AND round(
      (f.acquisition_cost - coalesce(f.salvage_value, 0))
        / (f.useful_life_years * 12),
      0
    ) > 0
    AND coalesce(e.accumulated_amount, 0)
      < f.acquisition_cost - coalesce(f.salvage_value, 0)
),
scheduled_projection AS (
  SELECT
    s.*,
    least(
      s.monthly_amount,
      s.depreciable_base - s.accumulated_amount
    ) AS projected_amount,
    sjp.journal_id AS already_posted_journal
  FROM scheduled_engine s
  LEFT JOIN public.scheduled_journal_posting sjp
    ON sjp.schedule_type = 'depreciation'
   AND sjp.schedule_id = s.asset_id
   AND sjp.period_month = s.target_month
),
legacy_engine AS (
  SELECT
    rjl.fixed_asset_id AS asset_id,
    f.company_id,
    f.store_id,
    sum(rjl.debit) FILTER (WHERE a.account_code = '7100')
      AS template_amount
  FROM public.recurring_journals rj
  JOIN public.recurring_journal_lines rjl
    ON rjl.recurring_id = rj.recurring_id
  JOIN public.fixed_assets f ON f.asset_id = rjl.fixed_asset_id
  JOIN public.accounts a ON a.account_id = rjl.account_id
  WHERE rj.enabled IS TRUE
    AND rj.description LIKE '%감가상각%'
    AND (rjl.debit > 0 OR rjl.credit > 0)
    AND f.store_id IS NOT NULL
  GROUP BY rjl.fixed_asset_id, f.company_id, f.store_id
),
active_assets AS (
  SELECT
    f.asset_id,
    f.acquisition_date,
    f.acquisition_cost - coalesce(f.salvage_value, 0)
      AS depreciable_base,
    CASE
      WHEN f.useful_life_years > 0
        THEN round(
          (f.acquisition_cost - coalesce(f.salvage_value, 0))
            / (f.useful_life_years * 12),
          0
        )
    END AS monthly_amount
  FROM public.fixed_assets f
  WHERE f.is_active IS TRUE AND f.store_id IS NOT NULL
),
classified AS (
  SELECT
    a.asset_id,
    a.acquisition_date,
    a.depreciable_base,
    a.monthly_amount,
    s.asset_id IS NOT NULL AS in_scheduled_engine,
    l.asset_id IS NOT NULL AS in_legacy_engine,
    s.target_month,
    s.projected_amount,
    s.already_posted_journal,
    l.template_amount
  FROM active_assets a
  LEFT JOIN scheduled_projection s ON s.asset_id = a.asset_id
  LEFT JOIN legacy_engine l ON l.asset_id = a.asset_id
)
SELECT
  max(c.target_month) AS target_month,
  count(*) AS active_assets_with_store,
  count(*) FILTER (WHERE c.in_scheduled_engine)
    AS scheduled_engine_assets,
  count(DISTINCT s_company.company_id) AS scheduled_engine_companies,
  count(DISTINCT s_company.store_id) AS scheduled_engine_stores,
  coalesce(sum(c.projected_amount) FILTER (
    WHERE c.in_scheduled_engine
  ), 0::numeric) AS scheduled_projected_amount,
  coalesce(sum(c.depreciable_base - s_company.accumulated_amount) FILTER (
    WHERE c.in_scheduled_engine
  ), 0::numeric) AS scheduled_remaining_depreciable_base,
  count(*) FILTER (
    WHERE c.in_scheduled_engine AND c.already_posted_journal IS NOT NULL
  ) AS already_posted_assets,
  count(*) FILTER (
    WHERE c.in_scheduled_engine AND c.already_posted_journal IS NULL
  ) AS runnable_assets,
  count(*) FILTER (WHERE c.in_legacy_engine) AS legacy_engine_assets,
  count(DISTINCT l_company.company_id) AS legacy_engine_companies,
  count(DISTINCT l_company.store_id) AS legacy_engine_stores,
  coalesce(sum(c.template_amount) FILTER (
    WHERE c.in_legacy_engine
  ), 0::numeric) AS legacy_template_amount,
  count(*) FILTER (
    WHERE c.in_scheduled_engine AND c.in_legacy_engine
  ) AS both,
  count(*) FILTER (
    WHERE NOT c.in_scheduled_engine AND c.in_legacy_engine
  )
    AS legacy_only,
  count(*) FILTER (
    WHERE c.in_scheduled_engine AND NOT c.in_legacy_engine
  )
    AS scheduled_only,
  count(*) FILTER (
    WHERE NOT c.in_scheduled_engine AND NOT c.in_legacy_engine
  )
    AS neither,
  count(*) FILTER (
    WHERE NOT c.in_scheduled_engine
      AND c.in_legacy_engine
      AND c.acquisition_date
        > coalesce(c.target_month, (SELECT target_month FROM params))
  ) AS legacy_only_acquired_after_target_month_start,
  count(*) FILTER (
    WHERE NOT c.in_scheduled_engine
      AND NOT c.in_legacy_engine
      AND c.depreciable_base > 0
      AND c.monthly_amount <= 0
  ) AS neither_rounded_to_zero
FROM classified c
LEFT JOIN scheduled_engine s_company ON s_company.asset_id = c.asset_id
LEFT JOIN legacy_engine l_company ON l_company.asset_id = c.asset_id;

-- 07. Account-side signatures for acquisition, depreciation, impairment, disposal.
WITH journal_links AS (
  SELECT
    'acquisition'::text AS stage,
    f.asset_id,
    jl.journal_id
  FROM public.fixed_assets f
  JOIN public.journal_lines jl ON jl.line_id = f.related_journal_line_id

  UNION ALL

  SELECT
    'depreciation',
    sjp.schedule_id,
    sjp.journal_id
  FROM public.scheduled_journal_posting sjp
  WHERE sjp.schedule_type = 'depreciation'

  UNION ALL

  SELECT
    'impairment',
    ai.asset_id,
    ai.journal_id
  FROM public.asset_impairments ai
  WHERE ai.journal_id IS NOT NULL

  UNION ALL

  SELECT
    'disposal',
    f.asset_id,
    f.disposal_journal_id
  FROM public.fixed_assets f
  WHERE f.disposal_journal_id IS NOT NULL
),
lines AS (
  SELECT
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
  JOIN public.journal_entries je
    ON je.journal_id = l.journal_id AND NOT je.is_deleted
  JOIN public.journal_lines jl
    ON jl.journal_id = l.journal_id AND NOT jl.is_deleted
  JOIN public.accounts a ON a.account_id = jl.account_id
)
SELECT
  stage,
  account_code,
  side,
  count(*) AS linked_lines,
  sum(debit) AS debit_total,
  sum(credit) AS credit_total
FROM lines
GROUP BY stage, account_code, side
ORDER BY stage, account_code, side;

-- 08. Opaque asset, impairment, and depreciation-schedule fingerprints.
WITH domains(domain) AS (
  VALUES
    ('fixed_assets'),
    ('asset_impairments'),
    ('depreciation_schedule')
),
payloads AS (
  SELECT
    'fixed_assets'::text AS domain,
    concat_ws(
      '|',
      asset_id::text,
      company_id::text,
      coalesce(store_id::text, '∅'),
      account_id::text,
      acquisition_date::text,
      acquisition_cost::text,
      useful_life_years::text,
      coalesce(salvage_value::text, '∅'),
      coalesce(is_active::text, '∅'),
      coalesce(related_journal_line_id::text, '∅'),
      coalesce(impaired_value::text, '∅'),
      coalesce(impaired_at::text, '∅'),
      coalesce(disposed_at::text, '∅'),
      coalesce(disposal_proceeds::text, '∅'),
      coalesce(disposal_journal_id::text, '∅')
    ) AS payload
  FROM public.fixed_assets

  UNION ALL

  SELECT
    'asset_impairments',
    concat_ws(
      '|',
      impairment_id::text,
      asset_id::text,
      impairment_date::text,
      impaired_value::text,
      coalesce(journal_id::text, '∅')
    )
  FROM public.asset_impairments

  UNION ALL

  SELECT
    'depreciation_schedule',
    concat_ws(
      '|',
      schedule_id::text,
      period_month::text,
      coalesce(journal_id::text, '∅'),
      coalesce(amount::text, '∅')
    )
  FROM public.scheduled_journal_posting
  WHERE schedule_type = 'depreciation'
)
SELECT
  d.domain,
  count(p.payload) AS payload_rows,
  md5(coalesce(string_agg(p.payload, E'\n' ORDER BY p.payload), ''))
    AS fingerprint
FROM domains d
LEFT JOIN payloads p ON p.domain = d.domain
GROUP BY d.domain
ORDER BY d.domain;
