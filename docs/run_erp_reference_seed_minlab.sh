#!/usr/bin/env bash
set -euo pipefail

script_dir=$(cd "$(dirname "$0")" && pwd)
pg_prefix=${PG_PREFIX:-/opt/homebrew/Cellar/postgresql@18/18.3}
pg_share_link=/opt/homebrew/share/postgresql@18
pg_lib_link=/opt/homebrew/lib/postgresql@18
pg_port=$((56000 + ($$ % 1000)))

if [[ ! -x "$pg_prefix/bin/initdb" ]]; then
  echo "PostgreSQL was not found at PG_PREFIX=$pg_prefix" >&2
  exit 2
fi

if [[ -e "$pg_share_link" || -L "$pg_share_link" ||
      -e "$pg_lib_link" || -L "$pg_lib_link" ]]; then
  echo "Refusing because a compatibility link already exists" >&2
  exit 2
fi

lab_dir=$(mktemp -d /tmp/erp-reference-seed-pg.XXXXXX)

cleanup() {
  "$pg_prefix/bin/pg_ctl" \
    -D "$lab_dir/data" \
    -m immediate stop >/dev/null 2>&1 || true
  unlink "$pg_share_link" >/dev/null 2>&1 || true
  unlink "$pg_lib_link" >/dev/null 2>&1 || true
  /usr/bin/trash "$lab_dir" >/dev/null 2>&1 || true
}

trap cleanup EXIT INT TERM

ln -s "$pg_prefix/share/postgresql" "$pg_share_link"
ln -s "$pg_prefix/lib/postgresql" "$pg_lib_link"

"$pg_prefix/bin/initdb" \
  -D "$lab_dir/data" \
  -A trust \
  -U postgres >/dev/null

"$pg_prefix/bin/pg_ctl" \
  -D "$lab_dir/data" \
  -o "-k $lab_dir -p $pg_port" \
  -w start >/dev/null

psql_cmd=(
  "$pg_prefix/bin/psql"
  -h "$lab_dir"
  -p "$pg_port"
  -U postgres
  -d postgres
  -v ON_ERROR_STOP=1
)

"${psql_cmd[@]}" >/dev/null <<'SQL'
CREATE ROLE anon NOLOGIN;
CREATE ROLE authenticated NOLOGIN;
CREATE ROLE service_role NOLOGIN BYPASSRLS;
SQL

"${psql_cmd[@]}" \
  -f "$script_dir/erp_reference_schema_baseline_draft.sql" >/dev/null
echo "reference_schema_baseline=pass"

"${psql_cmd[@]}" \
  -f "$script_dir/erp_reference_seed_draft.sql" >/dev/null
echo "reference_seed_first_apply=pass"

"${psql_cmd[@]}" \
  -f "$script_dir/erp_reference_seed_draft.sql" >/dev/null
echo "reference_seed_second_apply=pass"

result=$(
  "${psql_cmd[@]}" -Atc "
    SELECT concat_ws(
      '|',
      (SELECT count(*) FROM public.journal_detail_types),
      (SELECT count(*) FROM public.erp_event_catalog),
      (SELECT count(*) FROM public.integrity_check_registry),
      (
        SELECT count(*)
        FROM public.integrity_check_registry
        WHERE enabled
      ),
      (
        SELECT count(*)
        FROM information_schema.columns
        WHERE table_schema = 'public'
          AND table_name = 'journal_detail_types'
          AND column_name = 'erp_event_kind'
      ),
      (
        SELECT md5(string_agg(
          md5((
            to_jsonb(t) - ARRAY['created_at', 'erp_event_kind']
          )::text),
          E'\n' ORDER BY kind
        ))
        FROM public.journal_detail_types t
      ),
      (
        SELECT md5(string_agg(
          md5((to_jsonb(t) - 'created_at')::text),
          E'\n' ORDER BY erp_event_kind
        ))
        FROM public.erp_event_catalog t
      ),
      (
        SELECT md5(string_agg(
          md5((
            to_jsonb(t) - ARRAY['created_at', 'enabled']
          )::text),
          E'\n' ORDER BY check_id
        ))
        FROM public.integrity_check_registry t
      )
    );
  "
)

expected="60|29|41|0|0|5e5ae9af480f1c065305b17dcbc351a6|23838b5bca442a2b3bc25f1ead06c961|2f0b008e0d7b40900a5a0e67d5cab9b9"

if [[ "$result" != "$expected" ]]; then
  echo "reference_seed_fingerprint=fail:$result" >&2
  exit 1
fi

echo "reference_seed_fingerprint=pass:$result"

rls_result=$(
  "${psql_cmd[@]}" -Atc "
    SET ROLE authenticated;
    SELECT concat_ws(
      '|',
      (SELECT count(*) FROM public.journal_detail_types),
      (SELECT count(*) FROM public.erp_event_catalog),
      (SELECT count(*) FROM public.integrity_check_registry)
    );
    RESET ROLE;
  " | rg '^[0-9]+\|[0-9]+\|[0-9]+$' | tail -n 1
)

if [[ "$rls_result" != "60|0|0" ]]; then
  echo "reference_schema_rls=fail:$rls_result" >&2
  exit 1
fi

echo "reference_schema_rls=pass:$rls_result"

if "${psql_cmd[@]}" -c "
  INSERT INTO public.journal_detail_types (
    kind,
    label_ko,
    label_vi,
    label_en,
    direction,
    required_inputs
  )
  VALUES (
    'invalidInputFieldTest',
    'invalid',
    'invalid',
    'invalid',
    'noncash',
    '[\"notAllowed\"]'::jsonb
  );
" >/dev/null 2>&1; then
  echo "required_input_trigger=fail:invalid field was accepted" >&2
  exit 1
fi

if [[ $(
  "${psql_cmd[@]}" -Atc "
    SELECT count(*)
    FROM public.journal_detail_types
    WHERE kind = 'invalidInputFieldTest';
  "
) != "0" ]]; then
  echo "required_input_trigger=fail:invalid row persisted" >&2
  exit 1
fi

echo "required_input_trigger=pass"

"${psql_cmd[@]}" \
  -f "$script_dir/erp_integrity_registry_activate_draft.sql" >/dev/null
echo "integrity_registry_activation=pass"

activation_result=$(
  "${psql_cmd[@]}" -Atc "
    SELECT concat_ws(
      '|',
      count(*),
      count(*) FILTER (WHERE enabled),
      md5(string_agg(
        md5((to_jsonb(t) - 'created_at')::text),
        E'\n' ORDER BY check_id
      ))
    )
    FROM public.integrity_check_registry t;
  "
)

activation_expected="41|41|7f7b51cb9e278199cf657b10663d06bc"

if [[ "$activation_result" != "$activation_expected" ]]; then
  echo "integrity_registry_activation_fingerprint=fail:$activation_result" >&2
  exit 1
fi

echo "integrity_registry_activation_fingerprint=pass:$activation_result"
