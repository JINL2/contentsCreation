-- ERP Journal Release 2B: accounting policy / identity registry draft
-- Project: atkekzwgukdvucqntryo
-- Status: DRAFT ONLY. DO NOT APPLY TO PRODUCTION.
--
-- This migration creates empty additive registries. It intentionally does not
-- seed accounting assumptions or activate any caller namespace/result role.
-- Approval data must be loaded through a separately reviewed data migration.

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
      message = 'POLICY_REGISTRY_PRIVATE_SCHEMA_MISSING';
  end if;

  select pg_catalog.string_agg(object_name, ', ' order by object_name)
  into v_conflicts
  from (
    select pg_catalog.format('%I.%I', n.nspname, c.relname) AS object_name
    from pg_catalog.pg_class c
    join pg_catalog.pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'private'
      and c.relname in (
        'company_currency_accounting_policy',
        'posting_identity_namespaces',
        'posting_operation_contracts',
        'posting_result_roles'
      )

    union all

    select p.oid::pg_catalog.regprocedure::text
    from pg_catalog.pg_proc p
    join pg_catalog.pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'private'
      and p.proname in (
        'protect_approved_currency_policy_v1',
        'protect_posting_identity_namespace_v1',
        'protect_posting_operation_contract_v1',
        'protect_posting_result_role_v1',
        'resolve_company_currency_policy_v1',
        'resolve_posting_identity_namespace_v1',
        'resolve_posting_operation_contract_v1',
        'validate_posting_result_role_v1'
      )
  ) conflicts;

  if v_conflicts is not null then
    raise exception using
      errcode = 'P0001',
      message = 'POLICY_REGISTRY_OBJECT_CONFLICT',
      detail = v_conflicts;
  end if;
end;
$migration_guard$;

create table private.company_currency_accounting_policy (
  policy_id uuid primary key default extensions.gen_random_uuid(),
  company_id uuid not null,
  currency_id uuid not null,
  policy_version integer not null,
  contract_version smallint not null default 1,
  effective_from date not null,
  ledger_scale smallint not null,
  settlement_scale smallint not null,
  exchange_rate_scale smallint not null,
  rounding_mode text not null,
  policy_status text not null default 'draft',
  created_by uuid not null,
  created_at timestamptz not null default pg_catalog.clock_timestamp(),
  approved_by uuid,
  approved_at timestamptz,

  constraint company_currency_policy_company_fk
    foreign key (company_id)
    references public.companies(company_id),

  constraint company_currency_policy_currency_fk
    foreign key (currency_id)
    references public.currency_types(currency_id),

  constraint company_currency_policy_company_version_uq
    unique (company_id, currency_id, policy_version),

  constraint company_currency_policy_company_effective_uq
    unique (company_id, currency_id, effective_from),

  constraint company_currency_policy_version_ck
    check (policy_version > 0 and contract_version > 0),

  constraint company_currency_policy_ledger_scale_ck
    check (ledger_scale between 0 and 12),

  constraint company_currency_policy_settlement_scale_ck
    check (
      settlement_scale between 0 and 6
      and settlement_scale <= ledger_scale
    ),

  constraint company_currency_policy_exchange_scale_ck
    check (exchange_rate_scale between 0 and 18),

  -- PostgreSQL round(numeric, scale) rounds ties away from zero. Additional
  -- modes require a new contract version and an explicit implementation.
  constraint company_currency_policy_rounding_mode_ck
    check (rounding_mode = 'half_away_from_zero'),

  constraint company_currency_policy_status_ck
    check (policy_status in ('draft', 'approved', 'retired')),

  constraint company_currency_policy_approval_ck
    check (
      (
        policy_status = 'draft'
        and approved_by is null
        and approved_at is null
      )
      or
      (
        policy_status in ('approved', 'retired')
        and approved_by is not null
        and approved_at is not null
      )
    )
);

create index company_currency_policy_resolver_idx
  on private.company_currency_accounting_policy (
    company_id,
    currency_id,
    effective_from desc
  )
  where policy_status in ('approved', 'retired');

