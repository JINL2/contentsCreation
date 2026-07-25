-- ERP Journal Release 2B: legacy payload -> canonical input adapter draft
-- Project: atkekzwgukdvucqntryo
-- Status: DRAFT ONLY. DO NOT APPLY TO PRODUCTION.
--
-- These functions are pure input adapters. They do not resolve fiscal period,
-- classification, currency policy, accounts, counterparties, or domain rows,
-- and they do not perform DML.

begin;

do $migration_guard$
declare
  v_conflicts text;
begin
  if not exists (
    select 1
    from pg_catalog.pg_namespace
    where nspname = 'private'
  ) then
    raise exception using
      errcode = 'P0001',
      message = 'CANONICAL_ADAPTER_PRIVATE_SCHEMA_MISSING';
  end if;

  if pg_catalog.to_regprocedure(
    'pg_catalog.trim_scale(numeric)'
  ) is null then
    raise exception using
      errcode = 'P0001',
      message = 'CANONICAL_ADAPTER_TRIM_SCALE_UNAVAILABLE';
  end if;

  select pg_catalog.string_agg(
    p.oid::pg_catalog.regprocedure::text,
    ', ' order by p.oid::pg_catalog.regprocedure::text
  )
  into v_conflicts
  from pg_catalog.pg_proc p
  join pg_catalog.pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'private'
    and p.proname in (
      'normalize_legacy_uuid_v1',
      'normalize_posting_timestamp_v1',
      'normalize_legacy_journal_lines_v1',
      'normalize_posting_input_v1'
    );

  if v_conflicts is not null then
    raise exception using
      errcode = 'P0001',
      message = 'CANONICAL_ADAPTER_OBJECT_CONFLICT',
      detail = v_conflicts;
  end if;
end;
$migration_guard$;

create function private.normalize_legacy_uuid_v1(
  p_value text
)
returns uuid
language plpgsql
immutable
set search_path = pg_catalog
as $function$
declare
  v_value text := pg_catalog.btrim(p_value);
begin
  if v_value is null
     or v_value = ''
     or pg_catalog.lower(v_value) = 'null' then
    return null;
  end if;

  begin
    return v_value::uuid;
  exception
    when invalid_text_representation then
      raise exception using
        errcode = '22023',
        message = 'POSTING_UUID_INVALID';
  end;
end;
$function$;

create function private.normalize_posting_timestamp_v1(
  p_value timestamptz
)
returns text
language plpgsql
stable
set search_path = pg_catalog
as $function$
begin
  if p_value is null then
    raise exception using
      errcode = '22004',
      message = 'POSTING_TIMESTAMP_REQUIRED';
  end if;

  return pg_catalog.to_char(
    p_value at time zone 'UTC',
    'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'
  );
end;
$function$;

create function private.normalize_legacy_journal_lines_v1(
  p_lines jsonb,
  p_store_id uuid,
  p_employee_salary_record_id uuid,
  p_accounting_date date
)
returns jsonb
language plpgsql
stable
set search_path = pg_catalog
as $function$
declare
  v_line jsonb;
  v_line_index integer := 0;
  v_line_count integer;
  v_account_id uuid;
  v_debit numeric;
  v_credit numeric;
  v_cash_location_id uuid;
  v_fixed_asset_id uuid;
  v_prepaid_id uuid;
  v_normalized_line jsonb;
  v_normalized_lines jsonb := '[]'::jsonb;
  v_total_debit numeric := 0;
  v_total_credit numeric := 0;
  v_debt_effect jsonb;
  v_fixed_asset_effect jsonb;
  v_prepaid_effect jsonb;
  v_unknown_key text;
