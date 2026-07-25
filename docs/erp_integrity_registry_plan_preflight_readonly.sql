/*
  Storebase integrity registry dependency plan-smoke — READ ONLY

  Purpose:
    - parse and plan every registered count_sql;
    - prove referenced tables/views/functions currently resolve;
    - avoid executing the potentially expensive count queries.

  This complements, but does not replace,
  erp_integrity_registry_smoke_readonly.sql, which executes every check on the
  isolated branch after the full schema and synthetic fixture are installed.
*/

BEGIN TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL lock_timeout = '3s';
SET LOCAL statement_timeout = '60s';
SET LOCAL search_path = pg_catalog, public;

DO $plan$
DECLARE
  r record;
  v_plan json;
  v_definition_hash text;
  v_planned_count integer := 0;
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
      'ERP_REGISTRY_PLAN_DEFINITION_DRIFT: count %, hash %',
      (SELECT count(*) FROM public.integrity_check_registry),
      v_definition_hash;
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
        'ERP_REGISTRY_PLAN_GUARD_FAILED [%]: %',
        r.check_id,
        'count_sql is not a single SELECT/WITH statement';
    END IF;

    BEGIN
      EXECUTE
        'EXPLAIN (FORMAT JSON, COSTS OFF) ' || r.count_sql
      INTO STRICT v_plan
      USING false;

      v_planned_count := v_planned_count + 1;
    EXCEPTION
      WHEN OTHERS THEN
        RAISE EXCEPTION
          'ERP_REGISTRY_PLAN_FAILED [%] SQLSTATE=%: %',
          r.check_id,
          SQLSTATE,
          left(SQLERRM, 500);
    END;
  END LOOP;

  IF v_planned_count <> 41 THEN
    RAISE EXCEPTION
      'ERP_REGISTRY_PLAN_COUNT_FAILED: planned %',
      v_planned_count;
  END IF;

  RAISE NOTICE
    'ERP_REGISTRY_PLAN_OK: planned %',
    v_planned_count;
END;
$plan$;

SELECT
  count(*) AS registry_checks,
  41 AS planned_checks,
  0 AS failed_checks
FROM public.integrity_check_registry;

ROLLBACK;
