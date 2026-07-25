\set ON_ERROR_STOP on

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
  'concurrency.test',
  1,
  'journal',
  'system',
  'operational',
  'approved',
  'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
  pg_catalog.clock_timestamp()
);

insert into private.posting_operation_contracts (
  operation_kind,
  contract_version,
  owner_module
)
values ('concurrent.post', 1, 'journal');

insert into private.posting_result_roles (
  operation_kind,
  contract_version,
  result_role,
  min_occurrences,
  max_occurrences
)
values ('concurrent.post', 1, 'journal', 1, 1);

update private.posting_operation_contracts
set
  contract_status = 'approved',
  approved_by = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
  approved_at = pg_catalog.clock_timestamp()
where operation_kind = 'concurrent.post'
  and contract_version = 1;

create function private.test_concurrent_post_v1(
  p_request_id uuid
)
returns jsonb
language plpgsql
security definer
set search_path = pg_catalog
as $function$
declare
  v_claim jsonb;
  v_journal_id uuid;
begin
  v_claim := private.claim_posting_identity_v1(
    '44444444-4444-4444-8444-444444444444',
    'concurrent.post',
    'system',
    null,
    'minlab.concurrent',
    1::smallint,
    '{"schema_version":1,"intent":"concurrent"}'::jsonb,
    1::smallint,
    '{"policy_version":1,"journals":1}'::jsonb,
    pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object(
        'kind', 'request',
        'namespace', 'concurrency.test',
        'value', p_request_id
      )
    )
  );

  if (v_claim->>'is_replay')::boolean then
    return v_claim;
  end if;

  v_journal_id := extensions.gen_random_uuid();

  insert into public.journal_entries(journal_id, company_id)
  values (
    v_journal_id,
    '44444444-4444-4444-8444-444444444444'
  );

  return private.complete_posting_claim_v1(
    (v_claim->>'claim_id')::uuid,
    pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object(
        'journal_id', v_journal_id,
        'result_role', 'journal',
        'result_ordinal', 0
      )
    )
  );
end;
$function$;

revoke all on function private.test_concurrent_post_v1(uuid)
  from public, anon, authenticated, service_role;

