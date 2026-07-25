\set ON_ERROR_STOP on
\pset tuples_only on
\pset format unaligned

insert into private.posting_identity_namespaces (
  key_kind,
  key_namespace,
  contract_version,
  owner_module,
  allowed_actor_mode,
  retention_class,
  registry_status,
  approved_by,
  approved_at
)
values (
  'request',
  'manual.test',
  1,
  'journal',
  'both',
  'permanent',
  'approved',
  'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
  pg_catalog.clock_timestamp()
);

insert into private.posting_operation_contracts (
  operation_kind,
  contract_version,
  owner_module
)
values ('manual.post', 1, 'journal');

insert into private.posting_result_roles (
  operation_kind,
  contract_version,
  result_role,
  min_occurrences,
  max_occurrences
)
values ('manual.post', 1, 'journal', 1, 1);

update private.posting_operation_contracts
set
  contract_status = 'approved',
  approved_by = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
  approved_at = pg_catalog.clock_timestamp()
where operation_kind = 'manual.post'
  and contract_version = 1;

do $test$
begin
  begin
    update private.posting_identity_namespaces
    set owner_module = 'mutated'
    where key_kind = 'request'
      and key_namespace = 'manual.test'
      and contract_version = 1;

    raise exception 'TEST_EXPECTED_FINALIZED_NAMESPACE_IMMUTABLE';
  exception
    when sqlstate 'P0001' then
      if sqlerrm <> 'FINALIZED_IDENTITY_NAMESPACE_IMMUTABLE' then
        raise;
      end if;
  end;

  begin
    update private.posting_result_roles
    set max_occurrences = 2
    where operation_kind = 'manual.post'
      and contract_version = 1
      and result_role = 'journal';

    raise exception 'TEST_EXPECTED_FINALIZED_ROLE_IMMUTABLE';
  exception
    when sqlstate 'P0001' then
      if sqlerrm <> 'FINALIZED_OPERATION_RESULT_ROLE_IMMUTABLE' then
        raise;
      end if;
  end;
end
$test$;

select 'registry_immutability=pass';

do $test$
begin
  begin
    perform private.claim_posting_identity_v1(
      '44444444-4444-4444-8444-444444444444',
      'manual.post',
      'user',
      '33333333-3333-4333-8333-333333333333',
      'auth.uid',
      1::smallint,
      '{"schema_version":1,"intent":"incomplete"}'::jsonb,
      1::smallint,
      '{"policy_version":1,"journals":1}'::jsonb,
      '[
        {
          "kind":"request",
          "namespace":"manual.test",
          "value":"66666666-6666-4666-8666-666666666666"
        }
      ]'::jsonb
    );

    execute 'set constraints all immediate';
    raise exception 'TEST_EXPECTED_INCOMPLETE_CLAIM_REJECTED';
  exception
    when sqlstate 'P0001' then
      if sqlerrm <> 'POSTING_CLAIM_INCOMPLETE_AT_COMMIT' then
        raise;
      end if;
  end;
end
$test$;

select
  case when not exists (
    select 1
    from private.posting_claim_keys
    where key_value = '66666666-6666-4666-8666-666666666666'
  )
  then 'incomplete_claim_atomic_rollback=pass'
  else 'incomplete_claim_atomic_rollback=fail'
  end;

begin;

select (
  private.claim_posting_identity_v1(
    '44444444-4444-4444-8444-444444444444',
    'manual.post',
    'user',
    '33333333-3333-4333-8333-333333333333',
    'auth.uid',
    1::smallint,
    '{"schema_version":1,"intent":"alpha"}'::jsonb,
    1::smallint,
    '{"policy_version":1,"journals":1}'::jsonb,
    '[
      {
        "kind":"request",
        "namespace":"manual.test",
        "value":"77777777-7777-4777-8777-777777777777"
      }
    ]'::jsonb
  )->>'claim_id'
)::uuid as claim_id \gset

