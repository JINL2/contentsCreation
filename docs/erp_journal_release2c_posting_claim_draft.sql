-- ERP Journal Release 2C: PostingRequestClaim additive draft
-- Project: atkekzwgukdvucqntryo
-- Status: DRAFT ONLY. DO NOT APPLY TO PRODUCTION.
--
-- Purpose
--   1. Claim request/source identities before journal persistence.
--   2. Return the same journal set for a safe retry.
--   3. Reject the same identity with a different normalized input.
--   4. Retain identity independently from journal soft-delete/cancellation.
--   5. Retain the original execution-plan hash separately from idempotency.
--
-- Preconditions
--   - private schema exists and is owned by the migration owner.
--   - pgcrypto exists in schema extensions.
--   - public.companies(company_id) and public.journal_entries(journal_id) are UUID PKs.
--   - Release 2B policy/identity/result-role registries are installed and
--     approved seed data exists for the cohort being migrated.
--   - the trusted canonical writer supplies a server-normalized command.
--
-- Important
--   - This migration is additive. It does not alter journal_type,
--     journal_detail_type, current RPC signatures, or existing journal indexes.
--   - The helpers are private implementation details. Public/API roles receive
--     no direct EXECUTE or table privileges.
--   - A claim and all result journals must commit in one transaction.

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
      message = 'POSTING_CLAIM_PRIVATE_SCHEMA_MISSING';
  end if;

  if to_regclass('private.posting_identity_namespaces') is null
     or to_regclass('private.posting_operation_contracts') is null
     or to_regclass('private.posting_result_roles') is null
     or to_regprocedure(
       'private.resolve_posting_identity_namespace_v1(text,text,text)'
     ) is null
     or to_regprocedure(
       'private.resolve_posting_operation_contract_v1(text)'
     ) is null then
    raise exception using
      errcode = 'P0001',
      message = 'POSTING_CLAIM_RELEASE2B_REGISTRY_MISSING';
  end if;

  if not exists (
    select 1
    from pg_catalog.pg_extension e
    join pg_catalog.pg_namespace n on n.oid = e.extnamespace
    where e.extname = 'pgcrypto'
      and n.nspname = 'extensions'
  ) then
    raise exception using
      errcode = 'P0001',
      message = 'POSTING_CLAIM_PGCRYPTO_LOCATION_MISMATCH';
  end if;

  select pg_catalog.string_agg(object_name, ', ' order by object_name)
  into v_conflicts
  from (
    select pg_catalog.format('%I.%I', n.nspname, c.relname) as object_name
    from pg_catalog.pg_class c
    join pg_catalog.pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'private'
      and c.relname in (
        'posting_claims',
        'posting_claim_keys',
        'posting_claim_journals'
      )

    union all

    select p.oid::pg_catalog.regprocedure::text
    from pg_catalog.pg_proc p
    join pg_catalog.pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'private'
      and p.proname in (
        'claim_posting_identity_v1',
        'complete_posting_claim_v1',
        'protect_posting_claim_v1',
        'protect_posting_claim_child_v1',
        'assert_posting_claim_consistency_v1'
      )
  ) conflicts;

  if v_conflicts is not null then
    raise exception using
      errcode = 'P0001',
      message = 'POSTING_CLAIM_OBJECT_CONFLICT',
      detail = v_conflicts;
  end if;
end;
$migration_guard$;

