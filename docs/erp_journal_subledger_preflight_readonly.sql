/*
  ERP journal subsidiary-ledger preflight — READ ONLY

  Every executable statement is SELECT or WITH ... SELECT.
  Run all statements in one REPEATABLE READ, READ ONLY transaction.
  This file does not define debt/prepaid/payroll amount semantics where the
  current schema does not prove them.
*/

-- 01. Structural hashes for the scoped subledger tables.
WITH scoped(schema_name, table_name) AS (
  VALUES
    ('public', 'debts_receivable'),
    ('public', 'debt_payments'),
    ('public', 'cash_locations'),
    ('public', 'journal_amount_stock_flow'),
    ('public', 'fixed_assets'),
    ('public', 'asset_impairments'),
    ('public', 'prepaid_rent'),
    ('public', 'deferred_expense'),
    ('public', 'inventory_impairments'),
    ('public', 'inventory_cost_ledger'),
    ('public', 'inventory_cost_layers'),
    ('public', 'employee_record_salary')
),
relations AS (
  SELECT
    n.oid AS namespace_oid,
    c.oid AS relation_oid,
    n.nspname AS schema_name,
    c.relname AS table_name,
    c.reltuples::bigint AS estimated_rows
  FROM scoped s
  JOIN pg_namespace n ON n.nspname = s.schema_name
  JOIN pg_class c
    ON c.relnamespace = n.oid
   AND c.relname = s.table_name
   AND c.relkind IN ('r', 'p')
),
constraint_hashes AS (
  SELECT
    r.relation_oid,
    md5(
      coalesce(
        string_agg(
          con.conname || ':' || pg_get_constraintdef(con.oid, true),
          E'\n'
          ORDER BY con.conname
        ),
        ''
      )
    ) AS constraint_set_hash
  FROM relations r
  LEFT JOIN pg_constraint con ON con.conrelid = r.relation_oid
  GROUP BY r.relation_oid
),
index_hashes AS (
  SELECT
    r.relation_oid,
    md5(
      coalesce(
        string_agg(
          i.relname || ':' || pg_get_indexdef(i.oid),
          E'\n'
          ORDER BY i.relname
        ),
        ''
      )
    ) AS index_set_hash
  FROM relations r
  LEFT JOIN pg_index x ON x.indrelid = r.relation_oid
  LEFT JOIN pg_class i ON i.oid = x.indexrelid
  GROUP BY r.relation_oid
)
SELECT
  r.schema_name,
  r.table_name,
  r.estimated_rows,
  c.constraint_set_hash,
  i.index_set_hash
FROM relations r
JOIN constraint_hashes c USING (relation_oid)
JOIN index_hashes i USING (relation_oid)
ORDER BY r.schema_name, r.table_name;