begin
  if p_store_id is null then
    raise exception using
      errcode = '22004',
      message = 'POSTING_STORE_REQUIRED';
  end if;

  if p_accounting_date is null then
    raise exception using
      errcode = '22004',
      message = 'POSTING_ACCOUNTING_DATE_REQUIRED';
  end if;

  if p_lines is null or pg_catalog.jsonb_typeof(p_lines) <> 'array' then
    raise exception using
      errcode = '22023',
      message = 'POSTING_LINES_ARRAY_REQUIRED';
  end if;

  v_line_count := pg_catalog.jsonb_array_length(p_lines);

  if v_line_count not between 2 and 1000 then
    raise exception using
      errcode = '22023',
      message = 'POSTING_LINE_COUNT_INVALID';
  end if;

  for v_line in
    select x.line
    from pg_catalog.jsonb_array_elements(p_lines) x(line)
  loop
    v_line_index := v_line_index + 1;

    if pg_catalog.jsonb_typeof(v_line) <> 'object' then
      raise exception using
        errcode = '22023',
        message = 'POSTING_LINE_OBJECT_REQUIRED',
        detail = pg_catalog.format('line_index=%s', v_line_index);
    end if;

    select k.key
    into v_unknown_key
    from pg_catalog.jsonb_object_keys(v_line) k(key)
    where k.key not in (
      'account_id',
      'debit',
      'credit',
      'description',
      'cash',
      'debt',
      'fix_asset',
      'fixed_asset_id',
      'prepaid_rent',
      'prepaid_rent_id'
    )
    limit 1;

    if found then
      raise exception using
        errcode = '22023',
        message = 'POSTING_LINE_UNKNOWN_KEY',
        detail = pg_catalog.format(
          'line_index=%s key=%s',
          v_line_index,
          v_unknown_key
        );
    end if;

    begin
      v_account_id := (v_line->>'account_id')::uuid;
      v_debit := pg_catalog.trim_scale(
        coalesce((v_line->>'debit')::numeric, 0)
      );
      v_credit := pg_catalog.trim_scale(
        coalesce((v_line->>'credit')::numeric, 0)
      );
    exception
      when invalid_text_representation or numeric_value_out_of_range then
        raise exception using
          errcode = '22023',
          message = 'POSTING_LINE_SCALAR_INVALID',
          detail = pg_catalog.format('line_index=%s', v_line_index);
    end;

    if v_account_id is null then
      raise exception using
        errcode = '22004',
        message = 'POSTING_LINE_ACCOUNT_REQUIRED',
        detail = pg_catalog.format('line_index=%s', v_line_index);
    end if;

    if not (
      (v_debit > 0 and v_credit = 0)
      or
      (v_credit > 0 and v_debit = 0)
    ) then
      raise exception using
        errcode = '23514',
        message = 'POSTING_LINE_SIDE_INVALID',
        detail = pg_catalog.format('line_index=%s', v_line_index);
    end if;

    if v_line ? 'cash'
       and v_line->'cash' is not null
       and pg_catalog.jsonb_typeof(v_line->'cash') <> 'object' then
      raise exception using
        errcode = '22023',
        message = 'POSTING_CASH_EFFECT_OBJECT_REQUIRED',
        detail = pg_catalog.format('line_index=%s', v_line_index);
    end if;

    if v_line ? 'debt'
       and v_line->'debt' is not null
       and pg_catalog.jsonb_typeof(v_line->'debt') <> 'object' then
      raise exception using
        errcode = '22023',
        message = 'POSTING_DEBT_EFFECT_OBJECT_REQUIRED',
        detail = pg_catalog.format('line_index=%s', v_line_index);
    end if;

    if v_line ? 'fix_asset'
       and v_line->'fix_asset' is not null
       and pg_catalog.jsonb_typeof(v_line->'fix_asset') <> 'object' then
      raise exception using
        errcode = '22023',
        message = 'POSTING_FIXED_ASSET_EFFECT_OBJECT_REQUIRED',
        detail = pg_catalog.format('line_index=%s', v_line_index);
    end if;

    if v_line ? 'prepaid_rent'
       and v_line->'prepaid_rent' is not null
       and pg_catalog.jsonb_typeof(v_line->'prepaid_rent') <> 'object' then
      raise exception using
        errcode = '22023',
        message = 'POSTING_PREPAID_EFFECT_OBJECT_REQUIRED',
        detail = pg_catalog.format('line_index=%s', v_line_index);
    end if;

    if v_line ? 'cash' then
      select k.key
      into v_unknown_key
      from pg_catalog.jsonb_object_keys(v_line->'cash') k(key)
      where k.key not in ('cash_location_id')
      limit 1;

      if found then
        raise exception using
          errcode = '22023',
          message = 'POSTING_CASH_EFFECT_UNKNOWN_KEY',
          detail = pg_catalog.format(
            'line_index=%s key=%s',
            v_line_index,
            v_unknown_key
          );
      end if;
    end if;

    if v_line ? 'debt' then
      select k.key
      into v_unknown_key
      from pg_catalog.jsonb_object_keys(v_line->'debt') k(key)
      where k.key not in (
        'counterparty_id',
        'direction',
        'category',
        'interest_rate',
        'interest_account_id',
        'interest_due_day',
        'issue_date',
        'due_date',
        'description',
        'linkedCounterparty_store_id'
      )
      limit 1;

      if found then
        raise exception using
          errcode = '22023',
          message = 'POSTING_DEBT_EFFECT_UNKNOWN_KEY',
          detail = pg_catalog.format(
            'line_index=%s key=%s',
            v_line_index,
            v_unknown_key
          );
      end if;
    end if;

    if v_line ? 'fix_asset' then
      select k.key
      into v_unknown_key
      from pg_catalog.jsonb_object_keys(v_line->'fix_asset') k(key)
      where k.key not in (
        'asset_name',
        'acquisition_date',
        'useful_life_years',
        'salvage_value'
      )
      limit 1;

      if found then
        raise exception using
          errcode = '22023',
          message = 'POSTING_FIXED_ASSET_EFFECT_UNKNOWN_KEY',
          detail = pg_catalog.format(
            'line_index=%s key=%s',
            v_line_index,
            v_unknown_key
          );
      end if;
    end if;

    if v_line ? 'prepaid_rent' then
      select k.key
      into v_unknown_key
      from pg_catalog.jsonb_object_keys(v_line->'prepaid_rent') k(key)
      where k.key not in (
        'expense_account_id',
        'period_months',
        'start_month',
        'description'
      )
      limit 1;

      if found then
        raise exception using
          errcode = '22023',
          message = 'POSTING_PREPAID_EFFECT_UNKNOWN_KEY',
          detail = pg_catalog.format(
            'line_index=%s key=%s',
            v_line_index,
            v_unknown_key
          );
      end if;
    end if;

    begin
      v_cash_location_id := private.normalize_legacy_uuid_v1(
        v_line->'cash'->>'cash_location_id'
      );
      v_fixed_asset_id := private.normalize_legacy_uuid_v1(
        v_line->>'fixed_asset_id'
      );
      v_prepaid_id := private.normalize_legacy_uuid_v1(
        v_line->>'prepaid_rent_id'
      );
    exception
      when sqlstate '22023'
        or invalid_text_representation
        or numeric_value_out_of_range then
        raise exception using
          errcode = '22023',
          message = 'POSTING_LINE_REFERENCE_INVALID',
          detail = pg_catalog.format('line_index=%s', v_line_index);
    end;

    if v_line ? 'fix_asset' and v_fixed_asset_id is not null then
      raise exception using
        errcode = '22023',
        message = 'POSTING_FIXED_ASSET_CREATE_AND_EXISTING_CONFLICT',
        detail = pg_catalog.format('line_index=%s', v_line_index);
    end if;

    if v_line ? 'prepaid_rent' and v_prepaid_id is not null then
      raise exception using
        errcode = '22023',
        message = 'POSTING_PREPAID_CREATE_AND_EXISTING_CONFLICT',
        detail = pg_catalog.format('line_index=%s', v_line_index);
    end if;

    if v_line ? 'debt' then
      begin
        v_debt_effect := pg_catalog.jsonb_build_object(
          'counterparty_id',
            private.normalize_legacy_uuid_v1(
              v_line->'debt'->>'counterparty_id'
            ),
          'direction', v_line->'debt'->>'direction',
          'category', v_line->'debt'->>'category',
          'interest_rate',
            case
              when nullif(v_line->'debt'->>'interest_rate', '') is null
                then null
              else pg_catalog.trim_scale(
                (v_line->'debt'->>'interest_rate')::numeric
              )
            end,
          'interest_account_id',
            private.normalize_legacy_uuid_v1(
              v_line->'debt'->>'interest_account_id'
            ),
          'interest_due_day',
            nullif(v_line->'debt'->>'interest_due_day', '')::integer,
          'issue_date',
            coalesce(
              nullif(v_line->'debt'->>'issue_date', '')::date,
              p_accounting_date
            )::text,
          'due_date',
            nullif(v_line->'debt'->>'due_date', '')::date,
          'description', v_line->'debt'->>'description',
          'linked_counterparty_store_id',
            private.normalize_legacy_uuid_v1(
              v_line->'debt'->>'linkedCounterparty_store_id'
            )
        );
      exception
        when sqlstate '22023'
          or invalid_text_representation
          or numeric_value_out_of_range
          or invalid_datetime_format
          or datetime_field_overflow then
          raise exception using
            errcode = '22023',
            message = 'POSTING_DEBT_EFFECT_SCALAR_INVALID',
            detail = pg_catalog.format('line_index=%s', v_line_index);
      end;
    else
      v_debt_effect := null;
    end if;

    if v_line ? 'fix_asset' then
      begin
        v_fixed_asset_effect := pg_catalog.jsonb_build_object(
          'asset_name', v_line->'fix_asset'->>'asset_name',
          'acquisition_date',
            nullif(
              v_line->'fix_asset'->>'acquisition_date',
              ''
            )::date,
          'useful_life_years',
            nullif(
              v_line->'fix_asset'->>'useful_life_years',
              ''
            )::integer,
          'salvage_value',
            pg_catalog.trim_scale(
              coalesce(
                (v_line->'fix_asset'->>'salvage_value')::numeric,
                0
              )
            )
        );
      exception
        when invalid_text_representation
          or numeric_value_out_of_range
          or invalid_datetime_format
          or datetime_field_overflow then
          raise exception using
            errcode = '22023',
            message = 'POSTING_FIXED_ASSET_EFFECT_SCALAR_INVALID',
            detail = pg_catalog.format('line_index=%s', v_line_index);
      end;
    else
      v_fixed_asset_effect := null;
    end if;

    if v_line ? 'prepaid_rent' then
      begin
        v_prepaid_effect := pg_catalog.jsonb_build_object(
          'expense_account_id',
            private.normalize_legacy_uuid_v1(
              v_line->'prepaid_rent'->>'expense_account_id'
            ),
          'period_months',
            nullif(
              v_line->'prepaid_rent'->>'period_months',
              ''
            )::integer,
          'start_month',
            nullif(
              v_line->'prepaid_rent'->>'start_month',
              ''
            )::date,
          'description', v_line->'prepaid_rent'->>'description'
        );
      exception
        when sqlstate '22023'
          or invalid_text_representation
          or numeric_value_out_of_range
          or invalid_datetime_format
          or datetime_field_overflow then
          raise exception using
            errcode = '22023',
            message = 'POSTING_PREPAID_EFFECT_SCALAR_INVALID',
            detail = pg_catalog.format('line_index=%s', v_line_index);
      end;
    else
      v_prepaid_effect := null;
    end if;

    v_normalized_line := pg_catalog.jsonb_build_object(
      'account_id', v_account_id,
      'debit', v_debit,
      'credit', v_credit,
      'description', v_line->>'description',
      'store_id', p_store_id,
      'counterparty_id',
        case
          when v_debt_effect is null then null
          else private.normalize_legacy_uuid_v1(
            v_line->'debt'->>'counterparty_id'
          )
        end,
      'cash_location_id', v_cash_location_id,
      'fixed_asset_id', v_fixed_asset_id,
      'prepaid_id', v_prepaid_id,
      'employee_salary_record_id', p_employee_salary_record_id,
      'debt_effect', v_debt_effect,
      'fixed_asset_effect', v_fixed_asset_effect,
      'prepaid_effect', v_prepaid_effect
    );

    v_normalized_lines := v_normalized_lines
      || pg_catalog.jsonb_build_array(v_normalized_line);
    v_total_debit := v_total_debit + v_debit;
    v_total_credit := v_total_credit + v_credit;
  end loop;

  if v_total_debit <> v_total_credit then
    raise exception using
      errcode = '23514',
      message = 'POSTING_JOURNAL_UNBALANCED';
  end if;

  select pg_catalog.jsonb_agg(x.line order by x.line::text)
  into v_normalized_lines
  from pg_catalog.jsonb_array_elements(v_normalized_lines) x(line);

  return v_normalized_lines;