create table private.posting_claims (
  claim_id uuid primary key default extensions.gen_random_uuid(),
  company_id uuid not null,
  operation_kind text not null,
  operation_contract_version smallint not null,
  actor_mode text not null,
  actor_id uuid,
  actor_principal text not null,
  input_hash_version smallint not null,
  input_hash bytea not null,
  plan_hash_version smallint not null,
  execution_plan_hash bytea not null,
  identity_set_hash bytea not null,
  claim_state text not null default 'claimed',
  created_at timestamptz not null default pg_catalog.clock_timestamp(),
  committed_at timestamptz,

  constraint posting_claims_company_fk
    foreign key (company_id)
    references public.companies(company_id),

  constraint posting_claims_operation_contract_fk
    foreign key (operation_kind, operation_contract_version)
    references private.posting_operation_contracts(
      operation_kind,
      contract_version
    ),

  constraint posting_claims_claim_company_uq
    unique (claim_id, company_id),

  constraint posting_claims_actor_mode_ck
    check (actor_mode in ('user', 'system')),

  constraint posting_claims_operation_kind_ck
    check (
      operation_kind = pg_catalog.lower(pg_catalog.btrim(operation_kind))
      and pg_catalog.length(operation_kind) between 1 and 128
      and operation_kind ~ '^[a-z0-9][a-z0-9._:-]*$'
    ),

  constraint posting_claims_operation_contract_version_ck
    check (operation_contract_version > 0),

  constraint posting_claims_actor_ck
    check (
      (actor_mode = 'user' and actor_id is not null)
      or actor_mode = 'system'
    ),

  constraint posting_claims_actor_principal_ck
    check (
      pg_catalog.length(pg_catalog.btrim(actor_principal)) between 1 and 128
    ),

  constraint posting_claims_input_hash_version_ck
    check (input_hash_version > 0),

  constraint posting_claims_input_hash_ck
    check (pg_catalog.octet_length(input_hash) = 32),

  constraint posting_claims_plan_hash_version_ck
    check (plan_hash_version > 0),

  constraint posting_claims_execution_plan_hash_ck
    check (pg_catalog.octet_length(execution_plan_hash) = 32),

  constraint posting_claims_identity_hash_ck
    check (pg_catalog.octet_length(identity_set_hash) = 32),

  constraint posting_claims_state_ck
    check (claim_state in ('claimed', 'committed')),

  constraint posting_claims_state_time_ck
    check (
      (claim_state = 'claimed' and committed_at is null)
      or
      (
        claim_state = 'committed'
        and committed_at is not null
        and committed_at >= created_at
      )
    )
);

create table private.posting_claim_keys (
  claim_id uuid not null,
  company_id uuid not null,
  key_kind text not null,
  key_namespace text not null,
  namespace_contract_version smallint not null,
  key_value uuid not null,
  created_at timestamptz not null default pg_catalog.clock_timestamp(),

  constraint posting_claim_keys_pk
    primary key (company_id, key_kind, key_namespace, key_value),

  constraint posting_claim_keys_claim_fk
    foreign key (claim_id, company_id)
    references private.posting_claims(claim_id, company_id)
    on delete restrict,

  constraint posting_claim_keys_claim_key_uq
    unique (claim_id, key_kind, key_namespace, key_value),

  constraint posting_claim_keys_namespace_contract_fk
    foreign key (
      key_kind,
      key_namespace,
      namespace_contract_version
    )
    references private.posting_identity_namespaces(
      key_kind,
      key_namespace,
      contract_version
    ),

  constraint posting_claim_keys_kind_ck
    check (key_kind in ('request', 'source')),

  constraint posting_claim_keys_namespace_ck
    check (
      key_namespace = pg_catalog.lower(pg_catalog.btrim(key_namespace))
      and pg_catalog.length(key_namespace) between 1 and 128
      and key_namespace ~ '^[a-z0-9][a-z0-9._:-]*$'
    ),

  constraint posting_claim_keys_namespace_version_ck
    check (namespace_contract_version > 0)
);

create index posting_claim_keys_claim_idx
  on private.posting_claim_keys (claim_id);

create table private.posting_claim_journals (
  claim_id uuid not null,
  journal_company_id uuid not null,
  journal_id uuid not null,
  result_role text not null,
  result_ordinal integer not null,
  created_at timestamptz not null default pg_catalog.clock_timestamp(),

  constraint posting_claim_journals_pk
    primary key (claim_id, result_role, result_ordinal),

  constraint posting_claim_journals_claim_fk
    foreign key (claim_id)
    references private.posting_claims(claim_id)
    on delete restrict,

  constraint posting_claim_journals_company_fk
    foreign key (journal_company_id)
    references public.companies(company_id),

  constraint posting_claim_journals_journal_fk
    foreign key (journal_id)
    references public.journal_entries(journal_id)
    on delete restrict,

  constraint posting_claim_journals_claim_journal_uq
    unique (claim_id, journal_id),

  constraint posting_claim_journals_role_ck
    check (
      result_role = pg_catalog.lower(pg_catalog.btrim(result_role))
      and pg_catalog.length(result_role) between 1 and 64
      and result_role ~ '^[a-z0-9][a-z0-9._:-]*$'
    ),

  constraint posting_claim_journals_ordinal_ck
    check (result_ordinal >= 0)
);