-- 02. Active-finalized line dimension coverage and ownership.
WITH base AS (
  SELECT
    je.company_id AS journal_company_id,
    je.store_id AS journal_store_id,
    jl.*
  FROM public.journal_entries je
  JOIN public.journal_lines jl ON jl.journal_id = je.journal_id
  WHERE je.is_deleted = false
    AND coalesce(je.is_draft, false) = false
    AND jl.is_deleted = false
),
checks AS (
  SELECT
    'debt'::text AS domain,
    count(*) FILTER (WHERE b.debt_id IS NOT NULL) AS non_null_lines,
    count(DISTINCT b.debt_id) FILTER (
      WHERE b.debt_id IS NOT NULL
    ) AS distinct_targets,
    count(*) FILTER (
      WHERE b.debt_id IS NOT NULL AND d.debt_id IS NULL
    ) AS missing_targets,
    count(*) FILTER (
      WHERE b.debt_id IS NOT NULL
        AND d.debt_id IS NOT NULL
        AND coalesce(d.is_active, true) = false
    ) AS inactive_targets,
    count(*) FILTER (
      WHERE b.debt_id IS NOT NULL
        AND d.company_id IS DISTINCT FROM b.journal_company_id
    ) AS cross_company_targets
  FROM base b
  LEFT JOIN public.debts_receivable d ON d.debt_id = b.debt_id

  UNION ALL

  SELECT
    'cash',
    count(*) FILTER (WHERE b.cash_location_id IS NOT NULL),
    count(DISTINCT b.cash_location_id) FILTER (
      WHERE b.cash_location_id IS NOT NULL
    ),
    count(*) FILTER (
      WHERE b.cash_location_id IS NOT NULL
        AND c.cash_location_id IS NULL
    ),
    count(*) FILTER (
      WHERE b.cash_location_id IS NOT NULL
        AND c.cash_location_id IS NOT NULL
        AND coalesce(c.is_deleted, false)
    ),
    count(*) FILTER (
      WHERE b.cash_location_id IS NOT NULL
        AND c.company_id IS DISTINCT FROM b.journal_company_id
    )
  FROM base b
  LEFT JOIN public.cash_locations c
    ON c.cash_location_id = b.cash_location_id

  UNION ALL

  SELECT
    'fixed_asset',
    count(*) FILTER (WHERE b.fixed_asset_id IS NOT NULL),
    count(DISTINCT b.fixed_asset_id) FILTER (
      WHERE b.fixed_asset_id IS NOT NULL
    ),
    count(*) FILTER (
      WHERE b.fixed_asset_id IS NOT NULL AND f.asset_id IS NULL
    ),
    count(*) FILTER (
      WHERE b.fixed_asset_id IS NOT NULL
        AND f.asset_id IS NOT NULL
        AND coalesce(f.is_active, true) = false
    ),
    count(*) FILTER (
      WHERE b.fixed_asset_id IS NOT NULL
        AND f.company_id IS DISTINCT FROM b.journal_company_id
    )
  FROM base b
  LEFT JOIN public.fixed_assets f
    ON f.asset_id = b.fixed_asset_id

  UNION ALL

  SELECT
    'prepaid',
    count(*) FILTER (WHERE b.prepaid_rent_id IS NOT NULL),
    count(DISTINCT b.prepaid_rent_id) FILTER (
      WHERE b.prepaid_rent_id IS NOT NULL
    ),
    count(*) FILTER (
      WHERE b.prepaid_rent_id IS NOT NULL AND p.prepaid_id IS NULL
    ),
    count(*) FILTER (
      WHERE b.prepaid_rent_id IS NOT NULL
        AND p.prepaid_id IS NOT NULL
        AND p.is_active = false
    ),
    count(*) FILTER (
      WHERE b.prepaid_rent_id IS NOT NULL
        AND p.company_id IS DISTINCT FROM b.journal_company_id
    )
  FROM base b
  LEFT JOIN public.prepaid_rent p
    ON p.prepaid_id = b.prepaid_rent_id

  UNION ALL

  SELECT
    'inventory_impairment',
    count(*) FILTER (WHERE b.inventory_impairment_id IS NOT NULL),
    count(DISTINCT b.inventory_impairment_id) FILTER (
      WHERE b.inventory_impairment_id IS NOT NULL
    ),
    count(*) FILTER (
      WHERE b.inventory_impairment_id IS NOT NULL
        AND i.impairment_id IS NULL
    ),
    NULL::bigint,
    count(*) FILTER (
      WHERE b.inventory_impairment_id IS NOT NULL
        AND i.company_id IS DISTINCT FROM b.journal_company_id
    )
  FROM base b
  LEFT JOIN public.inventory_impairments i
    ON i.impairment_id = b.inventory_impairment_id

  UNION ALL

  SELECT
    'payroll',
    count(*) FILTER (WHERE b.employee_record_salary_id IS NOT NULL),
    count(DISTINCT b.employee_record_salary_id) FILTER (
      WHERE b.employee_record_salary_id IS NOT NULL
    ),
    count(*) FILTER (
      WHERE b.employee_record_salary_id IS NOT NULL
        AND s.employee_record_salary_id IS NULL
    ),
    count(*) FILTER (
      WHERE b.employee_record_salary_id IS NOT NULL
        AND s.employee_record_salary_id IS NOT NULL
        AND s.is_deleted
    ),
    count(*) FILTER (
      WHERE b.employee_record_salary_id IS NOT NULL
        AND s.company_id IS DISTINCT FROM b.journal_company_id
    )
  FROM base b
  LEFT JOIN public.employee_record_salary s
    ON s.employee_record_salary_id = b.employee_record_salary_id
)
SELECT *
FROM checks
ORDER BY domain;

