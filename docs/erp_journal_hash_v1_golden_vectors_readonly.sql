/*
  ERP Journal Hash v1 synthetic golden vectors — READ ONLY

  Every executable statement is SELECT or WITH ... SELECT.
  All UUIDs, amounts, timestamps, descriptions, and lines are synthetic.
  No business table is read and no object is created.
*/

-- 01. InputHash numeric normalization is policy-independent.
WITH values_to_compare AS (
  SELECT
    pg_catalog.trim_scale('100'::numeric) AS a,
    pg_catalog.trim_scale('100.0'::numeric) AS b,
    pg_catalog.trim_scale('100.000'::numeric) AS c
)
SELECT
  a,
  b,
  c,
  pg_catalog.to_jsonb(a)::text = pg_catalog.to_jsonb(b)::text
    AND pg_catalog.to_jsonb(b)::text = pg_catalog.to_jsonb(c)::text
    AS normalized_json_equal,
  pg_catalog.encode(
    extensions.digest(
      pg_catalog.convert_to(pg_catalog.to_jsonb(a)::text, 'UTF8'),
      'sha256'
    ),
    'hex'
  ) AS normalized_hash
FROM values_to_compare;

-- 02. UUID, null sentinel, UTC, numeric, and line-order permutations.
WITH raw(command_name, entry_at, store_text, lines) AS (
  VALUES
    (
      'a',
      '2026-07-24 07:30:00+07'::timestamptz,
      'AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA',
      jsonb_build_array(
        jsonb_build_object(
          'account_id', '11111111-1111-4111-8111-111111111111',
          'debit', '100',
          'credit', '0.00',
          'description', 'synthetic debit'
        ),
        jsonb_build_object(
          'account_id', '22222222-2222-4222-8222-222222222222',
          'debit', '0',
          'credit', '100.0',
          'description', 'synthetic credit'
        )
      )
    ),
    (
      'b',
      '2026-07-24 00:30:00+00'::timestamptz,
      'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
      jsonb_build_array(
        jsonb_build_object(
          'credit', '100.000',
          'description', 'synthetic credit',
          'debit', '0.00',
          'account_id', '22222222-2222-4222-8222-222222222222'
        ),
        jsonb_build_object(
          'credit', '0',
          'debit', '100.00',
          'description', 'synthetic debit',
          'account_id', '11111111-1111-4111-8111-111111111111'
        )
      )
    )
),
normalized_lines AS (
  SELECT
    r.command_name,
    r.entry_at,
    r.store_text,
    pg_catalog.jsonb_agg(n.line ORDER BY n.line::text) AS lines
  FROM raw r
  CROSS JOIN LATERAL (
    SELECT pg_catalog.jsonb_build_object(
      'account_id', ((x.line->>'account_id')::uuid)::text,
      'debit', pg_catalog.trim_scale(
        coalesce((x.line->>'debit')::numeric, 0)
      ),
      'credit', pg_catalog.trim_scale(
        coalesce((x.line->>'credit')::numeric, 0)
      ),
      'description', x.line->>'description',
      'store_id', (r.store_text::uuid)::text,
      'counterparty_id', null,
      'cash_location_id', null,
      'fixed_asset_id', null,
      'prepaid_id', null,
      'employee_salary_record_id', null,
      'debt_effect', null,
      'fixed_asset_effect', null,
      'prepaid_effect', null
    ) AS line
    FROM pg_catalog.jsonb_array_elements(r.lines) x(line)
  ) n
  GROUP BY r.command_name, r.entry_at, r.store_text
),
commands AS (
  SELECT
    command_name,
    pg_catalog.jsonb_build_object(
      'schema_version', 1,
      'operation_kind', 'synthetic:journal:create:v1',
      'actor', pg_catalog.jsonb_build_object(
        'mode', 'user',
        'principal', 'auth.uid',
        'actor_id', '33333333-3333-4333-8333-333333333333'
      ),
      'identity', pg_catalog.jsonb_build_object(
        'request_scope', 'synthetic:test:v1',
        'request_id', '77777777-7777-4777-8777-777777777777',
        'source_type', null,
        'source_id', null
      ),
      'input', pg_catalog.jsonb_build_object(
        'company_id', '44444444-4444-4444-8444-444444444444',
        'store_id', (store_text::uuid)::text,
        'accounting_instant_utc', pg_catalog.to_char(
          entry_at AT TIME ZONE 'UTC',
          'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'
        ),
        'accounting_date', '2026-07-24',
        'description', 'synthetic journal',
        'counterparty_id', null,
        'invoice_id', null,
        'requested_cash_location_id', null,
        'requested_mirror_cash_location_id', null,
        'employee_salary_record_id', null,
        'erp_event_kind', null,
        'lines', lines
      )
    ) AS command
  FROM normalized_lines
),
hashes AS (
  SELECT
    command_name,
    command,
    pg_catalog.encode(
      extensions.digest(
        pg_catalog.convert_to(command::text, 'UTF8'),
        'sha256'
      ),
      'hex'
    ) AS input_hash
  FROM commands
)
SELECT
  pg_catalog.count(*) AS vector_count,
  pg_catalog.count(DISTINCT command) AS distinct_normalized_commands,
  pg_catalog.count(DISTINCT input_hash) AS distinct_input_hashes,
  pg_catalog.min(input_hash) AS golden_input_hash,
  pg_catalog.bool_and(
    input_hash = '6702cfa51f450e17fc6af8cf38cc9dd1b3da4901439077db0618d4cda73ca9e4'
  ) AS matches_frozen_golden
