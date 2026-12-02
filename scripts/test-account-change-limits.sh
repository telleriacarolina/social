#!/usr/bin/env bash
set -euo pipefail

if ! command -v psql >/dev/null 2>&1; then
  echo "psql is required to run account-change limit tests" >&2
  exit 1
fi

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MIGRATION_PATH="$REPO_ROOT/supabase/migrations/20261122133305_enforce_account_change_limits.sql"

if [ ! -f "$MIGRATION_PATH" ]; then
  echo "Migration not found: $MIGRATION_PATH" >&2
  exit 1
fi

DB_NAME="${ACCOUNT_CHANGE_LIMITS_DB_NAME:-social_rate_limit_test}"
DB_USER="${POSTGRES_USER:-postgres}"
DB_HOST="${POSTGRES_HOST:-127.0.0.1}"
DB_PORT="${POSTGRES_PORT:-5432}"
DB_PASSWORD="${POSTGRES_PASSWORD:-}"

DB_AUTH="$DB_USER"
if [ -n "$DB_PASSWORD" ]; then
  DB_AUTH="$DB_USER:$DB_PASSWORD"
fi

DB_URL="${ACCOUNT_CHANGE_LIMITS_DB_URL:-postgresql://$DB_AUTH@$DB_HOST:$DB_PORT/$DB_NAME}"
PSQL=(psql "$DB_URL" -v ON_ERROR_STOP=1 -X -q)

TEST_USER_ID="00000000-0000-0000-0000-000000000001"

run_sql() {
  "${PSQL[@]}" -c "$1" >/dev/null
}

expect_rejected() {
  local sql="$1"
  local expected="$2"

  local output
  if output=$("${PSQL[@]}" -c "$sql" 2>&1); then
    echo "Expected rejection but update succeeded: $expected" >&2
    exit 1
  fi

  if [[ "$output" != *"$expected"* ]]; then
    echo "Expected error '$expected' but got:" >&2
    echo "$output" >&2
    exit 1
  fi
}

prepare_database() {
  run_sql "do \$\$ begin if not exists (select 1 from pg_roles where rolname = 'anon') then create role anon; end if; end \$\$;"
  run_sql "do \$\$ begin if not exists (select 1 from pg_roles where rolname = 'authenticated') then create role authenticated; end if; end \$\$;"
  run_sql "do \$\$ begin if not exists (select 1 from pg_roles where rolname = 'service_role') then create role service_role; end if; end \$\$;"

  run_sql "drop schema if exists private cascade;"
  run_sql "drop schema if exists auth cascade;"
  run_sql "create schema auth;"
  run_sql "create table auth.users (id uuid primary key, email text not null, encrypted_password text not null);"

  "${PSQL[@]}" -f "$MIGRATION_PATH" >/dev/null

  run_sql "insert into auth.users (id, email, encrypted_password) values ('$TEST_USER_ID', 'initial@example.com', 'password-hash-0');"
}

reset_state() {
  run_sql "truncate private.account_change_events;"
  run_sql "update auth.users set email = 'initial@example.com', encrypted_password = 'password-hash-0' where id = '$TEST_USER_ID';"
}

seed_events() {
  local change_type="$1"
  local count_24h="$2"
  local count_14d="$3"
  local count_31d="$4"

  local i
  for ((i=1; i<=count_24h; i++)); do
    run_sql "insert into private.account_change_events (user_id, change_type, changed_at) values ('$TEST_USER_ID', '$change_type', clock_timestamp() - interval '$i hour');"
  done

  for ((i=1; i<=count_14d; i++)); do
    run_sql "insert into private.account_change_events (user_id, change_type, changed_at) values ('$TEST_USER_ID', '$change_type', clock_timestamp() - interval '$((i + 2)) day');"
  done

  for ((i=1; i<=count_31d; i++)); do
    run_sql "insert into private.account_change_events (user_id, change_type, changed_at) values ('$TEST_USER_ID', '$change_type', clock_timestamp() - interval '$((i + 20)) day');"
  done
}

