/*
  DRAFT — DO NOT APPLY WITHOUT REVIEW

  Storebase ERP journal migration
  Release 1: additive classification resolver + read-only shadow resolver

  This migration is deliberately additive:
    - it does not update journal_entries or journal_lines;
    - it does not replace public.fn_infer_journal_detail_type;
    - it does not replace/disable trg_journal_lines_fill_detail_type;
    - it does not alter insert_journal_with_everything_utc;
    - it does not drop journal_type or journal_detail_types.erp_event_kind.

  The new functions are private, SECURITY INVOKER, owner-only building blocks.
  They are not an app RPC surface. The canonical writer is not switched to them
  in this release.

  Apply only after:
    1. docs/erp_journal_release1_verification_readonly.sql pre-install checks;
    2. review of the exact live function/trigger definitions;
    3. Release 0 production-zero checks are healthy;
    4. rollback has been rehearsed in a non-production project.
*/

BEGIN;

-- Fail closed. Never replace an object that another migration or operator
-- already created under one of the reserved Release 1 names.
DO $guard$
BEGIN
  IF EXISTS (
    SELECT 1
    FROM pg_catalog.pg_proc p
    JOIN pg_catalog.pg_namespace n
      ON n.oid = p.pronamespace
    WHERE n.nspname = 'private'
      AND p.proname IN (
        'lookup_event_detail_v2',
        'resolve_event_detail_v2',
        'resolve_posting_detail_v2',
        'resolve_journal_detail_shadow_v2'
      )
  ) THEN
    RAISE EXCEPTION
      'RELEASE1_OBJECT_CONFLICT: reserved private resolver name already exists';
  END IF;
END;
$guard$;

/*
  Pure catalog lookup.

  This function does not throw for bad catalog state because shadow/reconciliation
  must report every bad row instead of aborting the whole scan.
*/
CREATE FUNCTION private.lookup_event_detail_v2(
  p_erp_event_kind text
)
RETURNS TABLE (
  mapped_detail_type text,
  lookup_status text
)
LANGUAGE sql
STABLE
SECURITY INVOKER
SET search_path = pg_catalog
AS $function$
  WITH input AS (
    SELECT nullif(pg_catalog.btrim(p_erp_event_kind), '') AS event_kind
  )
  SELECT
    ec.journal_detail_type AS mapped_detail_type,
    CASE
      WHEN input.event_kind IS NULL THEN 'event_not_supplied'
      WHEN ec.erp_event_kind IS NULL THEN 'event_unknown'
      WHEN ec.is_active = false THEN 'event_inactive'
      WHEN jdt.kind IS NULL THEN 'detail_missing'
      WHEN jdt.is_active = false THEN 'detail_inactive'
      ELSE 'resolved'
    END AS lookup_status
  FROM input
  LEFT JOIN public.erp_event_catalog ec
    ON ec.erp_event_kind = input.event_kind
  LEFT JOIN public.journal_detail_types jdt
    ON jdt.kind = ec.journal_detail_type
$function$;

COMMENT ON FUNCTION private.lookup_event_detail_v2(text) IS
  'Release 1 owner-only diagnostic lookup. erp_event_catalog is the event-to-detail SSOT.';

/*
  Fail-closed event resolver for a posting command.

  System/event postings must never silently degrade to "other".
*/
CREATE FUNCTION private.resolve_event_detail_v2(
  p_erp_event_kind text
)
RETURNS text
LANGUAGE plpgsql
STABLE
SECURITY INVOKER
SET search_path = pg_catalog
AS $function$
DECLARE
  v_mapped_detail_type text;
  v_lookup_status text;