FROM hashes;

-- 03. Duplicate-line multiplicity must be preserved.
WITH one_copy AS (
  SELECT pg_catalog.jsonb_build_array(
    pg_catalog.jsonb_build_object(
      'account_id', '11111111-1111-4111-8111-111111111111',
      'debit', 10.00,
      'credit', 0.00
    )
  ) AS lines
),
two_copies AS (
  SELECT lines || lines AS lines
  FROM one_copy
),
hashes AS (
  SELECT
    'one'::text AS variant,
    pg_catalog.jsonb_array_length(lines) AS line_count,
    pg_catalog.encode(
      extensions.digest(
        pg_catalog.convert_to(lines::text, 'UTF8'),
        'sha256'
      ),
      'hex'
    ) AS lines_hash
  FROM one_copy

  UNION ALL

  SELECT
    'two',
    pg_catalog.jsonb_array_length(lines),
    pg_catalog.encode(
      extensions.digest(
        pg_catalog.convert_to(lines::text, 'UTF8'),
        'sha256'
      ),
      'hex'
    )
  FROM two_copies
)
SELECT
  pg_catalog.max(line_count) - pg_catalog.min(line_count) AS count_delta,
  pg_catalog.count(DISTINCT lines_hash) AS distinct_hashes,
  pg_catalog.bool_and(
    pg_catalog.length(lines_hash) = 64
  ) AS hashes_present
FROM hashes;

-- 04. Material business-field changes must alter InputHash.
WITH commands(variant, command) AS (
  VALUES
    (
      'base',
      jsonb_build_object(
        'schema_version', 1,
        'operation_kind', 'synthetic:journal:create:v1',
        'company_id', '44444444-4444-4444-8444-444444444444',
        'description', 'synthetic journal',
        'amount', pg_catalog.trim_scale(100.00::numeric)
      )
    ),
    (
      'amount_changed',
      jsonb_build_object(
        'schema_version', 1,
        'operation_kind', 'synthetic:journal:create:v1',
        'company_id', '44444444-4444-4444-8444-444444444444',
        'description', 'synthetic journal',
        'amount', pg_catalog.trim_scale(100.01::numeric)
      )
    ),
    (
      'description_changed',
      jsonb_build_object(
        'schema_version', 1,
        'operation_kind', 'synthetic:journal:create:v1',
        'company_id', '44444444-4444-4444-8444-444444444444',
        'description', 'synthetic journal changed',
        'amount', pg_catalog.trim_scale(100.00::numeric)
      )
    )
),
hashes AS (
  SELECT
    variant,
    pg_catalog.encode(
      extensions.digest(
        pg_catalog.convert_to(command::text, 'UTF8'),
        'sha256'
      ),
      'hex'
    ) AS input_hash
  FROM commands
)
SELECT
  pg_catalog.count(*) AS variants,
  pg_catalog.count(DISTINCT input_hash) AS distinct_hashes,
  pg_catalog.count(DISTINCT input_hash) = pg_catalog.count(*)
    AS every_material_change_conflicts