insert into public.journal_entries(journal_id, company_id)
values (
  '11111111-1111-4111-8111-111111111111',
  '44444444-4444-4444-8444-444444444444'
);

select
  case
    when private.complete_posting_claim_v1(
      :'claim_id',
      '[
        {
          "journal_id":"11111111-1111-4111-8111-111111111111",
          "result_role":"journal",
          "result_ordinal":0
        }
      ]'::jsonb
    )->>'claim_state' = 'committed'
    then 'atomic_claim_complete=pass'
    else 'atomic_claim_complete=fail'
  end;

commit;

with replay as (
  select private.claim_posting_identity_v1(
    '44444444-4444-4444-8444-444444444444',
    'manual.post',
    'user',
    '33333333-3333-4333-8333-333333333333',
    'auth.uid',
    1::smallint,
    '{"schema_version":1,"intent":"alpha"}'::jsonb,
    1::smallint,
    '{"policy_version":2,"journals":1}'::jsonb,
    '[
      {
        "kind":"request",
        "namespace":"manual.test",
        "value":"77777777-7777-4777-8777-777777777777"
      }
    ]'::jsonb
  ) as result
)
select
  case
    when (result->>'is_replay')::boolean
      and not (result->>'execution_plan_matches')::boolean
      and result->'journal_ids' = '[
        "11111111-1111-4111-8111-111111111111"
      ]'::jsonb
    then 'exact_replay_plan_drift=pass'
    else 'exact_replay_plan_drift=fail'
  end
from replay;

do $test$
begin
  begin
    perform private.claim_posting_identity_v1(
      '44444444-4444-4444-8444-444444444444',
      'manual.post',
      'user',
      '33333333-3333-4333-8333-333333333333',
      'auth.uid',
      1::smallint,
      '{"schema_version":1,"intent":"different"}'::jsonb,
      1::smallint,
      '{"policy_version":1,"journals":1}'::jsonb,
      '[
        {
          "kind":"request",
          "namespace":"manual.test",
          "value":"77777777-7777-4777-8777-777777777777"
        }
      ]'::jsonb
    );

    raise exception 'TEST_EXPECTED_PAYLOAD_CONFLICT';
  exception
    when sqlstate 'P0001' then
      if sqlerrm <> 'IDEMPOTENCY_PAYLOAD_CONFLICT' then
        raise;
      end if;
  end;
end
$test$;

select 'payload_conflict=pass';

do $test$
begin
  begin
    insert into public.journal_entries(journal_id, company_id)
    values (
      '22222222-2222-4222-8222-222222222222',
      '55555555-5555-4555-8555-555555555555'
    );

    perform private.complete_posting_claim_v1(
      (
        select claim_id
        from private.posting_claim_keys
        where company_id = '44444444-4444-4444-8444-444444444444'
          and key_kind = 'request'
          and key_namespace = 'manual.test'
          and key_value = '77777777-7777-4777-8777-777777777777'
      ),
      '[
        {
          "journal_id":"22222222-2222-4222-8222-222222222222",
          "result_role":"journal",
          "result_ordinal":0
        }
      ]'::jsonb
    );

    raise exception 'TEST_EXPECTED_CROSS_COMPANY_FORBIDDEN';
  exception
    when sqlstate '42501' then
      if sqlerrm <> 'POSTING_RESULT_CROSS_COMPANY_FORBIDDEN' then
        raise;
      end if;
  end;
end
$test$;

select 'cross_company_result_block=pass';

do $test$
begin
  begin
    insert into public.journal_entries(journal_id, company_id)
    values (
      '33333333-3333-4333-8333-333333333333',
      '44444444-4444-4444-8444-444444444444'
    );

    perform private.complete_posting_claim_v1(
      (
        select claim_id
        from private.posting_claim_keys
        where company_id = '44444444-4444-4444-8444-444444444444'
          and key_kind = 'request'
          and key_namespace = 'manual.test'
          and key_value = '77777777-7777-4777-8777-777777777777'
      ),
      '[
        {
          "journal_id":"33333333-3333-4333-8333-333333333333",
          "result_role":"journal",
          "result_ordinal":0
        }
      ]'::jsonb
    );

    raise exception 'TEST_EXPECTED_COMMITTED_RESULT_CONFLICT';
  exception
    when sqlstate 'P0001' then
      if sqlerrm <> 'POSTING_RESULT_REPLAY_CONFLICT' then
        raise;
      end if;
  end;