create index posting_claim_journals_journal_idx
  on private.posting_claim_journals (journal_id);

comment on table private.posting_claims is
  'Append-retained aggregate that claims posting request/source identities.';
comment on table private.posting_claim_keys is
  'Unique request and business-source identities attached to one posting claim.';
comment on table private.posting_claim_journals is
  'Ordered, role-labelled journals produced by one atomic posting claim.';

create function private.protect_posting_claim_v1()
returns trigger
language plpgsql
security definer
set search_path = pg_catalog
as $function$
begin
  if tg_op = 'DELETE' then
    raise exception using
      errcode = 'P0001',
      message = 'POSTING_CLAIM_DELETE_FORBIDDEN';
  end if;

  if old.claim_state = 'committed' and new is distinct from old then
    raise exception using
      errcode = 'P0001',
      message = 'COMMITTED_POSTING_CLAIM_IMMUTABLE';
  end if;

  if (
    new.claim_id,
    new.company_id,
    new.operation_kind,
    new.operation_contract_version,
    new.actor_mode,
    new.actor_id,
    new.actor_principal,
    new.input_hash_version,
    new.input_hash,
    new.plan_hash_version,
    new.execution_plan_hash,
    new.identity_set_hash,
    new.created_at
  ) is distinct from (
    old.claim_id,
    old.company_id,
    old.operation_kind,
    old.operation_contract_version,
    old.actor_mode,
    old.actor_id,
    old.actor_principal,
    old.input_hash_version,
    old.input_hash,
    old.plan_hash_version,
    old.execution_plan_hash,
    old.identity_set_hash,
    old.created_at
  ) then
    raise exception using
      errcode = 'P0001',
      message = 'POSTING_CLAIM_IDENTITY_IMMUTABLE';
  end if;

  if old.claim_state <> 'claimed'
     or new.claim_state <> 'committed'
     or old.committed_at is not null
     or new.committed_at is null then
    raise exception using
      errcode = 'P0001',
      message = 'POSTING_CLAIM_STATE_TRANSITION_INVALID';
  end if;

  return new;
end;
$function$;

create trigger posting_claims_protect_trg
before update or delete
on private.posting_claims
for each row
execute function private.protect_posting_claim_v1();

create function private.protect_posting_claim_child_v1()
returns trigger
language plpgsql
security definer
set search_path = pg_catalog
as $function$
declare
  v_claim_id uuid;
  v_claim_state text;
begin
  if tg_op <> 'INSERT' then
    raise exception using
      errcode = 'P0001',
      message = 'POSTING_CLAIM_CHILD_IMMUTABLE';
  end if;

  v_claim_id := new.claim_id;

  select c.claim_state
  into v_claim_state
  from private.posting_claims c
  where c.claim_id = v_claim_id
  for key share;

  if not found or v_claim_state <> 'claimed' then
    raise exception using
      errcode = 'P0001',
      message = 'POSTING_CLAIM_CHILD_INSERT_STATE_INVALID';
  end if;

  return new;
end;
$function$;

create trigger posting_claim_keys_protect_trg
before insert or update or delete
on private.posting_claim_keys
for each row
execute function private.protect_posting_claim_child_v1();

create trigger posting_claim_journals_protect_trg
before insert or update or delete
on private.posting_claim_journals
for each row
execute function private.protect_posting_claim_child_v1();

create function private.assert_posting_claim_consistency_v1()
returns trigger
language plpgsql
security definer
set search_path = pg_catalog
as $function$
declare
  v_claim_id uuid;
  v_state text;
  v_committed_at timestamptz;
begin
  if tg_op = 'DELETE' then
    v_claim_id := old.claim_id;
  else
    v_claim_id := new.claim_id;
  end if;

  select c.claim_state, c.committed_at
  into v_state, v_committed_at
  from private.posting_claims c
  where c.claim_id = v_claim_id;

  -- A cascaded owner-only deletion has no remaining aggregate to validate.
  if not found then
    return null;
  end if;

  if v_state <> 'committed' or v_committed_at is null then
    raise exception using
      errcode = 'P0001',
      message = 'POSTING_CLAIM_INCOMPLETE_AT_COMMIT',
      detail = pg_catalog.format('claim_id=%s state=%s', v_claim_id, v_state);
  end if;

  if not exists (
    select 1
    from private.posting_claim_journals j
    where j.claim_id = v_claim_id
  ) then
    raise exception using
      errcode = 'P0001',
      message = 'POSTING_CLAIM_RESULT_MISSING_AT_COMMIT',
      detail = pg_catalog.format('claim_id=%s', v_claim_id);
  end if;

  return null;