create table private.posting_identity_namespaces (
  key_kind text not null,
  key_namespace text not null,
  contract_version smallint not null,
  owner_module text not null,
  allowed_actor_mode text not null,
  retention_class text not null,
  registry_status text not null default 'draft',
  created_at timestamptz not null default pg_catalog.clock_timestamp(),
  approved_by uuid,
  approved_at timestamptz,

  constraint posting_identity_namespaces_pk
    primary key (key_kind, key_namespace, contract_version),

  constraint posting_identity_namespaces_kind_ck
    check (key_kind in ('request', 'source')),

  constraint posting_identity_namespaces_name_ck
    check (
      key_namespace = pg_catalog.lower(pg_catalog.btrim(key_namespace))
      and pg_catalog.length(key_namespace) between 1 and 128
      and key_namespace ~ '^[a-z0-9][a-z0-9._:-]*$'
    ),

  constraint posting_identity_namespaces_module_ck
    check (
      owner_module = pg_catalog.lower(pg_catalog.btrim(owner_module))
      and pg_catalog.length(owner_module) between 1 and 64
      and owner_module ~ '^[a-z0-9][a-z0-9._:-]*$'
    ),

  constraint posting_identity_namespaces_version_ck
    check (contract_version > 0),

  constraint posting_identity_namespaces_actor_ck
    check (allowed_actor_mode in ('user', 'system', 'both')),

  constraint posting_identity_namespaces_retention_ck
    check (retention_class in ('permanent', 'statutory', 'operational')),

  constraint posting_identity_namespaces_status_ck
    check (registry_status in ('draft', 'approved', 'retired')),

  constraint posting_identity_namespaces_approval_ck
    check (
      (
        registry_status = 'draft'
        and approved_by is null
        and approved_at is null
      )
      or
      (
        registry_status in ('approved', 'retired')
        and approved_by is not null
        and approved_at is not null
      )
    )
);

create index posting_identity_namespaces_resolver_idx
  on private.posting_identity_namespaces (
    key_kind,
    key_namespace,
    contract_version desc
  )
  where registry_status in ('approved', 'retired');

create table private.posting_operation_contracts (
  operation_kind text not null,
  contract_version smallint not null,
  owner_module text not null,
  contract_status text not null default 'draft',
  created_at timestamptz not null default pg_catalog.clock_timestamp(),
  approved_by uuid,
  approved_at timestamptz,

  constraint posting_operation_contracts_pk
    primary key (operation_kind, contract_version),

  constraint posting_operation_contracts_operation_ck
    check (
      operation_kind = pg_catalog.lower(pg_catalog.btrim(operation_kind))
      and pg_catalog.length(operation_kind) between 1 and 128
      and operation_kind ~ '^[a-z0-9][a-z0-9._:-]*$'
    ),

  constraint posting_operation_contracts_module_ck
    check (
      owner_module = pg_catalog.lower(pg_catalog.btrim(owner_module))
      and pg_catalog.length(owner_module) between 1 and 64
      and owner_module ~ '^[a-z0-9][a-z0-9._:-]*$'
    ),

  constraint posting_operation_contracts_version_ck
    check (contract_version > 0),

  constraint posting_operation_contracts_status_ck
    check (contract_status in ('draft', 'approved', 'retired')),

  constraint posting_operation_contracts_approval_ck
    check (
      (
        contract_status = 'draft'
        and approved_by is null
        and approved_at is null
      )
      or
      (
        contract_status in ('approved', 'retired')
        and approved_by is not null
        and approved_at is not null
      )
    )
);

create index posting_operation_contracts_resolver_idx
  on private.posting_operation_contracts (
    operation_kind,
    contract_version desc
  )
  where contract_status in ('approved', 'retired');

create table private.posting_result_roles (
  operation_kind text not null,
  contract_version smallint not null,
  result_role text not null,
  min_occurrences smallint not null,
  max_occurrences smallint not null,
  allow_cross_company boolean not null default false,
  created_at timestamptz not null default pg_catalog.clock_timestamp(),

  constraint posting_result_roles_pk
    primary key (operation_kind, contract_version, result_role),

  constraint posting_result_roles_contract_fk
    foreign key (operation_kind, contract_version)
    references private.posting_operation_contracts(
      operation_kind,
      contract_version
    )
    on delete cascade,

  constraint posting_result_roles_role_ck
    check (
      result_role = pg_catalog.lower(pg_catalog.btrim(result_role))
      and pg_catalog.length(result_role) between 1 and 64
      and result_role ~ '^[a-z0-9][a-z0-9._:-]*$'
    ),

  constraint posting_result_roles_version_ck
    check (contract_version > 0),

  constraint posting_result_roles_cardinality_ck
    check (
      min_occurrences >= 0
      and max_occurrences >= min_occurrences
      and max_occurrences <= 256
    )
);

