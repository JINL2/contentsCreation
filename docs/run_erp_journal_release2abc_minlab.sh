#!/usr/bin/env bash
set -euo pipefail

script_dir=$(cd "$(dirname "$0")" && pwd)
pg_prefix=${PG_PREFIX:-/opt/homebrew/Cellar/postgresql@18/18.3}
pg_share_link=/opt/homebrew/share/postgresql@18
pg_lib_link=/opt/homebrew/lib/postgresql@18
pg_port=$((55000 + ($$ % 1000)))

if [[ ! -x "$pg_prefix/bin/initdb" ]]; then
  echo "PostgreSQL 18 was not found at PG_PREFIX=$pg_prefix" >&2
  exit 2
fi

if [[ -e "$pg_share_link" || -L "$pg_share_link" ||
      -e "$pg_lib_link" || -L "$pg_lib_link" ]]; then
  echo "Refusing because a compatibility link already exists" >&2
  exit 2
fi

lab_dir=$(mktemp -d /tmp/erp-journal-pg.XXXXXX)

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

"${psql_cmd[@]}" \
  -f "$script_dir/erp_journal_release2abc_minlab_setup.sql" >/dev/null
"${psql_cmd[@]}" \
  -f "$script_dir/erp_journal_release2a_period_guard_draft.sql" >/dev/null
"${psql_cmd[@]}" \
  -f "$script_dir/erp_journal_release2b_policy_registry_draft.sql" >/dev/null
"${psql_cmd[@]}" \
  -f "$script_dir/erp_journal_release2b_canonical_adapter_draft.sql" >/dev/null
"${psql_cmd[@]}" \
  -f "$script_dir/erp_journal_release2c_posting_claim_draft.sql" >/dev/null

echo "release2abc_install=pass"

"${psql_cmd[@]}" \
  -f "$script_dir/erp_journal_release2a_period_smoke.sql"

"${psql_cmd[@]}" \
  -f "$script_dir/erp_journal_release2bc_invariant_smoke.sql"

golden_output=$(
  "${psql_cmd[@]}" \
    -f "$script_dir/erp_journal_hash_v1_golden_vectors_readonly.sql"
)
printf '%s\n' "$golden_output"

if printf '%s\n' "$golden_output" |
    rg -q '\|[[:space:]]+f([[:space:]]*\||[[:space:]]*$)'; then
  echo "hash_golden_vectors=fail" >&2
  exit 1
fi

echo "hash_golden_vectors=pass"

"${psql_cmd[@]}" \
  -f "$script_dir/erp_journal_release2bc_concurrency_fixture.sql" >/dev/null

request_id=99999999-9999-4999-8999-999999999999
worker_pids=()

for _worker in $(seq 1 16); do
  (
    "${psql_cmd[@]}" -Atc \
      "select private.test_concurrent_post_v1('$request_id')->>'is_replay';" \
      >/dev/null
  ) &
  worker_pids+=("$!")
done

for worker_pid in "${worker_pids[@]}"; do
  wait "$worker_pid"
done

concurrency_result=$(
  "${psql_cmd[@]}" -Atc "
    with target_claim as (
      select claim_id
      from private.posting_claim_keys
      where company_id = '44444444-4444-4444-8444-444444444444'
        and key_kind = 'request'
        and key_namespace = 'concurrency.test'
        and key_value = '$request_id'
    )
    select
      (select count(*) from target_claim),
      (
        select count(*)
        from private.posting_claim_keys
        where claim_id in (select claim_id from target_claim)
      ),
      (
        select count(*)
        from private.posting_claim_journals
        where claim_id in (select claim_id from target_claim)
      );
  "
)

if [[ "$concurrency_result" != "1|1|1" ]]; then
  echo "concurrent_exactly_once=fail:$concurrency_result" >&2
  exit 1
fi

echo "concurrent_exactly_once_16_callers=pass"