run_sequential_rejection_tests() {
  reset_state
  seed_events email 2 0 0
  expect_rejected "update auth.users set email = 'limit24h@example.com' where id = '$TEST_USER_ID';" "EMAIL_CHANGE_LIMIT_24H"

  reset_state
  seed_events email 0 4 0
  expect_rejected "update auth.users set email = 'limit14d@example.com' where id = '$TEST_USER_ID';" "EMAIL_CHANGE_LIMIT_14D"

  reset_state
  seed_events email 0 0 5
  expect_rejected "update auth.users set email = 'limit31d@example.com' where id = '$TEST_USER_ID';" "EMAIL_CHANGE_LIMIT_31D"

  reset_state
  seed_events password 4 0 0
  expect_rejected "update auth.users set encrypted_password = 'password-hash-1' where id = '$TEST_USER_ID';" "PASSWORD_CHANGE_LIMIT_24H"

  reset_state
  seed_events password 0 8 0
  expect_rejected "update auth.users set encrypted_password = 'password-hash-2' where id = '$TEST_USER_ID';" "PASSWORD_CHANGE_LIMIT_14D"

  reset_state
  seed_events password 0 0 10
  expect_rejected "update auth.users set encrypted_password = 'password-hash-3' where id = '$TEST_USER_ID';" "PASSWORD_CHANGE_LIMIT_31D"

  echo "All six sequential rate-limit rejection tests passed."
}

run_concurrency_test() {
  reset_state
  seed_events email 1 0 0

  local tmpdir
  tmpdir=$(mktemp -d)

  (
    if "${PSQL[@]}" -c "update auth.users set email = 'concurrent-a@example.com' where id = '$TEST_USER_ID';" >"$tmpdir/a.out" 2>"$tmpdir/a.err"; then
      echo 0 >"$tmpdir/a.status"
    else
      echo $? >"$tmpdir/a.status"
    fi
  ) &
  local pid_a=$!

  (
    if "${PSQL[@]}" -c "update auth.users set email = 'concurrent-b@example.com' where id = '$TEST_USER_ID';" >"$tmpdir/b.out" 2>"$tmpdir/b.err"; then
      echo 0 >"$tmpdir/b.status"
    else
      echo $? >"$tmpdir/b.status"
    fi
  ) &
  local pid_b=$!

  wait "$pid_a" || true
  wait "$pid_b" || true

  local status_a status_b
  status_a=$(cat "$tmpdir/a.status")
  status_b=$(cat "$tmpdir/b.status")

  if ! { [ "$status_a" -eq 0 ] && [ "$status_b" -ne 0 ]; } && ! { [ "$status_a" -ne 0 ] && [ "$status_b" -eq 0 ]; }; then
    echo "Expected exactly one concurrent email update to succeed. status_a=$status_a status_b=$status_b" >&2
    exit 1
  fi

  if [ "$status_a" -ne 0 ] && ! grep -q "EMAIL_CHANGE_LIMIT_24H" "$tmpdir/a.err"; then
    echo "Unexpected concurrent failure output for update A:" >&2
    cat "$tmpdir/a.err" >&2
    exit 1
  fi

  if [ "$status_b" -ne 0 ] && ! grep -q "EMAIL_CHANGE_LIMIT_24H" "$tmpdir/b.err"; then
    echo "Unexpected concurrent failure output for update B:" >&2
    cat "$tmpdir/b.err" >&2
    exit 1
  fi

  local event_count
  event_count=$("${PSQL[@]}" -t -A -c "select count(*) from private.account_change_events where user_id = '$TEST_USER_ID' and change_type = 'email' and changed_at >= clock_timestamp() - interval '24 hours';")

  if [ "$event_count" -ne 2 ]; then
    echo "Expected 2 total email-change events in 24h after concurrency test, found $event_count" >&2
    exit 1
  fi

  rm -rf "$tmpdir"

  echo "Concurrent email-change test passed: exactly one concurrent change succeeded."
}

prepare_database
run_sequential_rejection_tests
run_concurrency_test

echo "All account-change rate-limit tests passed."