BEGIN
  SELECT
    l.mapped_detail_type,
    l.lookup_status
  INTO
    v_mapped_detail_type,
    v_lookup_status
  FROM private.lookup_event_detail_v2(p_erp_event_kind) AS l;

  IF v_lookup_status <> 'resolved' THEN
    RAISE EXCEPTION USING
      ERRCODE = 'P0001',
      MESSAGE = pg_catalog.format(
        'ERP_EVENT_RESOLUTION_FAILED [%s]: %s',
        v_lookup_status,
        coalesce(p_erp_event_kind, '<null>')
      );
  END IF;

  RETURN v_mapped_detail_type;
END;
$function$;

COMMENT ON FUNCTION private.resolve_event_detail_v2(text) IS
  'Release 1 fail-closed event resolver. Unknown/inactive events and invalid target details are rejected.';

/*
  Classification precedence for a future canonical PostingCommand.

  Responsibility boundaries:
    - this helper resolves classification precedence only;
    - caller authorization decides whether manual detail is permitted;
    - line validation/inference supplies p_inferred_detail_type;
    - the persister stores the already-resolved result.

  Precedence:
    1. active ERP event mapping;
    2. active explicit manual detail;
    3. active line-shape inference;
    4. "other" for a non-null unregistered manual inference;
    5. reject a fully unresolved command.
*/
CREATE FUNCTION private.resolve_posting_detail_v2(
  p_erp_event_kind text,
  p_explicit_manual_detail_type text,
  p_inferred_detail_type text
)
RETURNS TABLE (
  resolved_detail_type text,
  resolution_source text
)
LANGUAGE plpgsql
STABLE
SECURITY INVOKER
SET search_path = pg_catalog
AS $function$
DECLARE
  v_event_kind text :=
    nullif(pg_catalog.btrim(p_erp_event_kind), '');
  v_manual_detail_type text :=
    nullif(pg_catalog.btrim(p_explicit_manual_detail_type), '');
  v_inferred_detail_type text :=
    nullif(pg_catalog.btrim(p_inferred_detail_type), '');
  v_event_detail_type text;
  v_other_is_active boolean;
BEGIN
  IF v_event_kind IS NOT NULL THEN
    v_event_detail_type :=
      private.resolve_event_detail_v2(v_event_kind);

    IF v_manual_detail_type IS NOT NULL
       AND v_manual_detail_type <> v_event_detail_type THEN
      RAISE EXCEPTION USING
        ERRCODE = 'P0001',
        MESSAGE = pg_catalog.format(
          'JOURNAL_DETAIL_CONFLICT: event %s resolves to %s, manual detail was %s',
          v_event_kind,
          v_event_detail_type,
          v_manual_detail_type
        );
    END IF;

    RETURN QUERY
    SELECT v_event_detail_type, 'event_catalog'::text;
    RETURN;
  END IF;

  IF v_manual_detail_type IS NOT NULL THEN
    IF NOT EXISTS (
      SELECT 1
      FROM public.journal_detail_types jdt
      WHERE jdt.kind = v_manual_detail_type
        AND jdt.is_active = true
    ) THEN
      RAISE EXCEPTION USING
        ERRCODE = 'P0001',
        MESSAGE = pg_catalog.format(
          'MANUAL_DETAIL_INVALID_OR_INACTIVE: %s',
          v_manual_detail_type
        );
    END IF;

    RETURN QUERY
    SELECT v_manual_detail_type, 'manual_explicit'::text;
    RETURN;
  END IF;

  IF v_inferred_detail_type IS NOT NULL THEN
    IF EXISTS (
      SELECT 1
      FROM public.journal_detail_types jdt
      WHERE jdt.kind = v_inferred_detail_type
        AND jdt.is_active = true
    ) THEN
      RETURN QUERY
      SELECT v_inferred_detail_type, 'line_inference'::text;
      RETURN;
    END IF;

    SELECT jdt.is_active
    INTO v_other_is_active
    FROM public.journal_detail_types jdt
    WHERE jdt.kind = 'other';

    IF v_other_is_active IS DISTINCT FROM true THEN
      RAISE EXCEPTION USING
        ERRCODE = 'P0001',
        MESSAGE = 'MANUAL_FALLBACK_UNAVAILABLE: active detail type other is required';
    END IF;

    RETURN QUERY
    SELECT 'other'::text, 'manual_fallback'::text;
    RETURN;
  END IF;

  RAISE EXCEPTION USING
    ERRCODE = 'P0001',
    MESSAGE = 'JOURNAL_DETAIL_UNRESOLVED: event, explicit detail, and inferred detail are all absent';
