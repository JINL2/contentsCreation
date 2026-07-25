\set ON_ERROR_STOP on
\pset tuples_only on
\pset format unaligned

insert into public.companies(company_id)
values
  ('44444444-4444-4444-8444-444444444444'),
  ('55555555-5555-4555-8555-555555555555');

insert into public.fiscal_years(fiscal_year_id, company_id)
values
  (
    'aaaaaaaa-0000-4000-8000-000000002024',
    '44444444-4444-4444-8444-444444444444'
  ),
  (
    'aaaaaaaa-0000-4000-8000-000000002026',
    '44444444-4444-4444-8444-444444444444'
  ),
  (
    'bbbbbbbb-0000-4000-8000-000000002027',
    '55555555-5555-4555-8555-555555555555'
  );

insert into public.fiscal_periods (
  period_id,
  fiscal_year_id,
  start_date,
  end_date
)
values
  (
    'aaaaaaaa-1000-4000-8000-000000002024',
    'aaaaaaaa-0000-4000-8000-000000002024',
    '2024-01-01',
    '2024-12-31'
  ),
  (
    'aaaaaaaa-1000-4000-8000-000000002026',
    'aaaaaaaa-0000-4000-8000-000000002026',
    '2026-01-01',
    '2026-06-30'
  ),
  (
    'aaaaaaaa-2000-4000-8000-000000002026',
    'aaaaaaaa-0000-4000-8000-000000002026',
    '2026-07-01',
    '2026-12-31'
  ),
  (
    'bbbbbbbb-1000-4000-8000-000000002027',
    'bbbbbbbb-0000-4000-8000-000000002027',
    '2027-01-01',
    '2027-12-31'
  ),
  (
    'bbbbbbbb-2000-4000-8000-000000002027',
    'bbbbbbbb-0000-4000-8000-000000002027',
    '2027-07-01',
    '2027-07-31'
  );

with cases(case_name, company_id, accounting_date, expected_period_id) as (
  values
    (
      'leap_day',
      '44444444-4444-4444-8444-444444444444'::uuid,
      '2024-02-29'::date,
      'aaaaaaaa-1000-4000-8000-000000002024'::uuid
    ),
    (
      'first_boundary_end',
      '44444444-4444-4444-8444-444444444444'::uuid,
      '2026-06-30'::date,
      'aaaaaaaa-1000-4000-8000-000000002026'::uuid
    ),
    (
      'second_boundary_start',
      '44444444-4444-4444-8444-444444444444'::uuid,
      '2026-07-01'::date,
      'aaaaaaaa-2000-4000-8000-000000002026'::uuid
    )
),
actual as (
  select
    c.case_name,
    c.expected_period_id,
    private.resolve_company_period_v2(
      c.company_id,
      c.accounting_date
    ) as actual_period_id
  from cases c
)
select
  case
    when pg_catalog.bool_and(actual_period_id = expected_period_id)
      and pg_catalog.count(*) = 3
    then 'period_boundary_and_leap=pass'
    else 'period_boundary_and_leap=fail'
  end
from actual;

select
  case
    when l.candidate_count = 0
      and l.period_id is null
      and l.lookup_status = 'period_not_found'
    then 'company_isolation=pass'
    else 'company_isolation=fail'
  end
from private.lookup_company_period_v2(
  '44444444-4444-4444-8444-444444444444',
  '2027-07-15'
) l;

select
  case
    when l.candidate_count = 2
      and l.period_id is null
      and l.lookup_status = 'period_ambiguous'
    then 'period_overlap_fail_closed=pass'
    else 'period_overlap_fail_closed=fail'
  end
from private.lookup_company_period_v2(
  '55555555-5555-4555-8555-555555555555',
  '2027-07-15'
) l;

select
  case
    when (
      select lookup_status
      from private.lookup_company_period_v2(null, '2026-01-01')
    ) = 'company_required'
      and (
        select lookup_status
        from private.lookup_company_period_v2(
          '44444444-4444-4444-8444-444444444444',
          null
        )
      ) = 'accounting_date_required'
    then 'period_required_inputs=pass'
    else 'period_required_inputs=fail'
  end;

do $test$
begin
  begin
    perform private.resolve_company_period_v2(
      '55555555-5555-4555-8555-555555555555',
      '2027-07-15'
    );
    raise exception 'TEST_EXPECTED_PERIOD_AMBIGUOUS';
  exception
    when sqlstate 'P0001' then
      if sqlerrm not like
        'POSTING_PERIOD_RESOLUTION_FAILED [period_ambiguous]:%' then
        raise;
      end if;
  end;

  begin
    perform private.resolve_company_period_v2(
      '44444444-4444-4444-8444-444444444444',
      '2027-07-15'
    );
    raise exception 'TEST_EXPECTED_PERIOD_NOT_FOUND';
  exception
    when sqlstate 'P0001' then
      if sqlerrm not like
        'POSTING_PERIOD_RESOLUTION_FAILED [period_not_found]:%' then
        raise;
      end if;
  end;
end
$test$;

select 'period_resolver_errors=pass';

select
  case
    when not pg_catalog.has_schema_privilege(
      'anon',
      'private',
      'usage'
    )
      and not pg_catalog.has_schema_privilege(
        'authenticated',
        'private',
        'usage'
      )
      and not pg_catalog.has_schema_privilege(
        'service_role',
        'private',
        'usage'
      )
    then 'period_private_acl=pass'
    else 'period_private_acl=fail'
  end;

