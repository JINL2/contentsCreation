/*
  DRAFT — DO NOT APPLY TO PRODUCTION WITHOUT REVIEW

  Activates the exact 2026-07-24 Storebase integrity registry snapshot.

  Preconditions:
    - erp_reference_seed_draft.sql succeeded twice;
    - erp_integrity_registry_smoke_readonly.sql executed 82/82 without errors;
    - every non-zero real/test result has an approved baseline or correction;
    - cron remains disabled until this transaction and its verification pass.
*/

BEGIN;
SET LOCAL lock_timeout = '3s';
SET LOCAL statement_timeout = '30s';

LOCK TABLE public.integrity_check_registry
IN SHARE ROW EXCLUSIVE MODE;

DO $guard$
DECLARE
  v_count bigint;
  v_enabled_count bigint;
  v_definition_hash text;
BEGIN
  SELECT
    count(*),
    count(*) FILTER (WHERE enabled),
    md5(string_agg(
      md5((
        to_jsonb(t) - ARRAY['created_at', 'enabled']
      )::text),
      E'\n' ORDER BY check_id
    ))
  INTO v_count, v_enabled_count, v_definition_hash
  FROM public.integrity_check_registry t;

  IF v_count <> 41
     OR v_enabled_count <> 0
     OR v_definition_hash <> '2f0b008e0d7b40900a5a0e67d5cab9b9' THEN
    RAISE EXCEPTION
      'ERP_REGISTRY_ACTIVATION_PRECONDITION_FAILED: count %, enabled %, hash %',
      v_count,
      v_enabled_count,
      v_definition_hash;
  END IF;
END;
$guard$;

UPDATE public.integrity_check_registry
SET enabled = true
WHERE enabled = false;

DO $verify$
DECLARE
  v_count bigint;
  v_enabled_count bigint;
  v_final_hash text;
BEGIN
  SELECT
    count(*),
    count(*) FILTER (WHERE enabled),
    md5(string_agg(
      md5((to_jsonb(t) - 'created_at')::text),
      E'\n' ORDER BY check_id
    ))
  INTO v_count, v_enabled_count, v_final_hash
  FROM public.integrity_check_registry t;

  IF v_count <> 41
     OR v_enabled_count <> 41
     OR v_final_hash <> '7f7b51cb9e278199cf657b10663d06bc' THEN
    RAISE EXCEPTION
      'ERP_REGISTRY_ACTIVATION_DRIFT: count %, enabled %, hash %',
      v_count,
      v_enabled_count,
      v_final_hash;
  END IF;
END;
$verify$;

COMMIT;