end;
$function$;

create constraint trigger posting_claims_consistency_ct
after insert or update on private.posting_claims
deferrable initially deferred
for each row
execute function private.assert_posting_claim_consistency_v1();

create constraint trigger posting_claim_journals_consistency_ct
after insert or update or delete on private.posting_claim_journals
deferrable initially deferred
for each row
execute function private.assert_posting_claim_consistency_v1();

create function private.claim_posting_identity_v1(
  p_company_id uuid,
  p_operation_kind text,
  p_actor_mode text,
  p_actor_id uuid,
  p_actor_principal text,
  p_input_hash_version smallint,
  p_normalized_input jsonb,
  p_plan_hash_version smallint,
  p_execution_plan jsonb,
  p_keys jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = pg_catalog
as $function$
declare
  v_operation_kind text := pg_catalog.lower(
    pg_catalog.btrim(p_operation_kind)
  );
  v_actor_mode text := pg_catalog.lower(pg_catalog.btrim(p_actor_mode));
  v_actor_principal text := pg_catalog.btrim(p_actor_principal);
  v_operation_contract_version smallint;
  v_keys jsonb;
  v_input_key_count integer;
  v_key_count integer;
  v_input_hash bytea;
  v_execution_plan_hash bytea;
  v_identity_set_hash bytea;
  v_claim_ids uuid[];
  v_claim_id uuid;
  v_claim private.posting_claims%rowtype;
  v_key record;
  v_journal_ids uuid[];
begin
  if p_company_id is null then
    raise exception using
      errcode = '22004',
      message = 'POSTING_COMPANY_REQUIRED';
  end if;

  if v_operation_kind is null
     or pg_catalog.length(v_operation_kind) not between 1 and 128
     or v_operation_kind !~ '^[a-z0-9][a-z0-9._:-]*$' then
    raise exception using
      errcode = '22023',
      message = 'POSTING_OPERATION_KIND_INVALID';
  end if;

  if v_actor_mode is null
     or v_actor_mode not in ('user', 'system')
     or (v_actor_mode = 'user' and p_actor_id is null)
     or v_actor_principal is null
     or pg_catalog.length(v_actor_principal) not between 1 and 128 then
    raise exception using
      errcode = '22023',
      message = 'POSTING_ACTOR_INVALID';
  end if;

  if p_input_hash_version is null or p_input_hash_version <= 0 then
    raise exception using
      errcode = '22023',
      message = 'POSTING_INPUT_HASH_VERSION_INVALID';
  end if;

  if p_normalized_input is null
     or pg_catalog.jsonb_typeof(p_normalized_input) <> 'object' then
    raise exception using
      errcode = '22023',
      message = 'POSTING_NORMALIZED_INPUT_INVALID';
  end if;

  if p_plan_hash_version is null or p_plan_hash_version <= 0 then
    raise exception using
      errcode = '22023',
      message = 'POSTING_PLAN_HASH_VERSION_INVALID';
  end if;

  if p_execution_plan is null
     or pg_catalog.jsonb_typeof(p_execution_plan) <> 'object' then
    raise exception using
      errcode = '22023',
      message = 'POSTING_EXECUTION_PLAN_INVALID';
  end if;

  if p_keys is null or pg_catalog.jsonb_typeof(p_keys) <> 'array' then
    raise exception using
      errcode = '22023',
      message = 'POSTING_KEYS_INVALID';
  end if;

  v_input_key_count := pg_catalog.jsonb_array_length(p_keys);

  if v_input_key_count not between 1 and 8 then
    raise exception using
      errcode = '22023',
      message = 'POSTING_KEY_COUNT_INVALID';
  end if;

  begin
    select pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'kind', k.key_kind,
        'namespace', k.key_namespace,
        'value', k.key_value
      )
      order by k.key_kind, k.key_namespace, k.key_value
    )
    into v_keys
    from (
      select distinct
        pg_catalog.lower(pg_catalog.btrim(x.kind)) as key_kind,
        pg_catalog.lower(pg_catalog.btrim(x.namespace)) as key_namespace,
        x.value::uuid as key_value
      from pg_catalog.jsonb_to_recordset(p_keys)
        as x(kind text, namespace text, value text)
    ) k;
  exception
    when invalid_text_representation then
      raise exception using
        errcode = '22023',
        message = 'POSTING_KEY_UUID_INVALID';
  end;

  select pg_catalog.count(*)
  into v_key_count
  from pg_catalog.jsonb_to_recordset(v_keys)
    as x(kind text, namespace text, value uuid);

  if v_key_count <> v_input_key_count then
    raise exception using
      errcode = '22023',
      message = 'POSTING_KEYS_DUPLICATE';
  end if;

  if exists (
    select 1
    from pg_catalog.jsonb_to_recordset(v_keys)
      as x(kind text, namespace text, value uuid)
    where x.kind is null
       or x.namespace is null
       or x.value is null
       or x.kind not in ('request', 'source')
       or pg_catalog.length(x.namespace) not between 1 and 128
       or x.namespace !~ '^[a-z0-9][a-z0-9._:-]*$'
  ) then
    raise exception using
      errcode = '22023',
      message = 'POSTING_KEY_SEMANTICS_INVALID';
  end if;

  -- p_normalized_input contains stable business intent and server-derived
  -- actor. p_execution_plan additionally contains resolved period,
  -- classification, currency policy, normalized journals, and domain effects.
  -- A policy change may alter the plan hash but must not make an unchanged
  -- historical retry conflict.
  v_input_hash := extensions.digest(
    pg_catalog.convert_to(p_normalized_input::text, 'UTF8'),
    'sha256'
  );

  v_execution_plan_hash := extensions.digest(
    pg_catalog.convert_to(p_execution_plan::text, 'UTF8'),
    'sha256'
  );

  v_identity_set_hash := extensions.digest(
    pg_catalog.convert_to(v_keys::text, 'UTF8'),
    'sha256'
  );

  -- Early serialization. The unique PK on posting_claim_keys remains the
  -- correctness boundary even if two different keys hash to the same bigint.
  for v_key in
    select pg_catalog.concat_ws(
      '|',
      p_company_id::text,
      x.kind,
      x.namespace,
      x.value::text
    ) as lock_text
    from pg_catalog.jsonb_to_recordset(v_keys)
      as x(kind text, namespace text, value uuid)
    order by 1
  loop
    perform pg_catalog.pg_advisory_xact_lock(
      pg_catalog.hashtextextended(v_key.lock_text, 2459565876494606882)
    );
  end loop;

  select pg_catalog.array_agg(distinct k.claim_id order by k.claim_id)
  into v_claim_ids
  from private.posting_claim_keys k
  where k.company_id = p_company_id
    and exists (
      select 1
      from pg_catalog.jsonb_to_recordset(v_keys)
        as x(kind text, namespace text, value uuid)
      where x.kind = k.key_kind
        and x.namespace = k.key_namespace
        and x.value = k.key_value
    );

  if coalesce(pg_catalog.array_length(v_claim_ids, 1), 0) > 1 then
    raise exception using
      errcode = 'P0001',
      message = 'POSTING_IDENTITY_SPLIT_BRAIN',
      detail = pg_catalog.array_to_string(v_claim_ids, ',');
  end if;

  if coalesce(pg_catalog.array_length(v_claim_ids, 1), 0) = 1 then
    v_claim_id := v_claim_ids[1];

    select c.*
    into v_claim
    from private.posting_claims c
    where c.claim_id = v_claim_id
    for update;

    if v_claim.identity_set_hash <> v_identity_set_hash then
      raise exception using
        errcode = 'P0001',
        message = 'POSTING_IDENTITY_SET_CONFLICT',
        detail = pg_catalog.format('claim_id=%s', v_claim_id);
    end if;

    if v_claim.operation_kind <> v_operation_kind then
      raise exception using
        errcode = 'P0001',
        message = 'POSTING_OPERATION_KIND_CONFLICT',
        detail = pg_catalog.format('claim_id=%s', v_claim_id);
    end if;

    if v_claim.input_hash_version <> p_input_hash_version
       or v_claim.input_hash <> v_input_hash then
      raise exception using
        errcode = 'P0001',
        message = 'IDEMPOTENCY_PAYLOAD_CONFLICT',
        detail = pg_catalog.format('claim_id=%s', v_claim_id);
    end if;

    if v_claim.claim_state <> 'committed' then
      raise exception using
        errcode = 'P0001',
        message = 'IDEMPOTENCY_IN_PROGRESS',
        detail = pg_catalog.format('claim_id=%s', v_claim_id);
    end if;

    select pg_catalog.array_agg(j.journal_id order by j.result_role, j.result_ordinal)
    into v_journal_ids
    from private.posting_claim_journals j
    where j.claim_id = v_claim_id;

    return pg_catalog.jsonb_build_object(
      'claim_id', v_claim_id,
      'operation_kind', v_claim.operation_kind,
      'operation_contract_version',
        v_claim.operation_contract_version,
      'is_replay', true,
      'claim_state', v_claim.claim_state,
      'execution_plan_matches',
        v_claim.plan_hash_version = p_plan_hash_version
        and v_claim.execution_plan_hash = v_execution_plan_hash,
      'journal_ids', pg_catalog.to_jsonb(v_journal_ids)
    );
  end if;

  -- Current registry admission applies only to a new claim. A historical
  -- committed retry must remain replayable after a namespace or operation is
  -- retired, and is governed by the contract versions snapshotted on its rows.
  v_operation_contract_version :=
    private.resolve_posting_operation_contract_v1(v_operation_kind);

  for v_key in
    select x.kind, x.namespace
    from pg_catalog.jsonb_to_recordset(v_keys)
      as x(kind text, namespace text, value uuid)
  loop
    perform private.resolve_posting_identity_namespace_v1(
      v_key.kind,
      v_key.namespace,
      v_actor_mode
    );
  end loop;

  insert into private.posting_claims (
    company_id,
    operation_kind,
    operation_contract_version,
    actor_mode,
    actor_id,
    actor_principal,
    input_hash_version,
    input_hash,
    plan_hash_version,
    execution_plan_hash,
    identity_set_hash
  )
  values (
    p_company_id,
    v_operation_kind,
    v_operation_contract_version,
    v_actor_mode,
    p_actor_id,
    v_actor_principal,
    p_input_hash_version,
    v_input_hash,
    p_plan_hash_version,
    v_execution_plan_hash,
    v_identity_set_hash
  )
  returning claim_id into v_claim_id;

  insert into private.posting_claim_keys (
    claim_id,
    company_id,
    key_kind,
    key_namespace,
    namespace_contract_version,
    key_value
  )
  select
    v_claim_id,
    p_company_id,
    x.kind,
    x.namespace,
    private.resolve_posting_identity_namespace_v1(
      x.kind,
      x.namespace,
      v_actor_mode
    ),
    x.value
  from pg_catalog.jsonb_to_recordset(v_keys)
    as x(kind text, namespace text, value uuid);

  return pg_catalog.jsonb_build_object(
    'claim_id', v_claim_id,
    'operation_kind', v_operation_kind,
    'operation_contract_version', v_operation_contract_version,
    'is_replay', false,
    'claim_state', 'claimed',
    'execution_plan_matches', true,
    'journal_ids', '[]'::jsonb
  );
