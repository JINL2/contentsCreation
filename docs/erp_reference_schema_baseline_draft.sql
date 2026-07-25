/*
  DRAFT — TARGET REFERENCE SCHEMA, NOT A PRODUCTION MIGRATION

  Storebase ERP classification / integrity reference schema.

  Design:
    - journal_detail_types owns detail metadata only;
    - erp_event_catalog owns event -> detail mapping only;
    - integrity_check_registry owns detective check definitions only;
    - journal_detail_types.erp_event_kind and uq_jdt_erp_event_kind are
      deliberately absent from the target schema.

  This file is for empty PG15/PG17/PG18/branch restore testing. The production
  transition remains expand -> shadow -> migrate -> observe -> contract.
*/

BEGIN;
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';

DO $guard$
BEGIN
  IF to_regclass('public.journal_detail_types') IS NOT NULL
     OR to_regclass('public.erp_event_catalog') IS NOT NULL
     OR to_regclass('public.integrity_check_registry') IS NOT NULL THEN
    RAISE EXCEPTION
      'ERP_REFERENCE_BASELINE_CONFLICT: target table already exists';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND p.proname IN (
        'fn_valid_input_field',
        'fn_check_required_inputs'
      )
  ) THEN
    RAISE EXCEPTION
      'ERP_REFERENCE_BASELINE_CONFLICT: target function already exists';
  END IF;
END;
$guard$;

CREATE TABLE public.journal_detail_types (
  kind text PRIMARY KEY,
  label_ko text NOT NULL,
  label_vi text NOT NULL,
  label_en text NOT NULL,
  direction text NOT NULL,
  family text,
  category text,
  is_user_facing boolean NOT NULL DEFAULT true,
  is_active boolean NOT NULL DEFAULT true,
  sort_order integer NOT NULL DEFAULT 999,
  description text,
  created_at timestamptz NOT NULL DEFAULT now(),
  required_inputs jsonb DEFAULT '[]'::jsonb,
  category_group text,

  CONSTRAINT journal_detail_types_direction_check
    CHECK (
      direction = ANY (
        ARRAY['in', 'out', 'transfer', 'noncash']::text[]
      )
    ),
  CONSTRAINT journal_detail_types_family_check
    CHECK (
      family = ANY (
        ARRAY[
          'cash',
          'debt',
          'transfer',
          'prepaid',
          'dedicated',
          'inventory',
          'adjustment',
          'system',
          'opening'
        ]::text[]
      )
    ),
  CONSTRAINT journal_detail_types_category_check
    CHECK (
      category = ANY (
        ARRAY[
          'operating',
          'financing',
          'investing',
          'adjustment'
        ]::text[]
      )
    ),
  CONSTRAINT journal_detail_types_category_group_check
    CHECK (
      category_group = ANY (
        ARRAY['in', 'out', 'move', 'credit', 'others']::text[]
      )
    )
);

CREATE INDEX idx_detail_types_user_facing
ON public.journal_detail_types (is_user_facing, sort_order)
WHERE is_active = true;

CREATE TABLE public.erp_event_catalog (
  erp_event_kind text PRIMARY KEY,
  journal_detail_type text NOT NULL,
  module text NOT NULL,
  description text,
  is_active boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now(),

  CONSTRAINT erp_event_catalog_journal_detail_type_fkey
    FOREIGN KEY (journal_detail_type)
    REFERENCES public.journal_detail_types(kind)
);

CREATE TABLE public.integrity_check_registry (
  check_id text PRIMARY KEY,
  category text NOT NULL,
  korean_label text NOT NULL,
  severity text NOT NULL DEFAULT 'medium',
  count_sql text NOT NULL,
  enabled boolean NOT NULL DEFAULT true,
  is_baseline boolean NOT NULL DEFAULT false,
  sort_order integer NOT NULL DEFAULT 100,
  note text,
  created_at timestamptz NOT NULL DEFAULT now(),

  CONSTRAINT integrity_check_registry_severity_check
    CHECK (
      severity = ANY (
        ARRAY['high', 'medium', 'low']::text[]
      )
    )
);

CREATE INDEX idx_integrity_registry_enabled
ON public.integrity_check_registry (enabled, sort_order);