-- 03. Debt lineage debt: deleted/missing related journals and duplicate links.
WITH linked AS (
  SELECT
    d.debt_id,
    d.related_journal_id,
    je.journal_id,
    je.is_deleted
  FROM public.debts_receivable d
  LEFT JOIN public.journal_entries je
    ON je.journal_id = d.related_journal_id
  WHERE d.related_journal_id IS NOT NULL
),
duplicates AS (
  SELECT
    related_journal_id,
    count(*) AS row_count
  FROM public.debts_receivable
  WHERE related_journal_id IS NOT NULL
  GROUP BY related_journal_id
  HAVING count(*) > 1
)
SELECT
  (SELECT count(*) FROM linked) AS linked_debts,
  count(*) FILTER (WHERE journal_id IS NULL) AS missing_related_journal,
  count(*) FILTER (WHERE coalesce(is_deleted, false)) AS deleted_related_journal,
  (SELECT count(*) FROM duplicates) AS duplicate_journal_groups,
  (
    SELECT coalesce(sum(row_count - 1), 0)
    FROM duplicates
  ) AS duplicate_rows_beyond_first
FROM linked;

-- 04. Cash line-to-flow integrity. Both built-in and canonical-scope counts.
WITH base AS (
  SELECT
    je.company_id,
    je.store_id,
    jl.line_id,
    jl.cash_location_id,
    jl.debit,
    jl.credit
  FROM public.journal_entries je
  JOIN public.journal_lines jl ON jl.journal_id = je.journal_id
  WHERE je.is_deleted = false
    AND coalesce(je.is_draft, false) = false
    AND jl.is_deleted = false
    AND jl.cash_location_id IS NOT NULL
),
linked AS (
  SELECT
    b.*,
    f.flow_id,
    f.company_id AS flow_company_id,
    f.store_id AS flow_store_id,
    f.flow_amount
  FROM base b
  LEFT JOIN public.journal_amount_stock_flow f ON f.line_id = b.line_id
)
SELECT
  count(*) AS active_cash_lines,
  count(*) FILTER (WHERE flow_id IS NULL) AS missing_flow_rows,
  count(*) FILTER (
    WHERE flow_id IS NOT NULL
      AND abs(flow_amount) <> greatest(debit, credit)
  ) AS present_flow_amount_mismatches,
  coalesce(
    sum(greatest(debit, credit)) FILTER (WHERE flow_id IS NULL),
    0::numeric
  ) AS missing_flow_absolute_amount,
  count(*) FILTER (
    WHERE flow_id IS NOT NULL
      AND flow_company_id IS DISTINCT FROM company_id
  ) AS flow_company_mismatches,
  count(*) FILTER (
    WHERE flow_id IS NOT NULL
      AND flow_store_id IS DISTINCT FROM store_id
  ) AS flow_store_mismatches,
  (SELECT count(*) FROM public.v_cash_lines_without_stock_flow)
    AS built_in_missing_view_rows,
  (SELECT count(*) FROM public.v_stock_flow_bad_reference)
    AS built_in_bad_reference_rows
FROM linked;

-- 05. Cash running-balance chain.
WITH ordered AS (
  SELECT
    cash_location_id,
    balance_before,
    balance_after,
    lag(balance_after) OVER (
      PARTITION BY cash_location_id
      ORDER BY created_at_utc, flow_id
    ) AS previous_balance_after
  FROM public.journal_amount_stock_flow
),
per_location AS (
  SELECT
    cash_location_id,
    count(*) FILTER (
      WHERE previous_balance_after IS NOT NULL
        AND balance_before <> previous_balance_after
    ) AS mismatch_count,
    coalesce(
      sum(abs(balance_before - previous_balance_after)) FILTER (
        WHERE previous_balance_after IS NOT NULL
          AND balance_before <> previous_balance_after
      ),
      0::numeric
    ) AS absolute_delta
  FROM ordered
  GROUP BY cash_location_id
)
SELECT
  count(*) AS locations,
  count(*) FILTER (WHERE mismatch_count > 0) AS mismatch_locations,
  coalesce(sum(mismatch_count), 0) AS mismatch_transitions,
  coalesce(sum(absolute_delta), 0::numeric) AS absolute_delta_total
FROM per_location;

