/*
  Storebase ERP journal SSOT migration — Release 0 operations

  Project: atkekzwgukdvucqntryo
  Live runner inspected: 2026-07-23

  Safety:
    - Sections A and B are read-only.
    - Section C changes registry flags only inside a transaction that always
      ends with ROLLBACK.
    - Sections D and E are commented operator actions. Review and execute one
      block deliberately; never run this file blindly as an all-in-one script.
    - No section changes journal_entries, journal_lines, or subsidiary ledgers.

  Runner facts:
    fn_integrity_run(false) executes enabled checks for real-company mode.
    fn_integrity_run(true) executes enabled checks for test-company mode.
    count_sql is executed with EXECUTE ... USING p_test_mode, so $1 is boolean.
    count_sql failure is returned as broken_count = -1.
    fn_integrity_journal_check_run() calls fn_integrity_run(false) and writes
    results to integrity_journal_check_log.
*/

/* -------------------------------------------------------------------------
   A. Post-install structural verification — READ ONLY
   ------------------------------------------------------------------------- */

WITH expected(check_id) AS (
  VALUES
    ('migration:event_catalog_missing'),
    ('migration:event_catalog_inactive'),
    ('migration:event_detail_mismatch'),
    ('migration:detail_metadata_invalid'),
    ('migration:duplicate_event_mapping'),
    ('migration:legacy_journal_type_rows'),
    ('migration:direct_journal_writers'),
    ('migration:core_bypass_callers'),
    ('migration:journal_type_function_dependencies'),
    ('migration:journal_type_column_dependencies'),
    ('migration:unsafe_core_execute'),
    ('migration:journal_table_direct_dml')
),
actual AS (
  SELECT check_id, severity, enabled, is_baseline, count_sql
  FROM public.integrity_check_registry
  WHERE check_id LIKE 'migration:%'
)
SELECT
  CASE
    WHEN (SELECT count(*) FROM expected) <> 12
      THEN 'FAIL: expected manifest is not 12'
    WHEN EXISTS (
      SELECT check_id FROM expected
      EXCEPT
      SELECT check_id FROM actual
    )
      THEN 'FAIL: expected check is missing'
    WHEN EXISTS (
      SELECT check_id FROM actual
      EXCEPT
      SELECT check_id FROM expected
    )
      THEN 'FAIL: unexpected migration check exists'
    WHEN EXISTS (
      SELECT 1 FROM actual
      WHERE enabled
         OR NOT is_baseline
         OR severity NOT IN ('high', 'medium', 'low')
         OR NULLIF(btrim(count_sql), '') IS NULL
    )
      THEN 'FAIL: disabled/baseline/severity/count_sql contract mismatch'
    ELSE 'PASS: 12 checks installed disabled and baseline-safe'
  END AS release0_registry_structure;

SELECT
  check_id,
  category,
  severity,
  enabled,
  is_baseline,
  sort_order,
  note
FROM public.integrity_check_registry
WHERE check_id LIKE 'migration:%'
ORDER BY sort_order, check_id;

-- The live constraint currently permits only high, medium, and low.
SELECT
  c.conname,
  pg_get_constraintdef(c.oid, true) AS definition
FROM pg_constraint c
WHERE c.conrelid = 'public.integrity_check_registry'::regclass
ORDER BY c.conname;

-- Registry writes have no row trigger side effects.
SELECT
  t.tgname,
  pg_get_triggerdef(t.oid, true) AS definition
FROM pg_trigger t
WHERE t.tgrelid = 'public.integrity_check_registry'::regclass
  AND NOT t.tgisinternal
ORDER BY t.tgname;

/* -------------------------------------------------------------------------
   B. Runner and cron contract — READ ONLY
   ------------------------------------------------------------------------- */

SELECT
  p.oid::regprocedure AS signature,
  p.prosecdef AS security_definer,
  p.provolatile,
  p.proconfig,
  pg_get_function_result(p.oid) AS result_type
FROM pg_proc p
WHERE p.oid IN (
  'public.fn_integrity_run(boolean)'::regprocedure,
  'public.fn_integrity_journal_check_run()'::regprocedure
)
ORDER BY p.oid::regprocedure::text;

SELECT
  jobid,
  jobname,
  schedule,
  command,
  active
FROM cron.job
WHERE jobname IN (
  'integrity-journal-daily',
  'erp-recon-daily',
  'security-drift-weekly',
  'maintenance_sync_registry'
)
ORDER BY jobid;