comment on table private.company_currency_accounting_policy is
  'Append-only approved company/currency ledger and settlement precision policy.';
comment on table private.posting_identity_namespaces is
  'Append-only request/source namespace contract versions; latest finalized version controls admission.';
comment on table private.posting_operation_contracts is
  'Append-only operation contract header approved atomically with its result roles.';
comment on table private.posting_result_roles is
  'Immutable result-role children of a finalized posting operation contract.';

create function private.protect_approved_currency_policy_v1()
returns trigger
language plpgsql
security definer
set search_path = pg_catalog
as $function$
declare
  v_last_version integer;
  v_last_effective date;
  v_last_status text;
  v_is_finalization boolean := false;
begin
  if tg_op = 'DELETE'
     and old.policy_status in ('approved', 'retired') then
    raise exception using
      errcode = 'P0001',
      message = 'FINALIZED_CURRENCY_POLICY_DELETE_FORBIDDEN',
      detail = pg_catalog.format('policy_id=%s', old.policy_id);
  end if;

  if tg_op = 'UPDATE'
     and old.policy_status in ('approved', 'retired') then
    if new is distinct from old then
      raise exception using
        errcode = 'P0001',
        message = 'FINALIZED_CURRENCY_POLICY_IMMUTABLE',
        detail = pg_catalog.format('policy_id=%s', old.policy_id);
    end if;
  end if;

  if tg_op = 'INSERT'
     and new.policy_status in ('approved', 'retired') then
    v_is_finalization := true;
  elsif tg_op = 'UPDATE'
        and old.policy_status = 'draft'
        and new.policy_status in ('approved', 'retired') then
    v_is_finalization := true;
  end if;

  if v_is_finalization then
    perform pg_catalog.pg_advisory_xact_lock(
      pg_catalog.hashtextextended(
        new.company_id::text || '|' || new.currency_id::text,
        4429440653951238541
      )
    );

    select
      p.policy_version,
      p.effective_from,
      p.policy_status
    into v_last_version, v_last_effective, v_last_status
    from private.company_currency_accounting_policy p
    where p.company_id = new.company_id
      and p.currency_id = new.currency_id
      and p.policy_status in ('approved', 'retired')
      and p.policy_id <> new.policy_id
    order by p.policy_version desc
    limit 1;

    if v_last_version is not null
       and new.policy_version <= v_last_version then
      raise exception using
        errcode = 'P0001',
        message = 'CURRENCY_POLICY_VERSION_NOT_APPEND_ONLY';
    end if;

    if v_last_effective is not null
       and new.effective_from <= v_last_effective then
      raise exception using
        errcode = 'P0001',
        message = 'CURRENCY_POLICY_EFFECTIVE_DATE_NOT_APPEND_ONLY';
    end if;

    if new.policy_status = 'retired'
       and coalesce(v_last_status, '') <> 'approved' then
      raise exception using
        errcode = 'P0001',
        message = 'CURRENCY_POLICY_RETIRE_WITHOUT_ACTIVE_VERSION';
    end if;
  end if;

  if tg_op = 'DELETE' then
    return old;
  end if;

  return new;
end;
$function$;

create trigger company_currency_policy_protect_trg
before insert or update or delete
on private.company_currency_accounting_policy
for each row
execute function private.protect_approved_currency_policy_v1();

create function private.resolve_company_currency_policy_v1(
  p_company_id uuid,
  p_currency_id uuid,
  p_accounting_date date
)
returns jsonb
language plpgsql
stable
security definer
set search_path = pg_catalog
as $function$
declare
  v_policy private.company_currency_accounting_policy%rowtype;
begin
  if p_company_id is null
     or p_currency_id is null
     or p_accounting_date is null then
    raise exception using
      errcode = '22004',
      message = 'CURRENCY_POLICY_RESOLUTION_INPUT_REQUIRED';
  end if;

  select p.*
  into v_policy
  from private.company_currency_accounting_policy p
  where p.company_id = p_company_id
    and p.currency_id = p_currency_id
    and p.policy_status in ('approved', 'retired')
    and p.effective_from <= p_accounting_date
  order by p.effective_from desc
  limit 1;

  if not found or v_policy.policy_status <> 'approved' then
    raise exception using
      errcode = 'P0001',
      message = 'CURRENCY_POLICY_NOT_FOUND',
      detail = pg_catalog.format(
        'company_id=%s currency_id=%s accounting_date=%s',
        p_company_id,
        p_currency_id,
        p_accounting_date
      );
  end if;

  return pg_catalog.jsonb_build_object(
    'policy_id', v_policy.policy_id,
    'policy_version', v_policy.policy_version,
    'contract_version', v_policy.contract_version,
    'company_id', v_policy.company_id,
    'currency_id', v_policy.currency_id,
    'effective_from', v_policy.effective_from,
    'ledger_scale', v_policy.ledger_scale,
    'settlement_scale', v_policy.settlement_scale,
    'exchange_rate_scale', v_policy.exchange_rate_scale,
    'rounding_mode', v_policy.rounding_mode
  );
