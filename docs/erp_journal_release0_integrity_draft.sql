/*
  DRAFT — DO NOT APPLY WITHOUT REVIEW

  Release 0 observability checks for the Storebase ERP journal SSOT migration.
  All checks are installed disabled and as baseline checks.

  Workflow:
    1. Execute each count_sql manually in real/test mode.
    2. Review the expected baseline documented in the runbook.
    3. Apply this registry migration.
    4. Enable checks individually.
    5. Convert is_baseline to false only after the corresponding legacy state
       has reached zero.

  This registry is a detective control. It does not replace transactional
  validation in the canonical journal writer, constraints, or triggers.

  Live-schema compatibility note (verified 2026-07-23):
    integrity_check_registry_severity_check currently accepts only
    high | medium | low. Writer-boundary findings therefore use high; do not
    change them to critical unless the registry constraint is expanded in a
    separate reviewed migration.

    fn_integrity_journal_check_run() does not use is_baseline to suppress an
    alert. It runs fn_integrity_run(false), logs every enabled non-zero count,
    and reports count_sql errors as -1/CHECK_ERROR. Therefore checks with a
    known non-zero baseline must remain disabled until either they reach zero
    or a separate baseline-aware trend runner is reviewed and deployed.
*/

BEGIN;

-- Fail closed. Release 0 must never overwrite an existing registry definition.
-- The preflight confirmed that this reserved namespace is currently unused.
DO $guard$
BEGIN
  IF EXISTS (
    SELECT 1
    FROM public.integrity_check_registry
    WHERE check_id LIKE 'migration:%'
  ) THEN
    RAISE EXCEPTION
      'RELEASE0_REGISTRY_CONFLICT: migration: check_id already exists; inspect before applying';
  END IF;
END;
$guard$;

