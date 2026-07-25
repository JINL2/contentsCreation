/*
  Storebase ERP journal legacy contract zero gate — READ ONLY

  Purpose
  -------
  Prove that public.journal_entries.journal_type can be removed without
  breaking a database object or bypassing the canonical posting facade.

  This is a fail-closed pre-drop gate. It intentionally reports FAIL while
  the expand/migrate/observe phases are incomplete.

  Safety
  ------
  - Every executable statement is SELECT / WITH ... SELECT.
  - Run in one operator-supplied REPEATABLE READ, READ ONLY transaction.
  - Do not turn a failing gate into a warning.
  - The final migration must use DROP COLUMN ... RESTRICT, never CASCADE.

  Scope boundary
  --------------
  SQL cannot prove that a released mobile binary, BI export, or remote Edge
  source no longer reads a JSON key. The evidence-readiness gates below must
  be green, and the release checklist must attach the external static/runtime
  artifacts before this query is treated as authorization to drop.
*/

WITH RECURSIVE
target_relation AS MATERIALIZED (
  SELECT c.oid AS relation_oid
  FROM pg_catalog.pg_class c
  JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
  WHERE n.nspname = 'public'
    AND c.relname = 'journal_entries'
    AND c.relkind IN ('r', 'p')
),
target_column AS MATERIALIZED (
  SELECT
    tr.relation_oid,
    a.attnum
  FROM target_relation tr
  JOIN pg_catalog.pg_attribute a ON a.attrelid = tr.relation_oid
  WHERE a.attname = 'journal_type'
    AND a.attnum > 0
    AND NOT a.attisdropped
),
routines AS MATERIALIZED (
  SELECT
    p.oid,
    n.nspname AS routine_schema,
    p.proname AS routine_name,
    pg_catalog.pg_get_function_identity_arguments(p.oid)
      AS identity_arguments,
    regexp_replace(
      regexp_replace(
        lower(pg_catalog.pg_get_functiondef(p.oid)),
        '/\*.*?\*/',
        '',
        'gs'
      ),
      '--[^\n]*',
      '',
      'g'
    ) AS definition
  FROM pg_catalog.pg_proc p
  JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
  WHERE p.prokind IN ('f', 'p')
    AND n.nspname NOT IN (
      'pg_catalog',
      'information_schema',
      'pg_toast'
    )
),
routine_call_tokens AS MATERIALIZED (
  SELECT DISTINCT
    r.oid AS caller_oid,
    lower(m.captured[1]) AS callee_name
  FROM routines r
  CROSS JOIN LATERAL regexp_matches(
    r.definition,
    '\m([a-z_][a-z0-9_]*)[[:space:]]*\(',
    'g'
  ) AS m(captured)
),
routine_edges AS MATERIALIZED (
  /*
    PostgreSQL does not retain complete PL/pgSQL routine-to-routine
    dependencies in pg_depend. Tokens are conservative: overloads or
    ambiguous unqualified names can create a false-positive, which must be
    reviewed, not silently ignored.
  */
  SELECT DISTINCT
    t.caller_oid,
    callee.oid AS callee_oid
  FROM routine_call_tokens t
  JOIN routines callee ON callee.routine_name = t.callee_name
  WHERE callee.oid <> t.caller_oid
),
active_cron_roots AS MATERIALIZED (
  SELECT DISTINCT
    j.jobid,
    r.oid AS routine_oid
  FROM cron.job j
  JOIN routines r
    ON lower(j.command) ~ (
      '\m' || r.routine_name || '\M'
    )
  WHERE j.active
),
cron_reachable(jobid, routine_oid) AS (
  SELECT jobid, routine_oid
  FROM active_cron_roots

  UNION

  SELECT
    cr.jobid,
    e.callee_oid
  FROM cron_reachable cr
  JOIN routine_edges e ON e.caller_oid = cr.routine_oid
),
hard_column_dependencies AS (
  SELECT count(*)::bigint AS n
  FROM target_column tc
  JOIN pg_catalog.pg_depend d
    ON d.refclassid = 'pg_class'::regclass
   AND d.refobjid = tc.relation_oid
   AND d.refobjsubid = tc.attnum
),
routine_legacy_refs AS (
  SELECT count(*)::bigint AS n
  FROM routines
  WHERE definition LIKE '%journal_type%'
),
view_legacy_refs AS (
  SELECT count(*)::bigint AS n
  FROM pg_catalog.pg_class c
  JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
  WHERE c.relkind IN ('v', 'm')
    AND n.nspname NOT IN (
      'pg_catalog',
      'information_schema',
      'pg_toast'
    )
    AND pg_catalog.pg_get_viewdef(c.oid, true) ILIKE '%journal_type%'
),
trigger_legacy_refs AS (
  SELECT count(*)::bigint AS n
  FROM pg_catalog.pg_trigger t
  JOIN pg_catalog.pg_proc p ON p.oid = t.tgfoid
  WHERE NOT t.tgisinternal
    AND (
      pg_catalog.pg_get_triggerdef(t.oid, true)
        ILIKE '%journal_type%'
      OR p.prosrc ILIKE '%journal_type%'
    )
),
catalog_expression_refs AS (
  SELECT count(*)::bigint AS n
  FROM (
    SELECT pg_catalog.pg_get_constraintdef(con.oid, true) AS definition
    FROM target_relation tr
    JOIN pg_catalog.pg_constraint con ON con.conrelid = tr.relation_oid

    UNION ALL

    SELECT pg_catalog.pg_get_indexdef(i.oid)
    FROM target_relation tr
    JOIN pg_catalog.pg_index x ON x.indrelid = tr.relation_oid
    JOIN pg_catalog.pg_class i ON i.oid = x.indexrelid

    UNION ALL

    SELECT concat_ws(
      ' ',
      pg_catalog.pg_get_expr(pol.polqual, pol.polrelid, true),
      pg_catalog.pg_get_expr(pol.polwithcheck, pol.polrelid, true)
    )
    FROM target_relation tr
    JOIN pg_catalog.pg_policy pol ON pol.polrelid = tr.relation_oid

    UNION ALL

    SELECT pg_catalog.pg_get_expr(ad.adbin, ad.adrelid, true)
    FROM target_relation tr
    JOIN pg_catalog.pg_attrdef ad ON ad.adrelid = tr.relation_oid
  ) expressions
  WHERE lower(coalesce(definition, '')) LIKE '%journal_type%'
),
registry_direct_refs AS (
  SELECT count(*)::bigint AS n
  FROM public.integrity_check_registry
  WHERE count_sql ILIKE '%journal_type%'
),
registry_view_names AS MATERIALIZED (
  SELECT DISTINCT
    r.check_id,
    lower(m.captured[1]) AS view_name
  FROM public.integrity_check_registry r
  CROSS JOIN LATERAL regexp_matches(
    r.count_sql,
    '\m(v_integrity_[a-zA-Z0-9_]+)\M',
    'g'
  ) AS m(captured)
  WHERE r.enabled
),
registry_missing_views AS (
  SELECT count(*)::bigint AS n
  FROM registry_view_names
  WHERE pg_catalog.to_regclass(
    pg_catalog.format('public.%I', view_name)
  ) IS NULL
),
registry_legacy_view_edges AS (
  SELECT count(*)::bigint AS n
  FROM registry_view_names rv
  JOIN pg_catalog.pg_class c ON c.relname = rv.view_name
  JOIN pg_catalog.pg_namespace n
    ON n.oid = c.relnamespace
   AND n.nspname = 'public'
  WHERE c.relkind IN ('v', 'm')
    AND pg_catalog.pg_get_viewdef(c.oid, true)
      ILIKE '%journal_type%'
),
cron_direct_refs AS (
  SELECT count(*)::bigint AS n
  FROM cron.job
  WHERE active
    AND command ILIKE '%journal_type%'
),
cron_transitive_refs AS (
  SELECT count(DISTINCT (cr.jobid, cr.routine_oid))::bigint AS n
  FROM cron_reachable cr
  JOIN routines r ON r.oid = cr.routine_oid
  WHERE r.definition LIKE '%journal_type%'
),
unapproved_direct_journal_inserts AS (
  /*
    public.insert_journal_with_everything_utc is the only public posting
    facade. It delegates persistence to private._journal_write_core. No other
    routine may write journal_entries or journal_lines directly.
  */
  SELECT count(*)::bigint AS n
  FROM routines r
  WHERE r.definition ~
    '\minsert[[:space:]]+into[[:space:]]+'
    '(public\.)?journal_(entries|lines)\M'
    AND (r.routine_schema, r.routine_name) <>
      ('private', '_journal_write_core')
),
unapproved_private_core_callers AS (
  SELECT count(*)::bigint AS n
  FROM routines r
  WHERE r.definition LIKE '%_journal_write_core%'
    AND (r.routine_schema, r.routine_name) NOT IN (
      ('private', '_journal_write_core'),
      ('public', 'insert_journal_with_everything_utc')
    )
),
alternate_system_writer_objects AS (
  SELECT count(*)::bigint AS n
  FROM routines r
  WHERE r.routine_schema = 'public'
    AND r.routine_name = 'insert_journal_system'
),
alternate_system_writer_callers AS (
  SELECT count(*)::bigint AS n
  FROM routines r
  WHERE r.definition LIKE '%insert_journal_system%'
    AND NOT (
      r.routine_schema = 'public'
      AND r.routine_name = 'insert_journal_system'
    )
),
direct_table_dml_privileges AS (
  SELECT count(*)::bigint AS n
  FROM (
    VALUES
      ('public', 'journal_entries', 'INSERT'),
      ('public', 'journal_entries', 'UPDATE'),
      ('public', 'journal_entries', 'DELETE'),
      ('public', 'journal_lines', 'INSERT'),
      ('public', 'journal_lines', 'UPDATE'),
      ('public', 'journal_lines', 'DELETE'),
      ('anon', 'journal_entries', 'INSERT'),
      ('anon', 'journal_entries', 'UPDATE'),
      ('anon', 'journal_entries', 'DELETE'),
      ('anon', 'journal_lines', 'INSERT'),
      ('anon', 'journal_lines', 'UPDATE'),
      ('anon', 'journal_lines', 'DELETE'),
      ('authenticated', 'journal_entries', 'INSERT'),
      ('authenticated', 'journal_entries', 'UPDATE'),
      ('authenticated', 'journal_entries', 'DELETE'),
      ('authenticated', 'journal_lines', 'INSERT'),
      ('authenticated', 'journal_lines', 'UPDATE'),
      ('authenticated', 'journal_lines', 'DELETE')
  ) AS x(role_name, table_name, privilege_name)
  WHERE pg_catalog.has_table_privilege(
    role_name,
    pg_catalog.format('public.%I', table_name),
    privilege_name
  )
),
writer_contract AS MATERIALIZED (
  SELECT
    p.oid,
    p.prosecdef,
    p.proconfig
  FROM pg_catalog.pg_proc p
  JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public'
    AND p.proname = 'insert_journal_with_everything_utc'
),
writer_count AS (
  SELECT count(*)::bigint AS n
  FROM writer_contract
),
writer_public_or_anon_execute AS (
  SELECT count(*)::bigint AS n
  FROM writer_contract w
  WHERE pg_catalog.has_function_privilege('public', w.oid, 'EXECUTE')
     OR pg_catalog.has_function_privilege('anon', w.oid, 'EXECUTE')
),
writer_unhardened_search_path AS (
  SELECT count(*)::bigint AS n
  FROM writer_contract
  WHERE NOT (
    proconfig IS NOT NULL
    AND 'search_path=pg_catalog' = ANY (proconfig)
  )
),
active_missing_detail AS (
  SELECT count(*)::bigint AS n
  FROM public.journal_entries
  WHERE NOT is_deleted
    AND journal_detail_type IS NULL
),
active_unknown_detail AS (
  SELECT count(*)::bigint AS n
  FROM public.journal_entries je
  LEFT JOIN public.journal_detail_types jdt
    ON jdt.kind = je.journal_detail_type
  WHERE NOT je.is_deleted
    AND je.journal_detail_type IS NOT NULL
    AND (
      jdt.kind IS NULL
      OR NOT jdt.is_active
    )
),
active_event_catalog_mismatch AS (
  SELECT count(*)::bigint AS n
  FROM public.journal_entries je
  LEFT JOIN public.erp_event_catalog ec
    ON ec.erp_event_kind = je.erp_event_kind
  WHERE NOT je.is_deleted
    AND je.erp_event_kind IS NOT NULL
    AND (
      ec.erp_event_kind IS NULL
      OR NOT ec.is_active
      OR je.journal_detail_type IS DISTINCT FROM ec.journal_detail_type
    )
),
active_legacy_without_detail AS (
  SELECT count(*)::bigint AS n
  FROM public.journal_entries
  WHERE NOT is_deleted
    AND journal_type IS NOT NULL
    AND journal_detail_type IS NULL
),
active_legacy_values AS (
  SELECT count(*)::bigint AS n
  FROM public.journal_entries
  WHERE NOT is_deleted
    AND journal_type IS NOT NULL
),
inverse_event_column AS (
  SELECT count(*)::bigint AS n
  FROM pg_catalog.pg_attribute a
  JOIN pg_catalog.pg_class c ON c.oid = a.attrelid
  JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
  WHERE n.nspname = 'public'
    AND c.relname = 'journal_detail_types'
    AND a.attname = 'erp_event_kind'
    AND a.attnum > 0
    AND NOT a.attisdropped
),
usage_evidence AS (
  SELECT
    count(DISTINCT snapshot_date)::bigint AS snapshot_days,
    min(snapshot_date) AS first_snapshot,
    max(snapshot_date) AS last_snapshot
  FROM maintenance.usage_snapshot
),
dependency_evidence AS (
  SELECT
    count(*)::bigint AS n,
    max(captured_at) AS captured_at
  FROM maintenance.dependency_edge
),
app_rpc_evidence AS (
  SELECT
    count(*)::bigint AS n,
    max(pushed_at) AS pushed_at,
    count(DISTINCT source_ref)::bigint AS source_ref_count,
    coalesce(
      bool_and(source_ref ~ '^git:[0-9a-f]{40}$'),
      false
    ) AS clean_release_source
  FROM maintenance.app_rpc_usage
),
app_rpc_gap_evidence AS (
  SELECT
    count(*) FILTER (WHERE backend_missing)::bigint AS missing_count,
    count(*) FILTER (
      WHERE NOT backend_missing
        AND NOT authenticated_can_execute
    )::bigint AS inaccessible_count,
    count(*) FILTER (WHERE backend_overloaded)::bigint AS overloaded_count
  FROM maintenance.v_app_rpc_contract_gap
),
evidence_status AS (
  SELECT *
  FROM maintenance.v_erp_evidence_status
),
gates(gate_order, gate, observed, expected, passed, note) AS (
  SELECT
    10,
    'target_legacy_column_exists',
    count(*)::text,
    '1',
    count(*) = 1,
    'Pre-drop rehearsal expects exactly one live legacy column.'
  FROM target_column

  UNION ALL
  SELECT
    20,
    'hard_catalog_dependencies',
    n::text,
    '0',
    n = 0,
    'DROP RESTRICT must have no catalog-recorded dependent object.'
  FROM hard_column_dependencies

  UNION ALL
  SELECT
    30,
    'routine_legacy_refs',
    n::text,
    '0',
    n = 0,
    'PL/pgSQL soft references can fail only at runtime.'
  FROM routine_legacy_refs

  UNION ALL
  SELECT
    40,
    'view_legacy_refs',
    n::text,
    '0',
    n = 0,
    'Every reader/integrity view must use the canonical contract.'
  FROM view_legacy_refs

  UNION ALL
  SELECT
    50,
    'trigger_legacy_refs',
    n::text,
    '0',
    n = 0,
    'Includes trigger body and UPDATE OF hard bindings.'
  FROM trigger_legacy_refs

  UNION ALL
  SELECT
    60,
    'catalog_expression_refs',
    n::text,
    '0',
    n = 0,
    'Constraints, indexes, policies, and defaults must be clean.'
  FROM catalog_expression_refs

  UNION ALL
  SELECT
    70,
    'integrity_registry_direct_refs',
    n::text,
    '0',
    n = 0,
    'Dynamic count_sql is not protected by pg_depend.'
  FROM registry_direct_refs

  UNION ALL
  SELECT
    80,
    'integrity_registry_missing_views',
    n::text,
    '0',
    n = 0,
    'All enabled registry targets must resolve.'
  FROM registry_missing_views

  UNION ALL
  SELECT
    90,
    'integrity_registry_legacy_view_edges',
    n::text,
    '0',
    n = 0,
    'Registry must point to canonical replacement views first.'
  FROM registry_legacy_view_edges

  UNION ALL
  SELECT
    100,
    'cron_direct_legacy_refs',
    n::text,
    '0',
    n = 0,
    'No active cron command may name the legacy column.'
  FROM cron_direct_refs

  UNION ALL
  SELECT
    110,
    'cron_transitive_legacy_routine_edges',
    n::text,
    '0',
    n = 0,
    'Conservative recursive routine graph; review false positives.'
  FROM cron_transitive_refs

  UNION ALL
  SELECT
    120,
    'unapproved_direct_journal_insert_routines',
    n::text,
    '0',
    n = 0,
    'Only the facade -> private core path may create the aggregate.'
  FROM unapproved_direct_journal_inserts

  UNION ALL
  SELECT
    130,
    'unapproved_private_core_callers',
    n::text,
    '0',
    n = 0,
    'Only the one public facade may call the private persister.'
  FROM unapproved_private_core_callers

  UNION ALL
  SELECT
    135,
    'alternate_system_writer_objects',
    n::text,
    '0',
    n = 0,
    'Retire the parallel public writer contract after caller migration.'
  FROM alternate_system_writer_objects

  UNION ALL
  SELECT
    137,
    'alternate_system_writer_callers',
    n::text,
    '0',
    n = 0,
    'System workflows must use the canonical facade with trusted policy.'
  FROM alternate_system_writer_callers

  UNION ALL
  SELECT
    140,
    'client_role_direct_journal_dml_privileges',
    n::text,
    '0',
    n = 0,
    'public/anon/authenticated must not bypass the posting facade.'
  FROM direct_table_dml_privileges

  UNION ALL
  SELECT
    150,
    'canonical_public_writer_overloads',
    n::text,
    '1',
    n = 1,
    'One public posting contract prevents ambiguous PostgREST RPC calls.'
  FROM writer_count

  UNION ALL
  SELECT
    160,
    'canonical_writer_public_or_anon_execute',
    n::text,
    '0',
    n = 0,
    'Financial SECURITY DEFINER RPC must require an authenticated caller.'
  FROM writer_public_or_anon_execute

  UNION ALL
  SELECT
    170,
    'canonical_writer_unhardened_search_path',
    n::text,
    '0',
    n = 0,
    'SECURITY DEFINER code must qualify objects with pg_catalog-only path.'
  FROM writer_unhardened_search_path

  UNION ALL
  SELECT
    180,
    'active_missing_journal_detail_type',
    n::text,
    '0',
    n = 0,
    'Canonical business classification coverage must be 100%.'
  FROM active_missing_detail

  UNION ALL
  SELECT
    190,
    'active_unknown_or_inactive_detail_type',
    n::text,
    '0',
    n = 0,
    'Every stored detail must resolve to an active master row.'
  FROM active_unknown_detail

  UNION ALL
  SELECT
    200,
    'active_event_catalog_mismatch',
    n::text,
    '0',
    n = 0,
    'Event -> detail mapping is owned only by erp_event_catalog.'
  FROM active_event_catalog_mismatch

  UNION ALL
  SELECT
    210,
    'active_legacy_without_canonical_detail',
    n::text,
    '0',
    n = 0,
    'No legacy semantic evidence may be orphaned.'
  FROM active_legacy_without_detail

  UNION ALL
  SELECT
    220,
    'inverse_event_mapping_columns',
    n::text,
    '0',
    n = 0,
    'journal_detail_types must not duplicate event -> detail ownership.'
  FROM inverse_event_column

  UNION ALL
  SELECT
    230,
    'runtime_usage_distinct_snapshot_days',
    snapshot_days::text,
    '>=35',
    snapshot_days >= 35,
    'Observation must include at least one month-end cycle.'
  FROM usage_evidence

  UNION ALL
  SELECT
    240,
    'runtime_usage_snapshot_freshness_days',
    coalesce((current_date - last_snapshot)::text, 'missing'),
    '<=2',
    last_snapshot IS NOT NULL
      AND current_date - last_snapshot <= 2,
    'A stale runtime-zero observation is not evidence.'
  FROM usage_evidence

  UNION ALL
  SELECT
    250,
    'static_dependency_edges_collected',
    n::text,
    '>0 and <=2 days old',
    n > 0
      AND captured_at >= pg_catalog.now() - interval '2 days',
    'An empty or stale catalog/trigger/Cron graph is a failing gate.'
  FROM dependency_evidence

  UNION ALL
  SELECT
    260,
    'app_rpc_inventory_collected',
    n::text,
    '>0 and <=7 days old',
    n > 0
      AND pushed_at >= pg_catalog.now() - interval '7 days',
    'CI must publish the released-app RPC inventory.'
  FROM app_rpc_evidence

  UNION ALL
  SELECT
    270,
    'app_rpc_inventory_exact_clean_release',
    source_ref_count::text || ' source(s), clean=' ||
      clean_release_source::text,
    '1 source, clean=true',
    source_ref_count = 1
      AND clean_release_source,
    'dirty:* Preview evidence cannot authorize a production contract drop.'
  FROM app_rpc_evidence

  UNION ALL
  SELECT
    280,
    'app_rpc_missing_or_inaccessible_backend_contracts',
    missing_count::text || ' missing, ' ||
      inaccessible_count::text || ' inaccessible',
    '0 missing, 0 inaccessible',
    missing_count = 0
      AND inaccessible_count = 0,
    'Every released RPC must resolve and be executable by authenticated.'
  FROM app_rpc_gap_evidence

  UNION ALL
  SELECT
    290,
    'erp_destructive_change_evidence_ready',
    destructive_change_evidence_ready::text,
    'true',
    destructive_change_evidence_ready,
    'SSOT summary requires runtime, dependency, and released-app gates.'
  FROM evidence_status

  UNION ALL
  SELECT
    295,
    'info_app_rpc_overloads',
    overloaded_count::text,
    'informational',
    true,
    'Review PostgREST overloads; intentional compatibility wrappers may remain.'
  FROM app_rpc_gap_evidence

  UNION ALL
  SELECT
    900,
    'info_active_legacy_values',
    n::text,
    'informational',
    true,
    'Do not NULL-backfill history merely to make DROP look clean.'
  FROM active_legacy_values
)
SELECT
  gate,
  observed,
  expected,
  passed,
  note
FROM gates
ORDER BY gate_order;
