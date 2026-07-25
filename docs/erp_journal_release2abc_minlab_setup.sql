\set ON_ERROR_STOP on

create role anon nologin;
create role authenticated nologin;
create role service_role nologin bypassrls;

create schema extensions;
create extension pgcrypto with schema extensions;

create schema private;
revoke all on schema private
  from public, anon, authenticated, service_role;

create table public.companies (
  company_id uuid primary key
);

create table public.currency_types (
  currency_id uuid primary key
);

create table public.fiscal_years (
  fiscal_year_id uuid primary key,
  company_id uuid not null references public.companies(company_id)
);

create table public.fiscal_periods (
  period_id uuid primary key,
  fiscal_year_id uuid not null
    references public.fiscal_years(fiscal_year_id),
  start_date date not null,
  end_date date not null,
  check (start_date <= end_date)
);

create table public.journal_entries (
  journal_id uuid primary key,
  company_id uuid not null references public.companies(company_id),
  is_deleted boolean not null default false,
  erp_event_kind text,
  source_ref_type text,
  source_ref_id uuid
);
