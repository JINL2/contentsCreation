/*
  DRAFT — DO NOT APPLY WITHOUT REVIEW

  Storebase ERP journal migration
  Release 2A: additive company-scoped fiscal-period lookup and resolver

  This migration is deliberately additive:
    - it does not alter the live canonical writer or mirror;
    - it does not update journal_entries or fiscal periods;
    - it does not repair historical period assignments;
    - it does not change grants on existing functions or tables.

  The caller must pass an already-decided accounting DATE. Converting a
  timestamptz to the accounting date is a separate policy responsibility.
*/

BEGIN;

-- Fail closed rather than replacing an object whose definition/owner may be
-- different from this reviewed migration.
DO $guard$
BEGIN
  IF EXISTS (
    SELECT 1
    FROM pg_catalog.pg_proc p
    JOIN pg_catalog.pg_namespace n
      ON n.oid = p.pronamespace
    WHERE n.nspname = 'private'
      AND p.proname IN (
        'lookup_company_period_v2',
        'resolve_company_period_v2'
      )
  ) THEN
    RAISE EXCEPTION
      'RELEASE2A_OBJECT_CONFLICT: reserved private period resolver name already exists';
  END IF;
END;
$guard$;

/*
  Diagnostic lookup.

  It returns exactly one row for every input and never hides an overlap with
  ORDER BY ... LIMIT 1. The period identifiers are returned only when exactly
  one candidate exists.
*/
CREATE FUNCTION private.lookup_company_period_v2(
  p_company_id uuid,
  p_accounting_date date
)
RETURNS TABLE (
  candidate_count bigint,
  period_id uuid,
  fiscal_year_id uuid,
  lookup_status text
)
LANGUAGE sql
STABLE
SECURITY INVOKER
SET search_path = pg_catalog
AS $function$
  WITH candidates AS (
    SELECT
      fp.period_id,
      fp.fiscal_year_id
    FROM public.fiscal_periods fp
    JOIN public.fiscal_years fy
      ON fy.fiscal_year_id = fp.fiscal_year_id
    WHERE fy.company_id = p_company_id
      AND fp.start_date <= p_accounting_date
      AND fp.end_date >= p_accounting_date
  ),
  summary AS (
    SELECT
      pg_catalog.count(*) AS candidate_count,
      pg_catalog.array_agg(
        c.period_id
        ORDER BY c.period_id
      ) AS period_ids,
      pg_catalog.array_agg(
        c.fiscal_year_id
        ORDER BY c.period_id
      ) AS fiscal_year_ids
    FROM candidates c
  )
  SELECT
    summary.candidate_count,
    CASE
      WHEN summary.candidate_count = 1
        THEN summary.period_ids[1]
      ELSE NULL
    END AS period_id,
    CASE
      WHEN summary.candidate_count = 1
        THEN summary.fiscal_year_ids[1]
      ELSE NULL
    END AS fiscal_year_id,
    CASE
      WHEN p_company_id IS NULL THEN 'company_required'
      WHEN p_accounting_date IS NULL THEN 'accounting_date_required'
      WHEN summary.candidate_count = 0 THEN 'period_not_found'
      WHEN summary.candidate_count > 1 THEN 'period_ambiguous'
      ELSE 'resolved'
    END AS lookup_status
  FROM summary
$function$;

COMMENT ON FUNCTION private.lookup_company_period_v2(uuid, date) IS
  'Release 2A owner-only diagnostic. Returns candidate cardinality for one company and accounting date.';

/*
  Fail-closed resolver for a future PostingCommand.

  Period lifecycle state is intentionally not checked here because the current
  fiscal_periods table has no agreed state SSOT. A later policy helper must
  combine this structural resolution with open/closed authorization.
*/
CREATE FUNCTION private.resolve_company_period_v2(
  p_company_id uuid,
  p_accounting_date date
)
RETURNS uuid
LANGUAGE plpgsql
STABLE
SECURITY INVOKER
SET search_path = pg_catalog
AS $function$
DECLARE
  v_candidate_count bigint;
  v_period_id uuid;
  v_lookup_status text;
BEGIN
  SELECT
    l.candidate_count,
    l.period_id,
    l.lookup_status
  INTO
    v_candidate_count,
    v_period_id,
    v_lookup_status
  FROM private.lookup_company_period_v2(
    p_company_id,
    p_accounting_date
  ) AS l;

  IF v_lookup_status <> 'resolved' THEN
    RAISE EXCEPTION USING
      ERRCODE = 'P0001',
      MESSAGE = pg_catalog.format(
        'POSTING_PERIOD_RESOLUTION_FAILED [%s]: company=%s date=%s candidates=%s',
        v_lookup_status,
        coalesce(p_company_id::text, '<null>'),
        coalesce(p_accounting_date::text, '<null>'),
        coalesce(v_candidate_count::text, '<null>')
      );
  END IF;

  RETURN v_period_id;
END;
$function$;

COMMENT ON FUNCTION private.resolve_company_period_v2(uuid, date) IS
  'Release 2A fail-closed structural period resolver. Requires exactly one date match owned by the company.';

-- Private building blocks are owner-only. Do not expose them as app RPCs.
REVOKE ALL ON FUNCTION private.lookup_company_period_v2(uuid, date)
  FROM PUBLIC;
REVOKE ALL ON FUNCTION private.lookup_company_period_v2(uuid, date)
  FROM anon;
REVOKE ALL ON FUNCTION private.lookup_company_period_v2(uuid, date)
  FROM authenticated;
REVOKE ALL ON FUNCTION private.lookup_company_period_v2(uuid, date)
  FROM service_role;

REVOKE ALL ON FUNCTION private.resolve_company_period_v2(uuid, date)
  FROM PUBLIC;
REVOKE ALL ON FUNCTION private.resolve_company_period_v2(uuid, date)
  FROM anon;
REVOKE ALL ON FUNCTION private.resolve_company_period_v2(uuid, date)
  FROM authenticated;
REVOKE ALL ON FUNCTION private.resolve_company_period_v2(uuid, date)
  FROM service_role;

COMMIT;

/*
  Exact rollback, only after verifying these definitions belong to Release 2A:

  BEGIN;
  DROP FUNCTION private.resolve_company_period_v2(uuid, date);
  DROP FUNCTION private.lookup_company_period_v2(uuid, date);
  COMMIT;
*/