/* -------------------------------------------------------------------------
   C. Execute all 12 definitions without persisting enabled=true

   Expected:
     - exactly 12 rows in each result set;
     - no broken_count = -1;
     - real-company expected-zero checks are zero;
     - known baseline checks match the approved baseline;
     - ROLLBACK restores every check to enabled=false.
   ------------------------------------------------------------------------- */

BEGIN;

UPDATE public.integrity_check_registry
SET enabled = true
WHERE check_id LIKE 'migration:%';

SELECT *
FROM public.fn_integrity_run(false)
WHERE check_id LIKE 'migration:%'
ORDER BY check_id;

SELECT *
FROM public.fn_integrity_run(true)
WHERE check_id LIKE 'migration:%'
ORDER BY check_id;

ROLLBACK;

-- Prove that the dry run did not persist activation.
SELECT
  count(*) AS installed,
  count(*) FILTER (WHERE enabled) AS still_enabled
FROM public.integrity_check_registry
WHERE check_id LIKE 'migration:%';

/* -------------------------------------------------------------------------
   D. First activation wave — OPERATOR ACTION, COMMENTED

   fn_integrity_journal_check_run() ignores is_baseline when deciding whether a
   non-zero result is displayed as a violation. Only production-mode checks
   whose approved baseline is zero belong in this wave.

   Execute after Section C passes and after explicit production approval.
   ------------------------------------------------------------------------- */

/*
BEGIN;

UPDATE public.integrity_check_registry
SET
  enabled = true,
  is_baseline = false
WHERE check_id IN (
  'migration:event_catalog_missing',
  'migration:event_catalog_inactive',
  'migration:event_detail_mismatch',
  'migration:detail_metadata_invalid'
);

-- Must return four rows, all broken_count = 0.
SELECT *
FROM public.fn_integrity_run(false)
WHERE check_id IN (
  'migration:event_catalog_missing',
  'migration:event_catalog_inactive',
  'migration:event_detail_mismatch',
  'migration:detail_metadata_invalid'
)
ORDER BY check_id;

COMMIT;
*/

-- Keep these non-zero-baseline checks disabled until they reach zero or a
-- separately reviewed baseline-aware trend runner exists:
--
--   migration:duplicate_event_mapping
--   migration:legacy_journal_type_rows
--   migration:direct_journal_writers
--   migration:core_bypass_callers
--   migration:journal_type_function_dependencies
--   migration:journal_type_column_dependencies
--   migration:unsafe_core_execute
--   migration:journal_table_direct_dml

/* -------------------------------------------------------------------------
   E. Disable or remove Release 0 checks — OPERATOR ACTION, COMMENTED
   ------------------------------------------------------------------------- */

-- Immediate, non-destructive rollback: stop runner/cron execution but keep
-- definitions for diagnosis.
/*
UPDATE public.integrity_check_registry
SET enabled = false
WHERE check_id LIKE 'migration:%';
*/

-- Full registry rollback. Use only if Release 0 definitions must be removed.
-- Exact IDs avoid deleting future checks that happen to share a prefix.
/*
BEGIN;

DELETE FROM public.integrity_check_registry
WHERE check_id IN (
  'migration:event_catalog_missing',
  'migration:event_catalog_inactive',
  'migration:event_detail_mismatch',
  'migration:detail_metadata_invalid',
  'migration:duplicate_event_mapping',
  'migration:legacy_journal_type_rows',
  'migration:direct_journal_writers',
  'migration:core_bypass_callers',
  'migration:journal_type_function_dependencies',
  'migration:journal_type_column_dependencies',
  'migration:unsafe_core_execute',
  'migration:journal_table_direct_dml'
);

COMMIT;
*/

/* -------------------------------------------------------------------------
   F. Read latest persisted cron results — READ ONLY
   ------------------------------------------------------------------------- */

SELECT DISTINCT ON (l.check_id)
  l.check_id,
  l.checked_at,
  l.violation_count,
  CASE
    WHEN l.violation_count = 0 THEN 'OK'
    WHEN l.violation_count = -1 THEN 'CHECK_ERROR'
    ELSE 'VIOLATION'
  END AS status,
  l.sample_detail,
  l.notes
FROM public.integrity_journal_check_log l
WHERE l.check_id LIKE 'migration:%'
ORDER BY l.check_id, l.checked_at DESC;