INSERT INTO public.integrity_check_registry (
  check_id,
  category,
  korean_label,
  severity,
  count_sql,
  enabled,
  is_baseline,
  sort_order,
  note
)
VALUES
(
  'migration:event_catalog_missing',
  'migration',
  '활성 전표의 ERP 이벤트가 이벤트 카탈로그에 없음',
  'high',
  $check$
    SELECT count(*)::bigint
    FROM public.journal_entries je
    JOIN public.companies c
      ON c.company_id = je.company_id
     AND c.is_test = $1
    LEFT JOIN public.erp_event_catalog ec
      ON ec.erp_event_kind = je.erp_event_kind
    WHERE je.is_deleted = false
      AND je.erp_event_kind IS NOT NULL
      AND ec.erp_event_kind IS NULL
  $check$,
  false,
  true,
  1,
  'Expected baseline 0. System events must never be accepted without a catalog row.'
),
(
  'migration:event_catalog_inactive',
  'migration',
  '활성 전표가 비활성 ERP 이벤트를 사용함',
  'high',
  $check$
    SELECT count(*)::bigint
    FROM public.journal_entries je
    JOIN public.companies c
      ON c.company_id = je.company_id
     AND c.is_test = $1
    JOIN public.erp_event_catalog ec
      ON ec.erp_event_kind = je.erp_event_kind
    WHERE je.is_deleted = false
      AND ec.is_active = false
  $check$,
  false,
  true,
  2,
  'Expected baseline 0. An inactive event cannot create or classify an active journal.'
),
(
  'migration:event_detail_mismatch',
  'migration',
  '전표 분류 스냅샷과 ERP 이벤트 카탈로그가 불일치',
  'high',
  $check$
    SELECT count(*)::bigint
    FROM public.journal_entries je
    JOIN public.companies c
      ON c.company_id = je.company_id
     AND c.is_test = $1
    JOIN public.erp_event_catalog ec
      ON ec.erp_event_kind = je.erp_event_kind
    WHERE je.is_deleted = false
      AND je.journal_detail_type IS DISTINCT FROM ec.journal_detail_type
  $check$,
  false,
  true,
  3,
  'All-company baseline is 3; real-company mode is 0 and test-company mode is 3. Investigate deliberately; do not silently backfill.'
),
(
  'migration:detail_metadata_invalid',
  'migration',
  '활성 전표의 journal_detail_type 메타데이터가 없거나 비활성',
  'high',
  $check$
    SELECT count(*)::bigint
    FROM public.journal_entries je
    JOIN public.companies c
      ON c.company_id = je.company_id
     AND c.is_test = $1
    LEFT JOIN public.journal_detail_types jdt
      ON jdt.kind = je.journal_detail_type
    WHERE je.is_deleted = false
      AND (
        je.journal_detail_type IS NULL
        OR jdt.kind IS NULL
        OR jdt.is_active = false
      )
  $check$,
  false,
  true,
  4,
  'Expected baseline 0. The stored classification snapshot must resolve to active metadata.'
),
(
  'migration:duplicate_event_mapping',
  'migration',
  'journal_detail_types에 중복 ERP 이벤트 매핑이 남아 있음',
  'medium',
  $check$
    SELECT count(*)::bigint
    FROM public.journal_detail_types
    WHERE erp_event_kind IS NOT NULL
  $check$,
  false,
  true,
  5,
  'Observed baseline is 2. erp_event_catalog is the intended mapping SSOT.'
),
(
  'migration:legacy_journal_type_rows',
  'migration',
  '활성 전표에 legacy journal_type 값이 남아 있음',
  'medium',
  $check$
    SELECT count(*)::bigint
    FROM public.journal_entries je
    JOIN public.companies c
      ON c.company_id = je.company_id
     AND c.is_test = $1
    WHERE je.is_deleted = false
      AND je.journal_type IS NOT NULL
  $check$,
  false,
  true,
  6,
  'All-company baseline is 131: real-company mode 116 and test-company mode 15. Historical values are evidence, not a zero gate. Require canonical interpretation coverage, new legacy writes zero, and all code/runtime references zero before DROP COLUMN.'
),
(
  'migration:direct_journal_writers',
  'migration',
  '승인된 core 외 journal_entries 또는 journal_lines 직접 writer 존재',
  'high',
  $check$
    WITH functions AS (
      SELECT
        n.nspname AS schema_name,
        p.proname AS function_name,
        regexp_replace(
          regexp_replace(pg_get_functiondef(p.oid), '/\*.*?\*/', '', 'gs'),
          '--[^\n]*',
          '',
          'g'
        ) AS body
      FROM pg_proc p
      JOIN pg_namespace n ON n.oid = p.pronamespace
      WHERE p.prokind = 'f'
        AND n.nspname IN ('public', 'private')
    )
    SELECT count(*)::bigint
    FROM functions
    WHERE NOT (
      schema_name = 'private'
      AND function_name = '_journal_write_core'
    )
      AND (
        body ILIKE '%insert into journal_entries%'
        OR body ILIKE '%insert into journal_lines%'
      )
  $check$,
  false,
  true,
  7,
  'Observed baseline is 6 direct writer functions outside the approved core.'
),
(
  'migration:core_bypass_callers',
  'migration',
  'canonical writer 외 함수가 _journal_write_core를 직접 호출함',
  'high',
  $check$
    WITH functions AS (
      SELECT
        n.nspname AS schema_name,
        p.proname AS function_name,
        regexp_replace(
          regexp_replace(pg_get_functiondef(p.oid), '/\*.*?\*/', '', 'gs'),
          '--[^\n]*',
          '',
          'g'
        ) AS body
      FROM pg_proc p
      JOIN pg_namespace n ON n.oid = p.pronamespace
      WHERE p.prokind = 'f'
        AND n.nspname IN ('public', 'private')
    )
    SELECT count(*)::bigint
    FROM functions
    WHERE body ILIKE '%_journal_write_core(%'
      AND NOT (
        schema_name = 'private'
        AND function_name = '_journal_write_core'
      )
      AND NOT (
        schema_name = 'public'
        AND function_name = 'insert_journal_with_everything_utc'
      )
  $check$,
  false,
  true,
  8,
  'Observed baseline is 4: opening, system writer, and two salary paths.'
),
(
  'migration:journal_type_function_dependencies',
  'migration',
  '함수 본문에 legacy journal_type 의존성이 남아 있음',
  'high',
  $check$
    WITH functions AS (
      SELECT regexp_replace(
        regexp_replace(pg_get_functiondef(p.oid), '/\*.*?\*/', '', 'gs'),
        '--[^\n]*',
        '',
        'g'
      ) AS body
      FROM pg_proc p
      JOIN pg_namespace n ON n.oid = p.pronamespace
      WHERE p.prokind = 'f'
        AND n.nspname IN ('public', 'private')
    )
    SELECT count(*)::bigint
    FROM functions
    WHERE body ILIKE '%journal_type%'
  $check$,
  false,
  true,
  9,
  'Observed baseline is 25. Must be zero before the physical column is removed.'
),
(
  'migration:journal_type_column_dependencies',
  'migration',
  'journal_type 컬럼에 묶인 view/trigger 등 카탈로그 의존성이 남아 있음',
  'high',
  $check$
    WITH target AS (
      SELECT c.oid AS relation_id, a.attnum
      FROM pg_class c
      JOIN pg_namespace n ON n.oid = c.relnamespace
      JOIN pg_attribute a ON a.attrelid = c.oid
      WHERE n.nspname = 'public'
        AND c.relname = 'journal_entries'
        AND a.attname = 'journal_type'
        AND NOT a.attisdropped
    )
    SELECT count(*)::bigint
    FROM pg_depend d
    JOIN target t
      ON d.refobjid = t.relation_id
     AND d.refobjsubid = t.attnum
  $check$,
  false,
  true,
  10,
  'Observed baseline is 7: five views and two triggers.'
),
(
  'migration:unsafe_core_execute',
  'migration',
  '_journal_write_core가 비소유 운영 역할에 실행 가능',
  'high',
  $check$
    WITH roles(role_name) AS (
      VALUES ('public'), ('anon'), ('authenticated'), ('service_role')
    ),
    target AS (
      SELECT p.oid
      FROM pg_proc p
      JOIN pg_namespace n ON n.oid = p.pronamespace
      WHERE n.nspname = 'private'
        AND p.proname = '_journal_write_core'
    )
    SELECT count(*)::bigint
    FROM roles r
    CROSS JOIN target t
    WHERE has_function_privilege(r.role_name, t.oid, 'EXECUTE')
  $check$,
  false,
  true,
  11,
  'Observed baseline is 4 effective role grants. Final target is zero for these roles.'
),
(
  'migration:journal_table_direct_dml',
  'migration',
  '운영 역할이 journal fact 테이블에 직접 DML 가능',
  'high',
  $check$
    WITH roles(role_name) AS (
      VALUES ('public'), ('anon'), ('authenticated'), ('service_role')
    ),
    tables(table_name) AS (
      VALUES ('public.journal_entries'), ('public.journal_lines')
    )
    SELECT count(*)::bigint
    FROM roles r
    CROSS JOIN tables t
    WHERE has_table_privilege(r.role_name, t.table_name, 'INSERT')
       OR has_table_privilege(r.role_name, t.table_name, 'UPDATE')
       OR has_table_privilege(r.role_name, t.table_name, 'DELETE')
  $check$,
  false,
  true,
  12,
  'Review service-role use before revocation. Final target is zero for operational roles.'
);

COMMIT;

/*
  Review-only rollback:

  DELETE FROM public.integrity_check_registry
  WHERE check_id LIKE 'migration:%';
*/
