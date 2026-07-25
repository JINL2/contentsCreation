/*
  ERP Journal PostingRequestClaim preflight — READ ONLY

  Every executable statement is SELECT or WITH ... SELECT.
  Safe both before and after the additive draft is installed.
  No payload, business row, function source, credential, or free text is
  returned. Catalog definition hashes are returned instead of definitions
  where possible.
*/

-- 01. Exact object-name conflicts before installation.
WITH expected(object_kind, object_name) AS (
  VALUES
    ('relation', 'posting_claims'),
    ('relation', 'posting_claim_keys'),
    ('relation', 'posting_claim_journals'),
    ('function', 'claim_posting_identity_v1'),
    ('function', 'complete_posting_claim_v1'),
    ('function', 'protect_posting_claim_v1'),
    ('function', 'protect_posting_claim_child_v1'),
    ('function', 'assert_posting_claim_consistency_v1')
),
actual AS (
  SELECT 'relation'::text AS object_kind, c.relname AS object_name
  FROM pg_catalog.pg_class c
  JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
  WHERE n.nspname = 'private'

  UNION ALL

  SELECT 'function', p.proname
  FROM pg_catalog.pg_proc p
  JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'private'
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

-- 02. Required schema, extension location, PK types, and schema ACL.
WITH required_columns(table_schema, table_name, column_name) AS (
  VALUES
    ('public', 'companies', 'company_id'),
    ('public', 'journal_entries', 'journal_id'),
    ('public', 'journal_entries', 'company_id')
)
SELECT
  exists (
    SELECT 1
    FROM pg_catalog.pg_namespace
    WHERE nspname = 'private'
  ) AS private_schema_exists,
  (
    SELECT pg_catalog.pg_get_userbyid(nspowner)
    FROM pg_catalog.pg_namespace
    WHERE nspname = 'private'
  ) AS private_schema_owner,
  CASE
    WHEN exists (
      SELECT 1 FROM pg_catalog.pg_namespace WHERE nspname = 'private'
    )
    THEN pg_catalog.has_schema_privilege('anon', 'private', 'USAGE')
  END AS anon_private_usage,
  CASE
    WHEN exists (
      SELECT 1 FROM pg_catalog.pg_namespace WHERE nspname = 'private'
    )
    THEN pg_catalog.has_schema_privilege(
      'authenticated', 'private', 'USAGE'
    )
  END AS authenticated_private_usage,
  CASE
    WHEN exists (
      SELECT 1 FROM pg_catalog.pg_namespace WHERE nspname = 'private'
    )
    THEN pg_catalog.has_schema_privilege('service_role', 'private', 'USAGE')
  END AS service_role_private_usage,
  (
    SELECT n.nspname
    FROM pg_catalog.pg_extension e
    JOIN pg_catalog.pg_namespace n ON n.oid = e.extnamespace
    WHERE e.extname = 'pgcrypto'
  ) AS pgcrypto_schema,
  (
    pg_catalog.to_regclass(
      'private.posting_identity_namespaces'
    ) IS NOT NULL
    AND pg_catalog.to_regclass(
      'private.posting_operation_contracts'
    ) IS NOT NULL
    AND pg_catalog.to_regclass(
      'private.posting_result_roles'
    ) IS NOT NULL
    AND pg_catalog.to_regprocedure(
      'private.resolve_posting_identity_namespace_v1(text,text,text)'
    ) IS NOT NULL
    AND pg_catalog.to_regprocedure(
      'private.resolve_posting_operation_contract_v1(text)'
    ) IS NOT NULL
  ) AS release2b_registry_ready,
  (
    SELECT pg_catalog.count(*) = 3
    FROM required_columns r
    JOIN information_schema.columns c
      ON c.table_schema = r.table_schema
     AND c.table_name = r.table_name
     AND c.column_name = r.column_name
     AND c.udt_name = 'uuid'
  ) AS required_uuid_columns_present;

-- 03. Current journal source/index contract.
SELECT
  i.indexname,
  i.indexdef ILIKE '% unique %' AS unique_signal,
  i.indexdef ILIKE '%company_id%' AS company_signal,
  i.indexdef ILIKE '%erp_event_kind%' AS event_signal,
  i.indexdef ILIKE '%source_ref_type%' AS source_type_signal,
  i.indexdef ILIKE '%source_ref_id%' AS source_id_signal,
  i.indexdef ILIKE '%is_deleted = false%'
    OR i.indexdef ILIKE '%not is_deleted%' AS active_only_signal,
  pg_catalog.md5(i.indexdef) AS definition_hash
FROM pg_catalog.pg_indexes i
WHERE i.schemaname = 'public'
  AND i.tablename = 'journal_entries'
  AND (
    i.indexname = 'idx_je_erp_idempotency'
    OR i.indexdef ILIKE '%source_ref_id%'
  )
ORDER BY i.indexname;

-- 04. Source tuple completeness baseline; counts only.
SELECT
  pg_catalog.count(*) FILTER (
    WHERE NOT is_deleted
  ) AS active_journals,
  pg_catalog.count(*) FILTER (
    WHERE NOT is_deleted
      AND source_ref_id IS NOT NULL
  ) AS active_source_id_present,
  pg_catalog.count(*) FILTER (
    WHERE NOT is_deleted
      AND source_ref_type IS NOT NULL
  ) AS active_source_type_present,
  pg_catalog.count(*) FILTER (
    WHERE NOT is_deleted
      AND erp_event_kind IS NOT NULL
  ) AS active_event_present,
  pg_catalog.count(*) FILTER (
    WHERE NOT is_deleted
      AND (
        (source_ref_id IS NULL)::integer
        + (source_ref_type IS NULL)::integer
        + (erp_event_kind IS NULL)::integer
      ) NOT IN (0, 3)
  ) AS active_partial_source_tuples
FROM public.journal_entries;

-- 05. Source duplicates, both active and soft-deleted history.
WITH grouped AS (
  SELECT
    company_id,
    erp_event_kind,
    source_ref_type,
    source_ref_id,
    pg_catalog.count(*) AS all_count,
    pg_catalog.count(*) FILTER (WHERE NOT is_deleted) AS active_count
  FROM public.journal_entries
  WHERE source_ref_id IS NOT NULL
    AND source_ref_type IS NOT NULL
    AND erp_event_kind IS NOT NULL
  GROUP BY
    company_id,
    erp_event_kind,
    source_ref_type,
    source_ref_id
)
SELECT
  pg_catalog.count(*) FILTER (WHERE active_count > 1)
    AS active_duplicate_groups,
  pg_catalog.count(*) FILTER (WHERE all_count > 1)
    AS all_history_duplicate_groups,
  coalesce(pg_catalog.max(active_count), 0)
    AS max_active_multiplicity,
  coalesce(pg_catalog.max(all_count), 0)
    AS max_history_multiplicity
FROM grouped;

-- 06. Post-install table constraints and indexes; empty before installation.
WITH relations AS (
  SELECT c.oid, c.relname
  FROM pg_catalog.pg_class c
  JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
  WHERE n.nspname = 'private'
    AND c.relname IN (
      'posting_claims',
      'posting_claim_keys',
      'posting_claim_journals'
    )
),
constraint_sets AS (
  SELECT
    r.relname,
    pg_catalog.count(con.oid) AS constraint_count,
    pg_catalog.count(con.oid) FILTER (WHERE con.contype = 'p')
      AS primary_key_count,
    pg_catalog.count(con.oid) FILTER (WHERE con.contype = 'u')
      AS unique_count,
    pg_catalog.count(con.oid) FILTER (WHERE con.contype = 'f')
      AS foreign_key_count,
    pg_catalog.count(con.oid) FILTER (WHERE con.contype = 'c')
      AS check_count,
    pg_catalog.md5(pg_catalog.string_agg(
      con.conname || ':' || pg_catalog.pg_get_constraintdef(con.oid, true),
      E'\n' ORDER BY con.conname
    )) AS constraint_set_hash
  FROM relations r
  LEFT JOIN pg_catalog.pg_constraint con ON con.conrelid = r.oid
  GROUP BY r.relname
),
index_sets AS (
  SELECT
    r.relname,
    pg_catalog.count(i.indexrelid) AS index_count,
    pg_catalog.md5(pg_catalog.string_agg(
      pg_catalog.pg_get_indexdef(i.indexrelid),
      E'\n' ORDER BY i.indexrelid::pg_catalog.regclass::text
    )) AS index_set_hash
  FROM relations r
  LEFT JOIN pg_catalog.pg_index i ON i.indrelid = r.oid
  GROUP BY r.relname
),
column_sets AS (
  SELECT
    r.relname,
    pg_catalog.count(a.attnum) FILTER (
      WHERE a.attname IN (
        'input_hash_version',
        'input_hash',
        'plan_hash_version',
        'execution_plan_hash'
      )
    ) AS dual_hash_column_count,
    pg_catalog.count(a.attnum) FILTER (
      WHERE a.attname = 'operation_kind'
    ) AS operation_kind_column_count,
    pg_catalog.count(a.attnum) FILTER (
      WHERE a.attname = 'operation_contract_version'
    ) AS operation_contract_version_column_count,
    pg_catalog.count(a.attnum) FILTER (
      WHERE a.attname = 'namespace_contract_version'
    ) AS namespace_contract_version_column_count,
    pg_catalog.count(a.attnum) FILTER (
      WHERE a.attname = 'journal_company_id'
    ) AS journal_company_column_count
  FROM relations r
  LEFT JOIN pg_catalog.pg_attribute a
    ON a.attrelid = r.oid
   AND a.attnum > 0
   AND NOT a.attisdropped
  GROUP BY r.relname
)
SELECT
  r.relname AS relation_name,
  cs.constraint_count,
  cs.primary_key_count,
  cs.unique_count,
  cs.foreign_key_count,
  cs.check_count,
  ix.index_count,
  cols.dual_hash_column_count,
  cols.operation_kind_column_count,
  cols.operation_contract_version_column_count,
  cols.namespace_contract_version_column_count,
  cols.journal_company_column_count,
  cs.constraint_set_hash,
  ix.index_set_hash
FROM relations r
JOIN constraint_sets cs ON cs.relname = r.relname
JOIN index_sets ix ON ix.relname = r.relname
JOIN column_sets cols ON cols.relname = r.relname
ORDER BY r.relname;

-- 07. Post-install helper/constraint-trigger definitions; empty before install.
WITH functions AS (
  SELECT
    p.oid,
    p.proname,
    pg_catalog.pg_get_function_identity_arguments(p.oid)
      AS identity_arguments,
    p.prosecdef AS security_definer,
    p.provolatile,
    pg_catalog.md5(pg_catalog.pg_get_functiondef(p.oid))
      AS definition_hash
  FROM pg_catalog.pg_proc p
  JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'private'
    AND p.proname IN (
      'claim_posting_identity_v1',
      'complete_posting_claim_v1',
      'protect_posting_claim_v1',
      'protect_posting_claim_child_v1',
      'assert_posting_claim_consistency_v1'
    )
),
triggers AS (
  SELECT
    t.tgname,
    c.relname AS relation_name,
    t.tgdeferrable,
    t.tginitdeferred,
    pg_catalog.md5(pg_catalog.pg_get_triggerdef(t.oid, true))
      AS definition_hash
  FROM pg_catalog.pg_trigger t
  JOIN pg_catalog.pg_class c ON c.oid = t.tgrelid
  JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
  WHERE n.nspname = 'private'
    AND NOT t.tgisinternal
    AND t.tgname IN (
      'posting_claims_consistency_ct',
      'posting_claim_journals_consistency_ct',
      'posting_claims_protect_trg',
      'posting_claim_keys_protect_trg',
      'posting_claim_journals_protect_trg'
    )
)
SELECT
  'function'::text AS object_kind,
  f.proname AS object_name,
  f.identity_arguments AS detail,
  f.security_definer,
  NULL::boolean AS deferrable,
  NULL::boolean AS initially_deferred,
  f.definition_hash
FROM functions f

UNION ALL

SELECT
  'trigger',
  t.tgname,
  t.relation_name,
  NULL,
  t.tgdeferrable,
  t.tginitdeferred,
  t.definition_hash
FROM triggers t
ORDER BY object_kind, object_name;

-- 08. Post-install object ACL; expected false for all API roles.
WITH objects AS (
  SELECT
    'table'::text AS object_kind,
    c.relname AS object_name,
    c.oid AS object_oid
  FROM pg_catalog.pg_class c
  JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
  WHERE n.nspname = 'private'
    AND c.relkind IN ('r', 'p')
    AND c.relname IN (
      'posting_claims',
      'posting_claim_keys',
      'posting_claim_journals'
    )
),
functions AS (
  SELECT
    'function'::text AS object_kind,
    p.oid::pg_catalog.regprocedure::text AS object_name,
    p.oid AS object_oid
  FROM pg_catalog.pg_proc p
  JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'private'
    AND p.proname IN (
      'claim_posting_identity_v1',
      'complete_posting_claim_v1',
      'protect_posting_claim_v1',
      'protect_posting_claim_child_v1',
      'assert_posting_claim_consistency_v1'
    )
)
SELECT
  o.object_kind,
  o.object_name,
  CASE WHEN o.object_kind = 'table'
    THEN pg_catalog.has_table_privilege('anon', o.object_oid, 'SELECT')
    ELSE pg_catalog.has_function_privilege('anon', o.object_oid, 'EXECUTE')
  END AS anon_access,
  CASE WHEN o.object_kind = 'table'
    THEN pg_catalog.has_table_privilege(
      'authenticated', o.object_oid, 'SELECT'
    )
    ELSE pg_catalog.has_function_privilege(
      'authenticated', o.object_oid, 'EXECUTE'
    )
  END AS authenticated_access,
  CASE WHEN o.object_kind = 'table'
    THEN pg_catalog.has_table_privilege(
      'service_role', o.object_oid, 'SELECT'
    )
    ELSE pg_catalog.has_function_privilege(
      'service_role', o.object_oid, 'EXECUTE'
    )
  END AS service_role_access
FROM (
  SELECT * FROM objects
  UNION ALL
  SELECT * FROM functions
) o
ORDER BY o.object_kind, o.object_name;

-- 09. Caller-cohort identity/locking readiness; definition signals only.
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
    n.nspname AS function_schema,
    p.proname AS function_name,
    pg_catalog.lower(p.prosrc) AS src
  FROM pg_catalog.pg_proc p
  JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
  WHERE p.prokind = 'f'
    AND n.nspname IN ('public', 'private')
),
signals AS (
  SELECT
    t.cohort,
    t.function_name,
    f.function_schema,
    f.src LIKE '%source_ref_id%' AS source_identity,
    f.src LIKE '%client_request%' OR f.src LIKE '%command_id%'
      AS request_identity,
    f.src LIKE '%for update%' AS row_lock,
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
    AS source_identity_signal_count,
  pg_catalog.count(*) FILTER (WHERE request_identity)
    AS request_identity_signal_count,
  pg_catalog.count(*) FILTER (WHERE row_lock)
    AS row_lock_signal_count,
  pg_catalog.count(*) FILTER (WHERE advisory_lock)
    AS advisory_lock_signal_count,
  pg_catalog.count(*) FILTER (WHERE unique_claim)
    AS unique_claim_signal_count
FROM signals
GROUP BY cohort
ORDER BY cohort;
