/*
  Storebase integrity registry execution smoke — READ ONLY

  Run after:
    1. schema baseline,
    2. reference seed,
    3. every referenced table/view/function.

  The reference seed installs all checks disabled. This smoke executes each
  count_sql directly for real-company and test-company modes while the
  transaction is READ ONLY. It never calls the logging cron wrapper.
*/

BEGIN TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL lock_timeout = '3s';
SET LOCAL statement_timeout = '5min';
SET LOCAL search_path = pg_catalog, public;

DO $smoke$
DECLARE
  r record;
  v_count bigint;
  v_definition_hash text;
  v_execution_count integer := 0;
  v_nonzero_count integer := 0;
BEGIN
  SELECT md5(string_agg(
    md5((
      to_jsonb(t) - ARRAY['created_at', 'enabled']
    )::text),
    E'\n' ORDER BY check_id
  ))
  INTO v_definition_hash
  FROM public.integrity_check_registry t;

  IF (SELECT count(*) FROM public.integrity_check_registry) <> 41
     OR v_definition_hash <> '2f0b008e0d7b40900a5a0e67d5cab9b9' THEN
    RAISE EXCEPTION
      'ERP_REGISTRY_SMOKE_DEFINITION_DRIFT: count %, hash %',
      (SELECT count(*) FROM public.integrity_check_registry),
      v_definition_hash;
  END IF;

  IF EXISTS (
    SELECT 1
    FROM public.integrity_check_registry
    WHERE enabled
  ) THEN
    RAISE EXCEPTION
      'ERP_REGISTRY_SMOKE_PRECONDITION: checks must remain disabled';
  END IF;

  FOR r IN
    SELECT check_id, count_sql
    FROM public.integrity_check_registry
    ORDER BY check_id
  LOOP
    IF ltrim(r.count_sql) !~* '^(select|with)\M'
       OR r.count_sql ~* '\m(insert|update|delete|merge|alter|drop|create|truncate|grant|revoke|call|copy)\M'
       OR r.count_sql ~ ';' THEN
      RAISE EXCEPTION
        'ERP_REGISTRY_SMOKE_GUARD_FAILED [%]: %',
        r.check_id,
        'count_sql is not a single SELECT/WITH statement';
    END IF;

    BEGIN
      EXECUTE r.count_sql INTO STRICT v_count USING false;
      v_execution_count := v_execution_count + 1;
      v_nonzero_count :=
        v_nonzero_count + CASE WHEN v_count <> 0 THEN 1 ELSE 0 END;
      RAISE NOTICE
        'ERP_REGISTRY_SMOKE_RESULT|%|real|%',
        r.check_id,
        v_count;
    EXCEPTION
      WHEN OTHERS THEN
        RAISE EXCEPTION
          'ERP_REGISTRY_SMOKE_FAILED [%|real] SQLSTATE=%: %',
          r.check_id,
          SQLSTATE,
          left(SQLERRM, 500);
    END;

    BEGIN
      EXECUTE r.count_sql INTO STRICT v_count USING true;
      v_execution_count := v_execution_count + 1;
      v_nonzero_count :=
        v_nonzero_count + CASE WHEN v_count <> 0 THEN 1 ELSE 0 END;
      RAISE NOTICE
        'ERP_REGISTRY_SMOKE_RESULT|%|test|%',
        r.check_id,
        v_count;
    EXCEPTION
      WHEN OTHERS THEN
        RAISE EXCEPTION
          'ERP_REGISTRY_SMOKE_FAILED [%|test] SQLSTATE=%: %',
          r.check_id,
          SQLSTATE,
          left(SQLERRM, 500);
    END;
  END LOOP;

  IF v_execution_count <> 82 THEN
    RAISE EXCEPTION
      'ERP_REGISTRY_SMOKE_COUNT_FAILED: executions %',
      v_execution_count;
  END IF;

  RAISE NOTICE
    'ERP_REGISTRY_SMOKE_OK: executions %, nonzero results %',
    v_execution_count,
    v_nonzero_count;
END;
$smoke$;

SELECT
  82 AS executions,
  82 AS successful_executions,
  0 AS failed_executions,
  41 AS check_count;

ROLLBACK;