-- 06. Fixed-asset acquisition linkage.
WITH linked AS (
  SELECT
    f.asset_id,
    f.acquisition_cost,
    f.related_journal_line_id,
    jl.line_id,
    jl.debit,
    jl.credit,
    je.journal_id,
    je.is_deleted
  FROM public.fixed_assets f
  LEFT JOIN public.journal_lines jl
    ON jl.line_id = f.related_journal_line_id
  LEFT JOIN public.journal_entries je
    ON je.journal_id = jl.journal_id
  WHERE f.related_journal_line_id IS NOT NULL
)
SELECT
  count(*) AS linked_assets,
  count(*) FILTER (WHERE line_id IS NULL) AS missing_related_lines,
  count(*) FILTER (WHERE coalesce(is_deleted, false))
    AS related_lines_in_deleted_journals,
  count(*) FILTER (
    WHERE line_id IS NOT NULL
      AND acquisition_cost <> greatest(debit, credit)
  ) AS acquisition_amount_mismatches,
  coalesce(
    sum(abs(acquisition_cost - greatest(debit, credit))) FILTER (
      WHERE line_id IS NOT NULL
        AND acquisition_cost <> greatest(debit, credit)
    ),
    0::numeric
  ) AS absolute_delta_total,
  (SELECT count(*) FROM public.v_fa_line_bad_asset)
    AS built_in_bad_asset_rows
FROM linked;

-- 07. Prepaid initial-journal lineage.
WITH linked AS (
  SELECT
    p.prepaid_id,
    p.initial_journal_id,
    je.journal_id,
    je.is_deleted
  FROM public.prepaid_rent p
  LEFT JOIN public.journal_entries je
    ON je.journal_id = p.initial_journal_id
  WHERE p.initial_journal_id IS NOT NULL
),
duplicates AS (
  SELECT initial_journal_id, count(*) AS row_count
  FROM public.prepaid_rent
  WHERE initial_journal_id IS NOT NULL
  GROUP BY initial_journal_id
  HAVING count(*) > 1
)
SELECT
  count(*) AS linked_prepaid_rows,
  count(*) FILTER (WHERE journal_id IS NULL) AS missing_initial_journals,
  count(*) FILTER (WHERE coalesce(is_deleted, false))
    AS deleted_initial_journals,
  (SELECT count(*) FROM duplicates) AS duplicate_initial_journal_groups
FROM linked;

-- 08. Inventory built-in reconciliation surface.
SELECT
  (SELECT count(*) FROM public.v_erp_inventory_value_gap)
    AS company_rows,
  (
    SELECT count(*)
    FROM public.v_erp_inventory_value_gap
    WHERE coalesce(calibration_gap, 0) <> 0
  ) AS company_gap_rows,
  (
    SELECT coalesce(sum(abs(calibration_gap)), 0::numeric)
    FROM public.v_erp_inventory_value_gap
  ) AS company_gap_absolute_total,
  (
    SELECT coalesce(sum(negative_stock_rows), 0)
    FROM public.v_erp_inventory_value_gap
  ) AS negative_stock_rows,
  (SELECT count(*) FROM public.v_erp_store_inventory_delta) AS store_rows,
  (
    SELECT count(*)
    FROM public.v_erp_store_inventory_delta
    WHERE coalesce(delta_fin_prod, 0) <> 0
       OR coalesce(delta_fin_cache, 0) <> 0
       OR coalesce(delta_prod_cache, 0) <> 0
  ) AS store_gap_rows,
  (
    SELECT coalesce(sum(abs(delta_fin_prod)), 0::numeric)
    FROM public.v_erp_store_inventory_delta
  ) AS finance_product_absolute_delta,
  (
    SELECT count(*)
    FROM public.v_erp_invoice_journal_recon
  ) AS invoice_rows,
  (
    SELECT count(*)
    FROM public.v_erp_invoice_journal_recon
    WHERE coalesce(sales_diff, 0) <> 0
  ) AS invoice_mismatch_rows,
  (
    SELECT coalesce(sum(abs(sales_diff)), 0::numeric)
    FROM public.v_erp_invoice_journal_recon
  ) AS invoice_sales_diff_absolute_total;

-- 09. Inventory source-lineage coverage.
SELECT
  (SELECT count(*) FROM public.inventory_cost_ledger)
    AS cost_ledger_rows,
  (
    SELECT count(*)
    FROM public.inventory_cost_ledger
    WHERE source_ref_type IS NULL OR source_ref_id IS NULL
  ) AS cost_ledger_missing_source_tuple,
  (SELECT count(*) FROM public.inventory_cost_layers)
    AS cost_layer_rows,
  (
    SELECT count(*)
    FROM public.inventory_cost_layers
    WHERE source_ref_id IS NULL
  ) AS cost_layer_missing_source_id,
  (SELECT count(*) FROM public.inventory_impairments)
    AS impairment_rows,
  (
    SELECT count(*)
    FROM public.inventory_impairments i
    LEFT JOIN public.journal_entries je ON je.journal_id = i.journal_id
    WHERE i.journal_id IS NOT NULL
      AND (je.journal_id IS NULL OR je.is_deleted)
  ) AS impairment_missing_or_deleted_journal;