end;
$function$;

create function private.complete_posting_claim_v1(
  p_claim_id uuid,
  p_results jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = pg_catalog
as $function$
declare
  v_claim private.posting_claims%rowtype;
  v_results jsonb;
  v_existing_results jsonb;
  v_input_count integer;
  v_result_count integer;
begin
  if p_claim_id is null then
    raise exception using
      errcode = '22004',
      message = 'POSTING_CLAIM_ID_REQUIRED';
  end if;

  if p_results is null or pg_catalog.jsonb_typeof(p_results) <> 'array' then
    raise exception using
      errcode = '22023',
      message = 'POSTING_RESULTS_INVALID';
  end if;

  v_input_count := pg_catalog.jsonb_array_length(p_results);

  if v_input_count not between 1 and 256 then
    raise exception using
      errcode = '22023',
      message = 'POSTING_RESULT_COUNT_INVALID';
  end if;

  begin
    select pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'journal_id', r.journal_id,
        'result_role', r.result_role,
        'result_ordinal', r.result_ordinal
      )
      order by r.result_role, r.result_ordinal, r.journal_id
    )
    into v_results
    from (
      select distinct
        x.journal_id::uuid as journal_id,
        pg_catalog.lower(pg_catalog.btrim(x.result_role)) as result_role,
        x.result_ordinal
      from pg_catalog.jsonb_to_recordset(p_results)
        as x(journal_id text, result_role text, result_ordinal integer)
    ) r;
  exception
    when invalid_text_representation then
      raise exception using
        errcode = '22023',
        message = 'POSTING_RESULT_JOURNAL_UUID_INVALID';
  end;

  select pg_catalog.count(*)
  into v_result_count
  from pg_catalog.jsonb_to_recordset(v_results)
    as x(journal_id uuid, result_role text, result_ordinal integer);

  if v_result_count <> v_input_count then
    raise exception using
      errcode = '22023',
      message = 'POSTING_RESULTS_DUPLICATE';
  end if;

  if exists (
    select 1
    from pg_catalog.jsonb_to_recordset(v_results)
      as x(journal_id uuid, result_role text, result_ordinal integer)
    where x.journal_id is null
       or x.result_role is null
       or pg_catalog.length(x.result_role) not between 1 and 64
       or x.result_role !~ '^[a-z0-9][a-z0-9._:-]*$'
       or x.result_ordinal is null
       or x.result_ordinal < 0
  ) then
    raise exception using
      errcode = '22023',
      message = 'POSTING_RESULT_SEMANTICS_INVALID';
  end if;

  if exists (
    select 1
    from pg_catalog.jsonb_to_recordset(v_results)
      as x(journal_id uuid, result_role text, result_ordinal integer)
    group by x.result_role, x.result_ordinal
    having pg_catalog.count(*) > 1
  ) then
    raise exception using
      errcode = '22023',
      message = 'POSTING_RESULT_POSITION_DUPLICATE';
  end if;

  if exists (
    select 1
    from pg_catalog.jsonb_to_recordset(v_results)
      as x(journal_id uuid, result_role text, result_ordinal integer)
    group by x.journal_id
    having pg_catalog.count(*) > 1
  ) then
    raise exception using
      errcode = '22023',
      message = 'POSTING_RESULT_JOURNAL_DUPLICATE';
  end if;

  select c.*
  into v_claim
  from private.posting_claims c
  where c.claim_id = p_claim_id
  for update;

  if not found then
    raise exception using
      errcode = 'P0002',
      message = 'POSTING_CLAIM_NOT_FOUND';
  end if;

  if exists (
    select 1
    from pg_catalog.jsonb_to_recordset(v_results)
      as x(journal_id uuid, result_role text, result_ordinal integer)
    left join public.journal_entries je
      on je.journal_id = x.journal_id
    where je.journal_id is null
       or je.is_deleted
  ) then
    raise exception using
      errcode = '23503',
      message = 'POSTING_RESULT_JOURNAL_INVALID';
  end if;

  if exists (
    select 1
    from pg_catalog.jsonb_to_recordset(v_results)
      as x(journal_id uuid, result_role text, result_ordinal integer)
    left join private.posting_result_roles r
      on r.operation_kind = v_claim.operation_kind
     and r.contract_version = v_claim.operation_contract_version
     and r.result_role = x.result_role
    where r.result_role is null
  ) then
    raise exception using
      errcode = 'P0001',
      message = 'POSTING_RESULT_ROLE_NOT_APPROVED';
  end if;

  if exists (
    select 1
    from private.posting_result_roles r
    left join lateral (
      select pg_catalog.count(*) AS occurrence_count
      from pg_catalog.jsonb_to_recordset(v_results)
        as x(journal_id uuid, result_role text, result_ordinal integer)
      where x.result_role = r.result_role
    ) actual on true
    where r.operation_kind = v_claim.operation_kind
      and r.contract_version = v_claim.operation_contract_version
      and actual.occurrence_count not between
        r.min_occurrences and r.max_occurrences
  ) then
    raise exception using
      errcode = 'P0001',
      message = 'POSTING_RESULT_ROLE_CARDINALITY_INVALID';
  end if;

  if exists (
    select 1
    from pg_catalog.jsonb_to_recordset(v_results)
      as x(journal_id uuid, result_role text, result_ordinal integer)
    join public.journal_entries je on je.journal_id = x.journal_id
    join private.posting_result_roles r
      on r.operation_kind = v_claim.operation_kind
     and r.contract_version = v_claim.operation_contract_version
     and r.result_role = x.result_role
    where je.company_id <> v_claim.company_id
      and not r.allow_cross_company
  ) then
    raise exception using
      errcode = '42501',
      message = 'POSTING_RESULT_CROSS_COMPANY_FORBIDDEN';
  end if;

  if v_claim.claim_state = 'committed' then
    select coalesce(
      pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_object(
          'journal_id', j.journal_id,
          'result_role', j.result_role,
          'result_ordinal', j.result_ordinal
        )
        order by j.result_role, j.result_ordinal, j.journal_id
      ),
      '[]'::jsonb
    )
    into v_existing_results
    from private.posting_claim_journals j
    where j.claim_id = p_claim_id;

    if v_existing_results <> v_results then
      raise exception using
        errcode = 'P0001',
        message = 'POSTING_RESULT_REPLAY_CONFLICT',
        detail = pg_catalog.format('claim_id=%s', p_claim_id);
    end if;

    return pg_catalog.jsonb_build_object(
      'claim_id', p_claim_id,
      'operation_kind', v_claim.operation_kind,
      'operation_contract_version',
        v_claim.operation_contract_version,
      'is_replay', true,
      'claim_state', 'committed',
      'journal_ids', (
        select pg_catalog.jsonb_agg(x.journal_id order by x.result_role, x.result_ordinal)
        from pg_catalog.jsonb_to_recordset(v_results)
          as x(journal_id uuid, result_role text, result_ordinal integer)
      )
    );
  end if;

  insert into private.posting_claim_journals (
    claim_id,
    journal_company_id,
    journal_id,
    result_role,
    result_ordinal
  )
  select
    p_claim_id,
    je.company_id,
    x.journal_id,
    x.result_role,
    x.result_ordinal
  from pg_catalog.jsonb_to_recordset(v_results)
    as x(journal_id uuid, result_role text, result_ordinal integer)
  join public.journal_entries je on je.journal_id = x.journal_id;

  update private.posting_claims c
  set
    claim_state = 'committed',
    committed_at = pg_catalog.clock_timestamp()
  where c.claim_id = p_claim_id;

  return pg_catalog.jsonb_build_object(
    'claim_id', p_claim_id,
    'operation_kind', v_claim.operation_kind,
    'operation_contract_version',
      v_claim.operation_contract_version,
    'is_replay', false,
    'claim_state', 'committed',
    'journal_ids', (
      select pg_catalog.jsonb_agg(x.journal_id order by x.result_role, x.result_ordinal)
      from pg_catalog.jsonb_to_recordset(v_results)
        as x(journal_id uuid, result_role text, result_ordinal integer)
    )
  );