FROM hashes;

-- 05. Policy/catalog drift changes plan hash, not the frozen InputHash.
WITH base AS (
  SELECT
    jsonb_build_object(
      'schema_version', 1,
      'operation_kind', 'synthetic:journal:create:v1',
      'company_id', '44444444-4444-4444-8444-444444444444',
      'amount', pg_catalog.trim_scale(100.00::numeric)
    ) AS input
),
plans(plan_name, plan) AS (
  SELECT
    'plan_v1',
    input || jsonb_build_object(
      'period_id', '55555555-5555-4555-8555-555555555555',
      'currency_policy_version', 1,
      'journal_detail_type', 'other'
    )
  FROM base

  UNION ALL

  SELECT
    'plan_v2',
    input || jsonb_build_object(
      'period_id', '66666666-6666-4666-8666-666666666666',
      'currency_policy_version', 2,
      'journal_detail_type', 'revenue'
    )
  FROM base
),
hashes AS (
  SELECT
    p.plan_name,
    pg_catalog.encode(
      extensions.digest(
        pg_catalog.convert_to(b.input::text, 'UTF8'),
        'sha256'
      ),
      'hex'
    ) AS input_hash,
    pg_catalog.encode(
      extensions.digest(
        pg_catalog.convert_to(p.plan::text, 'UTF8'),
        'sha256'
      ),
      'hex'
    ) AS plan_hash
  FROM plans p
  CROSS JOIN base b
)
SELECT
  pg_catalog.count(DISTINCT input_hash) AS distinct_input_hashes,
  pg_catalog.count(DISTINCT plan_hash) AS distinct_plan_hashes,
  pg_catalog.count(DISTINCT input_hash) = 1
    AND pg_catalog.count(DISTINCT plan_hash) = 2
    AS policy_drift_is_separated
FROM hashes;

-- 06. Frozen synthetic plan hashes for cross-environment verification.
WITH vectors(vector_name, payload) AS (
  VALUES
    (
      'input_v1',
      jsonb_build_object(
        'schema_version', 1,
        'operation_kind', 'synthetic:journal:create:v1',
        'company_id', '44444444-4444-4444-8444-444444444444',
        'amount', pg_catalog.trim_scale(100.00::numeric)
      )
    ),
    (
      'plan_v1',
      jsonb_build_object(
        'schema_version', 1,
        'operation_kind', 'synthetic:journal:create:v1',
        'company_id', '44444444-4444-4444-8444-444444444444',
        'amount', pg_catalog.round(100.00::numeric, 2),
        'period_id', '55555555-5555-4555-8555-555555555555',
        'currency_policy_version', 1,
        'journal_detail_type', 'other'
      )
    )
),
expected(vector_name, expected_hash) AS (
  VALUES
    (
      'input_v1',
      '778c168af95086e3ddaf5328bad23b19867d0f0a5aea70e11e5673f0d37628b9'
    ),
    (
      'plan_v1',
      'd5d1a56489b1c07bb541d4323056234517d086026beded429e2f90fc3922de1d'
    )
),
actual AS (
  SELECT
    v.vector_name,
    pg_catalog.encode(
      extensions.digest(
        pg_catalog.convert_to(v.payload::text, 'UTF8'),
        'sha256'
      ),
      'hex'
    ) AS actual_hash
  FROM vectors v
)
SELECT
  a.vector_name,
  a.actual_hash,
  e.expected_hash,
  a.actual_hash = e.expected_hash AS matches_frozen_golden
FROM actual a
JOIN expected e USING (vector_name)
ORDER BY a.vector_name;