-- 10. Payroll ghost and deleted-target references.
WITH active_salary_lines AS (
  SELECT
    jl.employee_record_salary_id,
    s.employee_record_salary_id AS target_id,
    s.is_deleted
  FROM public.journal_entries je
  JOIN public.journal_lines jl ON jl.journal_id = je.journal_id
  LEFT JOIN public.employee_record_salary s
    ON s.employee_record_salary_id = jl.employee_record_salary_id
  WHERE je.is_deleted = false
    AND coalesce(je.is_draft, false) = false
    AND jl.is_deleted = false
    AND jl.employee_record_salary_id IS NOT NULL
)
SELECT
  count(*) AS active_salary_line_references,
  count(*) FILTER (WHERE target_id IS NULL) AS missing_salary_targets,
  count(*) FILTER (WHERE coalesce(is_deleted, false))
    AS deleted_salary_targets,
  (SELECT count(*) FROM public.v_integrity_salary_ghost)
    AS built_in_salary_ghost_rows
FROM active_salary_lines;

-- 11. Reconciliation view definitions. Unexpected drift is a stop.
WITH target_views(view_name) AS (
  VALUES
    ('v_cash_lines_without_stock_flow'),
    ('v_stock_flow_bad_reference'),
    ('v_fa_line_bad_asset'),
    ('v_erp_inventory_value_gap'),
    ('v_erp_store_inventory_delta'),
    ('v_erp_invoice_journal_recon'),
    ('v_integrity_salary_ghost')
)
SELECT
  v.view_name,
  md5(pg_get_viewdef(format('public.%I', v.view_name)::regclass, true))
    AS definition_hash
FROM target_views v
ORDER BY v.view_name;

-- 12. Opaque subledger-link fingerprints. No entity IDs are returned.
WITH base AS (
  SELECT
    je.company_id,
    je.store_id AS journal_store_id,
    jl.*
  FROM public.journal_entries je
  JOIN public.journal_lines jl ON jl.journal_id = je.journal_id
  WHERE je.is_deleted = false
    AND coalesce(je.is_draft, false) = false
    AND jl.is_deleted = false
),
payloads AS (
  SELECT
    'debt'::text AS domain,
    concat_ws(
      '|',
      company_id::text,
      debt_id::text,
      account_id::text,
      coalesce(counterparty_id::text, '∅'),
      coalesce(store_id::text, '∅'),
      debit::text,
      credit::text
    ) AS payload
  FROM base
  WHERE debt_id IS NOT NULL

  UNION ALL

  SELECT
    'cash',
    concat_ws(
      '|',
      company_id::text,
      cash_location_id::text,
      account_id::text,
      coalesce(store_id::text, '∅'),
      debit::text,
      credit::text
    )
  FROM base
  WHERE cash_location_id IS NOT NULL

  UNION ALL

  SELECT
    'fixed_asset',
    concat_ws(
      '|',
      company_id::text,
      fixed_asset_id::text,
      account_id::text,
      coalesce(store_id::text, '∅'),
      debit::text,
      credit::text
    )
  FROM base
  WHERE fixed_asset_id IS NOT NULL

  UNION ALL

  SELECT
    'prepaid',
    concat_ws(
      '|',
      company_id::text,
      prepaid_rent_id::text,
      account_id::text,
      coalesce(store_id::text, '∅'),
      debit::text,
      credit::text
    )
  FROM base
  WHERE prepaid_rent_id IS NOT NULL

  UNION ALL

  SELECT
    'inventory_impairment',
    concat_ws(
      '|',
      company_id::text,
      inventory_impairment_id::text,
      account_id::text,
      coalesce(store_id::text, '∅'),
      debit::text,
      credit::text
    )
  FROM base
  WHERE inventory_impairment_id IS NOT NULL

  UNION ALL

  SELECT
    'payroll',
    concat_ws(
      '|',
      company_id::text,
      employee_record_salary_id::text,
      account_id::text,
      coalesce(store_id::text, '∅'),
      debit::text,
      credit::text
    )
  FROM base
  WHERE employee_record_salary_id IS NOT NULL
)
SELECT
  domain,
  count(*) AS payload_rows,
  md5(string_agg(payload, E'\n' ORDER BY payload)) AS fingerprint
FROM payloads
GROUP BY domain
ORDER BY domain;