CREATE FUNCTION public.fn_valid_input_field(
  p_field text
)
RETURNS boolean
LANGUAGE sql
IMMUTABLE
SECURITY INVOKER
SET search_path = pg_catalog
AS $function$
  SELECT p_field = ANY(ARRAY[
    'counterparty',
    'cashLocation',
    'toCashLocation',
    'amount',
    'expenseAccount',
    'asset',
    'product',
    'quantity',
    'reasonType',
    'recoverable',
    'prepaidPeriod',
    'startMonth',
    'payDay',
    'toStore',
    'toCompany',
    'date',
    'memo',
    'invoiceNumber'
  ]);
$function$;

CREATE FUNCTION public.fn_check_required_inputs()
RETURNS trigger
LANGUAGE plpgsql
VOLATILE
SECURITY INVOKER
SET search_path = pg_catalog, public
AS $function$
DECLARE
  v_field text;
BEGIN
  IF NEW.required_inputs IS NOT NULL
     AND pg_catalog.jsonb_typeof(NEW.required_inputs) = 'array' THEN
    FOR v_field IN
      SELECT pg_catalog.jsonb_array_elements_text(NEW.required_inputs)
    LOOP
      IF NOT public.fn_valid_input_field(v_field) THEN
        RAISE EXCEPTION
          'invalid input field name "%" in required_inputs for kind=% (allowed fields only)',
          v_field,
          NEW.kind;
      END IF;
    END LOOP;
  END IF;

  RETURN NEW;
END;
$function$;

CREATE TRIGGER trg_check_required_inputs
BEFORE INSERT OR UPDATE
ON public.journal_detail_types
FOR EACH ROW
EXECUTE FUNCTION public.fn_check_required_inputs();

ALTER TABLE public.journal_detail_types
  ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.erp_event_catalog
  ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.integrity_check_registry
  ENABLE ROW LEVEL SECURITY;

CREATE POLICY journal_detail_types_read_authenticated
ON public.journal_detail_types
FOR SELECT
TO authenticated
USING (true);

REVOKE ALL
ON TABLE
  public.journal_detail_types,
  public.erp_event_catalog,
  public.integrity_check_registry
FROM PUBLIC, anon, authenticated, service_role;

GRANT SELECT, REFERENCES, TRIGGER
ON TABLE
  public.journal_detail_types,
  public.erp_event_catalog,
  public.integrity_check_registry
TO authenticated;

GRANT ALL PRIVILEGES
ON TABLE
  public.journal_detail_types,
  public.erp_event_catalog,
  public.integrity_check_registry
TO service_role;

REVOKE ALL
ON FUNCTION
  public.fn_valid_input_field(text),
  public.fn_check_required_inputs()
FROM PUBLIC, anon, authenticated, service_role;

GRANT EXECUTE
ON FUNCTION
  public.fn_valid_input_field(text),
  public.fn_check_required_inputs()
TO authenticated, service_role;

COMMENT ON TABLE public.journal_detail_types IS
  'ERP journal detail metadata SSOT. Owns labels, direction, family, category, required inputs, visibility, and ordering. Does not own ERP event mapping.';

COMMENT ON COLUMN public.journal_detail_types.required_inputs IS
  'Trusted metadata used to detect missing command inputs. Values are validated by trg_check_required_inputs.';

COMMENT ON COLUMN public.journal_detail_types.category_group IS
  'UI grouping only: in|out|move|credit|others.';

COMMENT ON TABLE public.erp_event_catalog IS
  'ERP event to journal_detail_type mapping SSOT. Accounting debit/credit rules remain owned by the canonical writer policy.';

COMMENT ON COLUMN public.erp_event_catalog.erp_event_kind IS
  'Stable ERP event key referenced by journal_entries.erp_event_kind.';

COMMENT ON COLUMN public.erp_event_catalog.journal_detail_type IS
  'N:1 mapping target. Multiple ERP events may map to one journal detail type.';

COMMENT ON TABLE public.integrity_check_registry IS
  'Detective integrity-check registry SSOT. It does not replace commit-time constraints or canonical writer validation.';

COMMENT ON COLUMN public.integrity_check_registry.count_sql IS
  'Trusted single SELECT/WITH statement. $1 is test_mode boolean and the statement must return one bigint.';

COMMENT ON COLUMN public.integrity_check_registry.is_baseline IS
  'True means a reviewed historic baseline, not permission to create new violations.';

COMMIT;