end;
$function$;

create function private.protect_posting_identity_namespace_v1()
returns trigger
language plpgsql
security definer
set search_path = pg_catalog
as $function$
declare
  v_last_version integer;
  v_last_status text;
  v_is_finalization boolean := false;
begin
  if tg_op = 'DELETE'
     and old.registry_status in ('approved', 'retired') then
    raise exception using
      errcode = 'P0001',
      message = 'FINALIZED_IDENTITY_NAMESPACE_DELETE_FORBIDDEN';
  end if;

  if tg_op = 'UPDATE'
     and old.registry_status in ('approved', 'retired')
     and new is distinct from old then
    raise exception using
      errcode = 'P0001',
      message = 'FINALIZED_IDENTITY_NAMESPACE_IMMUTABLE';
  end if;

  if tg_op = 'INSERT'
     and new.registry_status in ('approved', 'retired') then
    v_is_finalization := true;
  elsif tg_op = 'UPDATE'
        and old.registry_status = 'draft'
        and new.registry_status in ('approved', 'retired') then
    v_is_finalization := true;
  end if;

  if v_is_finalization then
    perform pg_catalog.pg_advisory_xact_lock(
      pg_catalog.hashtextextended(
        new.key_kind || '|' || new.key_namespace,
        5659562260993320991
      )
    );

    select n.contract_version, n.registry_status
    into v_last_version, v_last_status
    from private.posting_identity_namespaces n
    where n.key_kind = new.key_kind
      and n.key_namespace = new.key_namespace
      and n.registry_status in ('approved', 'retired')
      and (
        n.key_kind,
        n.key_namespace,
        n.contract_version
      ) <> (
        new.key_kind,
        new.key_namespace,
        new.contract_version
      )
    order by n.contract_version desc
    limit 1;

    if v_last_version is not null
       and new.contract_version <= v_last_version then
      raise exception using
        errcode = 'P0001',
        message = 'IDENTITY_NAMESPACE_VERSION_NOT_APPEND_ONLY';
    end if;

    if new.registry_status = 'retired'
       and coalesce(v_last_status, '') <> 'approved' then
      raise exception using
        errcode = 'P0001',
        message = 'IDENTITY_NAMESPACE_RETIRE_WITHOUT_ACTIVE_VERSION';
    end if;
  end if;

  if tg_op = 'DELETE' then
    return old;
  end if;

  return new;
end;
$function$;

create trigger posting_identity_namespaces_protect_trg
before insert or update or delete
on private.posting_identity_namespaces
for each row
execute function private.protect_posting_identity_namespace_v1();

create function private.protect_posting_operation_contract_v1()
returns trigger
language plpgsql
security definer
set search_path = pg_catalog
as $function$
declare
  v_last_version integer;
  v_last_status text;
  v_role_count integer;
  v_total_min integer;
  v_total_max integer;
  v_is_finalization boolean := false;