end
$test$;

select 'committed_result_conflict=pass';

insert into private.posting_identity_namespaces (
  key_kind,
  key_namespace,
  contract_version,
  owner_module,
  allowed_actor_mode,
  retention_class,
  registry_status,
  approved_by,
  approved_at
)
values (
  'request',
  'manual.test',
  2,
  'journal',
  'both',
  'permanent',
  'retired',
  'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
  pg_catalog.clock_timestamp()
);

insert into private.posting_operation_contracts (
  operation_kind,
  contract_version,
  owner_module
)
values ('manual.post', 2, 'journal');

update private.posting_operation_contracts
set
  contract_status = 'retired',
  approved_by = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
  approved_at = pg_catalog.clock_timestamp()
where operation_kind = 'manual.post'
  and contract_version = 2;

select
  case
    when (
      private.claim_posting_identity_v1(
        '44444444-4444-4444-8444-444444444444',
        'manual.post',
        'user',
        '33333333-3333-4333-8333-333333333333',
        'auth.uid',
        1::smallint,
        '{"schema_version":1,"intent":"alpha"}'::jsonb,
        1::smallint,
        '{"policy_version":999,"journals":1}'::jsonb,
        '[
          {
            "kind":"request",
            "namespace":"manual.test",
            "value":"77777777-7777-4777-8777-777777777777"
          }
        ]'::jsonb
      )->>'is_replay'
    )::boolean
    then 'retired_policy_replay=pass'
    else 'retired_policy_replay=fail'
  end;

do $test$
begin
  begin
    perform private.claim_posting_identity_v1(
      '44444444-4444-4444-8444-444444444444',
      'manual.post',
      'user',
      '33333333-3333-4333-8333-333333333333',
      'auth.uid',
      1::smallint,
      '{"schema_version":1,"intent":"new"}'::jsonb,
      1::smallint,
      '{"policy_version":2,"journals":1}'::jsonb,
      '[
        {
          "kind":"request",
          "namespace":"manual.test",
          "value":"88888888-8888-4888-8888-888888888888"
        }
      ]'::jsonb
    );

    raise exception 'TEST_EXPECTED_RETIRED_BLOCK';
  exception
    when sqlstate 'P0001' then
      if sqlerrm <> 'POSTING_OPERATION_KIND_NOT_APPROVED' then
        raise;
      end if;
  end;
end
$test$;

select 'retired_policy_new_claim_block=pass';

do $test$
begin
  begin
    update private.posting_claims
    set actor_principal = 'mutated'
    where claim_id = (
      select claim_id
      from private.posting_claim_keys
      where company_id = '44444444-4444-4444-8444-444444444444'
        and key_kind = 'request'
        and key_namespace = 'manual.test'
        and key_value = '77777777-7777-4777-8777-777777777777'
    );

    raise exception 'TEST_EXPECTED_COMMITTED_CLAIM_IMMUTABLE';
  exception
    when sqlstate 'P0001' then
      if sqlerrm <> 'COMMITTED_POSTING_CLAIM_IMMUTABLE' then
        raise;
      end if;
  end;
end
$test$;

select 'committed_claim_immutability=pass';

select
  case
    when (select pg_catalog.count(*) from private.posting_claims) = 1
      and (select pg_catalog.count(*) from private.posting_claim_keys) = 1
      and (
        select pg_catalog.count(*)
        from private.posting_claim_journals
      ) = 1
    then 'aggregate_cardinality=pass'
    else 'aggregate_cardinality=fail'
  end;