end;
$function$;

create function private.normalize_posting_input_v1(
  p_operation_kind text,
  p_actor_mode text,
  p_actor_principal text,
  p_actor_id uuid,
  p_company_id uuid,
  p_store_id text,
  p_description text,
  p_entry_date_utc timestamptz,
  p_accounting_date date,
  p_lines jsonb,
  p_counterparty_id text,
  p_invoice_id text,
  p_if_cash_location_id text,
  p_if_mirror_cash_location_id text,
  p_employee_salary_record_id text,
  p_erp_event_kind text,
  p_source_ref_type text,
  p_source_ref_id uuid,
  p_request_scope text,
  p_request_id uuid
)
returns jsonb
language plpgsql
stable
set search_path = pg_catalog
as $function$
declare
  v_operation_kind text := pg_catalog.lower(
    pg_catalog.btrim(p_operation_kind)
  );
  v_actor_mode text := pg_catalog.lower(pg_catalog.btrim(p_actor_mode));
  v_actor_principal text := pg_catalog.lower(
    pg_catalog.btrim(p_actor_principal)
  );
  v_store_id uuid;
  v_counterparty_id uuid;
  v_invoice_id uuid;
  v_if_cash_location_id uuid;
  v_if_mirror_cash_location_id uuid;
  v_employee_salary_record_id uuid;
  v_event_kind text;
  v_source_type text;
  v_request_scope text;
  v_lines jsonb;