begin
  if tg_op = 'DELETE'
     and old.contract_status in ('approved', 'retired') then
    raise exception using
      errcode = 'P0001',
      message = 'FINALIZED_OPERATION_CONTRACT_DELETE_FORBIDDEN';
  end if;

  if tg_op = 'UPDATE'
     and old.contract_status in ('approved', 'retired')
     and new is distinct from old then
    raise exception using
      errcode = 'P0001',
      message = 'FINALIZED_OPERATION_CONTRACT_IMMUTABLE';
  end if;

  if tg_op = 'INSERT'
     and new.contract_status in ('approved', 'retired') then
    raise exception using
      errcode = 'P0001',
      message = 'OPERATION_CONTRACT_MUST_FINALIZE_FROM_DRAFT';
  elsif tg_op = 'UPDATE'
        and old.contract_status = 'draft'
        and new.contract_status in ('approved', 'retired') then
    v_is_finalization := true;
  end if;

  if v_is_finalization then
    perform pg_catalog.pg_advisory_xact_lock(
      pg_catalog.hashtextextended(
        new.operation_kind,
        671717409187042953
      )
    );

    select c.contract_version, c.contract_status
    into v_last_version, v_last_status
    from private.posting_operation_contracts c
    where c.operation_kind = new.operation_kind
      and c.contract_status in ('approved', 'retired')
      and c.contract_version <> new.contract_version
    order by c.contract_version desc
    limit 1;

    if v_last_version is not null
       and new.contract_version <= v_last_version then
      raise exception using
        errcode = 'P0001',
        message = 'OPERATION_CONTRACT_VERSION_NOT_APPEND_ONLY';
    end if;

    if new.contract_status = 'retired'
       and coalesce(v_last_status, '') <> 'approved' then
      raise exception using
        errcode = 'P0001',
        message = 'OPERATION_CONTRACT_RETIRE_WITHOUT_ACTIVE_VERSION';
    end if;

    select
      pg_catalog.count(*),
      coalesce(pg_catalog.sum(r.min_occurrences), 0),
      coalesce(pg_catalog.sum(r.max_occurrences), 0)
    into v_role_count, v_total_min, v_total_max
    from private.posting_result_roles r
    where r.operation_kind = new.operation_kind
      and r.contract_version = new.contract_version;

    if new.contract_status = 'approved'
       and (
         v_role_count = 0
         or v_total_min < 1
         or v_total_max > 256
       ) then
      raise exception using
        errcode = 'P0001',
        message = 'OPERATION_CONTRACT_RESULT_ROLE_SET_INVALID';
    end if;

    if new.contract_status = 'retired' and v_role_count <> 0 then
      raise exception using
        errcode = 'P0001',
        message = 'RETIRED_OPERATION_CONTRACT_MUST_HAVE_NO_ROLES';
    end if;
  end if;

  if tg_op = 'DELETE' then
    return old;
  end if;

  return new;
end;
$function$;

create trigger posting_operation_contracts_protect_trg
before insert or update or delete
on private.posting_operation_contracts
for each row
execute function private.protect_posting_operation_contract_v1();

create function private.protect_posting_result_role_v1()
returns trigger
language plpgsql
security definer
set search_path = pg_catalog
as $function$
declare
  v_operation_kind text;
  v_contract_version smallint;
  v_contract_status text;
begin
  if tg_op = 'DELETE' then
    v_operation_kind := old.operation_kind;
    v_contract_version := old.contract_version;
  else
    v_operation_kind := new.operation_kind;
    v_contract_version := new.contract_version;
  end if;

  select c.contract_status
  into v_contract_status
  from private.posting_operation_contracts c
  where c.operation_kind = v_operation_kind
    and c.contract_version = v_contract_version;

  if found and v_contract_status <> 'draft' then
    raise exception using
      errcode = 'P0001',
      message = 'FINALIZED_OPERATION_RESULT_ROLE_IMMUTABLE';
  end if;

  if tg_op = 'DELETE' then
    return old;
  end if;

  return new;
end;
$function$;

create trigger posting_result_roles_protect_trg
before insert or update or delete
on private.posting_result_roles
for each row
execute function private.protect_posting_result_role_v1();

create function private.resolve_posting_identity_namespace_v1(
  p_key_kind text,
  p_key_namespace text,
  p_actor_mode text
)
returns smallint
language plpgsql
stable
security definer
set search_path = pg_catalog
as $function$
declare
  v_contract_version smallint;
  v_registry_status text;
  v_allowed_actor_mode text;
begin
  select
    n.contract_version,
    n.registry_status,
    n.allowed_actor_mode
  into
    v_contract_version,
    v_registry_status,
    v_allowed_actor_mode
  from private.posting_identity_namespaces n
  where n.key_kind = pg_catalog.lower(pg_catalog.btrim(p_key_kind))
    and n.key_namespace = pg_catalog.lower(
      pg_catalog.btrim(p_key_namespace)
    )
    and n.registry_status in ('approved', 'retired')
  order by n.contract_version desc
  limit 1;

  if not found or v_registry_status <> 'approved' then
    raise exception using
      errcode = 'P0001',
      message = 'POSTING_IDENTITY_NAMESPACE_NOT_APPROVED';
  end if;

  if v_allowed_actor_mode <> 'both'
     and v_allowed_actor_mode <> pg_catalog.lower(
       pg_catalog.btrim(p_actor_mode)
     ) then
    raise exception using
      errcode = '42501',
      message = 'POSTING_IDENTITY_ACTOR_MODE_FORBIDDEN';
  end if;

  return v_contract_version;