end;
$function$;

revoke all on table private.posting_claims
  from public, anon, authenticated, service_role;
revoke all on table private.posting_claim_keys
  from public, anon, authenticated, service_role;
revoke all on table private.posting_claim_journals
  from public, anon, authenticated, service_role;

revoke all on function private.assert_posting_claim_consistency_v1()
  from public, anon, authenticated, service_role;
revoke all on function private.protect_posting_claim_v1()
  from public, anon, authenticated, service_role;
revoke all on function private.protect_posting_claim_child_v1()
  from public, anon, authenticated, service_role;
revoke all on function private.claim_posting_identity_v1(
  uuid, text, text, uuid, text, smallint, jsonb, smallint, jsonb, jsonb
) from public, anon, authenticated, service_role;
revoke all on function private.complete_posting_claim_v1(uuid, jsonb)
  from public, anon, authenticated, service_role;

commit;

-- Exact draft rollback (clone rehearsal only; never use after live callers exist):
--
-- begin;
-- drop function private.complete_posting_claim_v1(uuid, jsonb);
-- drop function private.claim_posting_identity_v1(
--   uuid, text, text, uuid, text, smallint, jsonb, smallint, jsonb, jsonb
-- );
-- drop trigger posting_claim_journals_consistency_ct
--   on private.posting_claim_journals;
-- drop trigger posting_claims_consistency_ct on private.posting_claims;
-- drop function private.assert_posting_claim_consistency_v1();
-- drop trigger posting_claim_journals_protect_trg
--   on private.posting_claim_journals;
-- drop trigger posting_claim_keys_protect_trg
--   on private.posting_claim_keys;
-- drop function private.protect_posting_claim_child_v1();
-- drop trigger posting_claims_protect_trg on private.posting_claims;
-- drop function private.protect_posting_claim_v1();
-- drop table private.posting_claim_journals;
-- drop table private.posting_claim_keys;
-- drop table private.posting_claims;
-- commit;