END;
$function$;

COMMENT ON FUNCTION private.resolve_posting_detail_v2(text, text, text) IS
  'Release 1 owner-only classification precedence helper. It does not authorize manual selection or infer lines itself.';

/*
  Read-only resolver for existing journal comparison.

  Important accounting rule:
    - event-bearing history is compared with the event catalog;
    - event-null history preserves a valid stored detail as legacy_snapshot;
    - line inference is diagnostic only for existing legacy snapshots.
*/
CREATE FUNCTION private.resolve_journal_detail_shadow_v2(
  p_journal_id uuid
)
RETURNS TABLE (
  journal_id uuid,
  is_test boolean,
  erp_event_kind text,
  stored_detail_type text,
  shadow_detail_type text,
  resolution_source text,
  raw_inferred_detail_type text,
  normalized_inferred_detail_type text,
  comparison_status text
)
LANGUAGE plpgsql
-- The live public.fn_infer_journal_detail_type(uuid) dependency is currently
-- declared VOLATILE. Match that contract until line inference is extracted
-- into a separately reviewed read-only helper.
VOLATILE
SECURITY INVOKER
SET search_path = pg_catalog
AS $function$
DECLARE
  v_company_is_test boolean;
  v_event_kind text;
  v_stored_detail_type text;
  v_stored_detail_is_active boolean;
  v_raw_inferred_detail_type text;
  v_normalized_inferred_detail_type text;
  v_mapped_detail_type text;
  v_event_lookup_status text;