begin
  if v_operation_kind is null
     or pg_catalog.length(v_operation_kind) not between 1 and 128
     or v_operation_kind !~ '^[a-z0-9][a-z0-9._:-]*$' then
    raise exception using
      errcode = '22023',
      message = 'POSTING_OPERATION_KIND_INVALID';
  end if;

  if v_actor_mode is null
     or v_actor_mode not in ('user', 'system')
     or v_actor_principal is null
     or pg_catalog.length(v_actor_principal) not between 1 and 128
     or (v_actor_mode = 'user' and p_actor_id is null) then
    raise exception using
      errcode = '22023',
      message = 'POSTING_ACTOR_INVALID';
  end if;

  if p_company_id is null
     or p_entry_date_utc is null
     or p_accounting_date is null then
    raise exception using
      errcode = '22004',
      message = 'POSTING_HEADER_REQUIRED_FIELD_MISSING';
  end if;

  v_store_id := private.normalize_legacy_uuid_v1(p_store_id);
  v_counterparty_id := private.normalize_legacy_uuid_v1(p_counterparty_id);
  v_invoice_id := private.normalize_legacy_uuid_v1(p_invoice_id);
  v_if_cash_location_id := private.normalize_legacy_uuid_v1(
    p_if_cash_location_id
  );
  v_if_mirror_cash_location_id := private.normalize_legacy_uuid_v1(
    p_if_mirror_cash_location_id
  );
  v_employee_salary_record_id := private.normalize_legacy_uuid_v1(
    p_employee_salary_record_id
  );
  v_event_kind := pg_catalog.lower(pg_catalog.btrim(p_erp_event_kind));
  v_source_type := pg_catalog.lower(pg_catalog.btrim(p_source_ref_type));
  v_request_scope := pg_catalog.lower(pg_catalog.btrim(p_request_scope));

  if v_store_id is null then
    raise exception using
      errcode = '22004',
      message = 'POSTING_STORE_REQUIRED';
  end if;

  if (p_source_ref_id is null) <> (v_source_type is null) then
    raise exception using
      errcode = '22023',
      message = 'POSTING_SOURCE_TUPLE_PARTIAL';
  end if;

  if (p_request_id is null) <> (v_request_scope is null) then
    raise exception using
      errcode = '22023',
      message = 'POSTING_REQUEST_TUPLE_PARTIAL';
  end if;

  if p_source_ref_id is null and p_request_id is null then
    raise exception using
      errcode = '22004',
      message = 'POSTING_IDENTITY_REQUIRED';
  end if;

  v_lines := private.normalize_legacy_journal_lines_v1(
    p_lines,
    v_store_id,
    v_employee_salary_record_id,
    p_accounting_date
  );

  return pg_catalog.jsonb_build_object(
    'schema_version', 1,
    'operation_kind', v_operation_kind,
    'actor', pg_catalog.jsonb_build_object(
      'mode', v_actor_mode,
      'principal', v_actor_principal,
      'actor_id', p_actor_id
    ),
    'identity', pg_catalog.jsonb_build_object(
      'request_scope', v_request_scope,
      'request_id', p_request_id,
      'source_type', v_source_type,
      'source_id', p_source_ref_id
    ),
    'input', pg_catalog.jsonb_build_object(
      'company_id', p_company_id,
      'store_id', v_store_id,
      'accounting_instant_utc',
        private.normalize_posting_timestamp_v1(p_entry_date_utc),
      'accounting_date', p_accounting_date,
      'description', p_description,
      'counterparty_id', v_counterparty_id,
      'invoice_id', v_invoice_id,
      'requested_cash_location_id', v_if_cash_location_id,
      'requested_mirror_cash_location_id', v_if_mirror_cash_location_id,
      'employee_salary_record_id', v_employee_salary_record_id,
      'erp_event_kind', v_event_kind,
      'lines', v_lines
    )
  );
end;
$function$;

revoke all on function private.normalize_legacy_uuid_v1(text)
  from public, anon, authenticated, service_role;
revoke all on function private.normalize_posting_timestamp_v1(timestamptz)
  from public, anon, authenticated, service_role;
revoke all on function private.normalize_legacy_journal_lines_v1(
  jsonb, uuid, uuid, date
) from public, anon, authenticated, service_role;
revoke all on function private.normalize_posting_input_v1(
  text, text, text, uuid, uuid, text, text, timestamptz, date, jsonb,
  text, text, text, text, text, text, text, uuid, text, uuid
) from public, anon, authenticated, service_role;

commit;

-- Exact draft rollback (clone rehearsal only):
--
-- begin;
-- drop function private.normalize_posting_input_v1(
--   text, text, text, uuid, uuid, text, text, timestamptz, date, jsonb,
--   text, text, text, text, text, text, text, uuid, text, uuid
-- );
-- drop function private.normalize_legacy_journal_lines_v1(
--   jsonb, uuid, uuid, date
-- );
-- drop function private.normalize_posting_timestamp_v1(timestamptz);
-- drop function private.normalize_legacy_uuid_v1(text);
-- commit;