end;
$function$;

create function private.resolve_posting_operation_contract_v1(
  p_operation_kind text
)
returns smallint
language plpgsql
stable
security definer
set search_path = pg_catalog
as $function$
declare
  v_contract_version smallint;
  v_contract_status text;
begin
  select c.contract_version, c.contract_status
  into v_contract_version, v_contract_status
  from private.posting_operation_contracts c
  where c.operation_kind = pg_catalog.lower(
    pg_catalog.btrim(p_operation_kind)
  )
    and c.contract_status in ('approved', 'retired')
  order by c.contract_version desc
  limit 1;

  if not found or v_contract_status <> 'approved' then
    raise exception using
      errcode = 'P0001',
      message = 'POSTING_OPERATION_KIND_NOT_APPROVED';
  end if;

  return v_contract_version;
end;
$function$;

create function private.validate_posting_result_role_v1(
  p_operation_kind text,
  p_contract_version smallint,
  p_result_role text
)
returns void
language plpgsql
stable
security definer
set search_path = pg_catalog
as $function$
begin
  if not exists (
    select 1
    from private.posting_result_roles r
    join private.posting_operation_contracts c
      on c.operation_kind = r.operation_kind
     and c.contract_version = r.contract_version
    where r.operation_kind = pg_catalog.lower(
      pg_catalog.btrim(p_operation_kind)
    )
      and r.contract_version = p_contract_version
      and r.result_role = pg_catalog.lower(pg_catalog.btrim(p_result_role))
      and c.contract_status = 'approved'
  ) then
    raise exception using
      errcode = 'P0001',
      message = 'POSTING_RESULT_ROLE_NOT_APPROVED';
  end if;
end;
$function$;

revoke all on table private.company_currency_accounting_policy
  from public, anon, authenticated, service_role;
revoke all on table private.posting_identity_namespaces
  from public, anon, authenticated, service_role;
revoke all on table private.posting_operation_contracts
  from public, anon, authenticated, service_role;
revoke all on table private.posting_result_roles
  from public, anon, authenticated, service_role;

revoke all on function private.protect_approved_currency_policy_v1()
  from public, anon, authenticated, service_role;
revoke all on function private.resolve_company_currency_policy_v1(
  uuid, uuid, date
) from public, anon, authenticated, service_role;
revoke all on function private.protect_posting_identity_namespace_v1()
  from public, anon, authenticated, service_role;
revoke all on function private.protect_posting_operation_contract_v1()
  from public, anon, authenticated, service_role;
revoke all on function private.protect_posting_result_role_v1()
  from public, anon, authenticated, service_role;
revoke all on function private.resolve_posting_identity_namespace_v1(
  text, text, text
) from public, anon, authenticated, service_role;
revoke all on function private.resolve_posting_operation_contract_v1(text)
  from public, anon, authenticated, service_role;
revoke all on function private.validate_posting_result_role_v1(
  text, smallint, text
)
  from public, anon, authenticated, service_role;

commit;

-- Exact draft rollback (clone rehearsal only; never use after live callers):
--
-- begin;
-- drop function private.validate_posting_result_role_v1(
--   text, smallint, text
-- );
-- drop function private.resolve_posting_operation_contract_v1(text);
-- drop function private.resolve_posting_identity_namespace_v1(
--   text, text, text
-- );
-- drop trigger posting_result_roles_protect_trg
--   on private.posting_result_roles;
-- drop function private.protect_posting_result_role_v1();
-- drop trigger posting_operation_contracts_protect_trg
--   on private.posting_operation_contracts;
-- drop function private.protect_posting_operation_contract_v1();
-- drop trigger posting_identity_namespaces_protect_trg
--   on private.posting_identity_namespaces;
-- drop function private.protect_posting_identity_namespace_v1();
-- drop function private.resolve_company_currency_policy_v1(uuid, uuid, date);
-- drop trigger company_currency_policy_protect_trg
--   on private.company_currency_accounting_policy;
-- drop function private.protect_approved_currency_policy_v1();
-- drop table private.posting_result_roles;
-- drop table private.posting_operation_contracts;
-- drop table private.posting_identity_namespaces;
-- drop table private.company_currency_accounting_policy;
-- commit;