BEGIN
  SELECT
    c.is_test,
    je.erp_event_kind,
    je.journal_detail_type,
    jdt.is_active
  INTO
    v_company_is_test,
    v_event_kind,
    v_stored_detail_type,
    v_stored_detail_is_active
  FROM public.journal_entries je
  JOIN public.companies c
    ON c.company_id = je.company_id
  LEFT JOIN public.journal_detail_types jdt
    ON jdt.kind = je.journal_detail_type
  WHERE je.journal_id = p_journal_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING
      ERRCODE = 'P0001',
      MESSAGE = pg_catalog.format(
        'JOURNAL_NOT_FOUND: %s',
        p_journal_id
      );
  END IF;

  v_raw_inferred_detail_type :=
    public.fn_infer_journal_detail_type(p_journal_id);

  IF v_raw_inferred_detail_type IS NULL THEN
    v_normalized_inferred_detail_type := NULL;
  ELSIF EXISTS (
    SELECT 1
    FROM public.journal_detail_types jdt
    WHERE jdt.kind = v_raw_inferred_detail_type
      AND jdt.is_active = true
  ) THEN
    v_normalized_inferred_detail_type :=
      v_raw_inferred_detail_type;
  ELSIF EXISTS (
    SELECT 1
    FROM public.journal_detail_types jdt
    WHERE jdt.kind = 'other'
      AND jdt.is_active = true
  ) THEN
    v_normalized_inferred_detail_type := 'other';
  ELSE
    v_normalized_inferred_detail_type := NULL;
  END IF;

  IF v_event_kind IS NOT NULL THEN
    SELECT
      l.mapped_detail_type,
      l.lookup_status
    INTO
      v_mapped_detail_type,
      v_event_lookup_status
    FROM private.lookup_event_detail_v2(v_event_kind) AS l;

    RETURN QUERY
    SELECT
      p_journal_id,
      v_company_is_test,
      v_event_kind,
      v_stored_detail_type,
      CASE
        WHEN v_event_lookup_status = 'resolved'
          THEN v_mapped_detail_type
        ELSE NULL
      END,
      CASE
        WHEN v_event_lookup_status = 'resolved'
          THEN 'event_catalog'
        ELSE 'event_resolution_error'
      END,
      v_raw_inferred_detail_type,
      v_normalized_inferred_detail_type,
      CASE
        WHEN v_event_lookup_status <> 'resolved'
          THEN v_event_lookup_status
        WHEN v_stored_detail_type IS NOT DISTINCT FROM v_mapped_detail_type
          THEN 'event_snapshot_match'
        ELSE 'event_snapshot_mismatch'
      END;
    RETURN;
  END IF;

  IF v_stored_detail_type IS NOT NULL
     AND v_stored_detail_is_active = true THEN
    RETURN QUERY
    SELECT
      p_journal_id,
      v_company_is_test,
      v_event_kind,
      v_stored_detail_type,
      v_stored_detail_type,
      'legacy_snapshot'::text,
      v_raw_inferred_detail_type,
      v_normalized_inferred_detail_type,
      CASE
        WHEN v_stored_detail_type
             IS NOT DISTINCT FROM v_normalized_inferred_detail_type
          THEN 'legacy_snapshot_inference_match'
        ELSE 'legacy_snapshot_inference_diff'
      END;
    RETURN;
  END IF;

  IF v_stored_detail_type IS NOT NULL THEN
    RETURN QUERY
    SELECT
      p_journal_id,
      v_company_is_test,
      v_event_kind,
      v_stored_detail_type,
      v_stored_detail_type,
      'legacy_snapshot_invalid'::text,
      v_raw_inferred_detail_type,
      v_normalized_inferred_detail_type,
      'legacy_invalid_metadata_review'::text;
    RETURN;
  END IF;

  RETURN QUERY
  SELECT
    p_journal_id,
    v_company_is_test,
    v_event_kind,
    v_stored_detail_type,
    v_normalized_inferred_detail_type,
    CASE
      WHEN v_normalized_inferred_detail_type IS NULL
        THEN 'unresolved'
      WHEN v_raw_inferred_detail_type =
           v_normalized_inferred_detail_type
        THEN 'line_inference'
      ELSE 'manual_fallback'
    END,
    v_raw_inferred_detail_type,
    v_normalized_inferred_detail_type,
    CASE
      WHEN v_normalized_inferred_detail_type IS NULL
        THEN 'legacy_null_unresolved'
      ELSE 'legacy_null_shadow_resolved'
    END;
END;
$function$;

COMMENT ON FUNCTION private.resolve_journal_detail_shadow_v2(uuid) IS
  'Release 1 read-only comparison. Existing event-null stored detail is preserved as a legacy snapshot; inference is diagnostic only.';

-- Functions are internal implementation details. The private schema currently
-- blocks PUBLIC/anon/authenticated USAGE and permits service_role USAGE, so
-- explicit EXECUTE revocation is still required to keep these owner-only.
REVOKE ALL ON FUNCTION private.lookup_event_detail_v2(text)
  FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION private.resolve_event_detail_v2(text)
  FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION private.resolve_posting_detail_v2(text, text, text)
  FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION private.resolve_journal_detail_shadow_v2(uuid)
  FROM PUBLIC, anon, authenticated, service_role;

COMMIT;

/*
  Exact rollback — execute only as a separately reviewed transaction.

  BEGIN;
  DROP FUNCTION private.resolve_journal_detail_shadow_v2(uuid);
  DROP FUNCTION private.resolve_posting_detail_v2(text, text, text);
  DROP FUNCTION private.resolve_event_detail_v2(text);
  DROP FUNCTION private.lookup_event_detail_v2(text);
  COMMIT;

  Rollback removes only additive Release 1 functions. It does not touch
  journal data, the current resolver, the current trigger, or either mapping
  column.
*/
