#!/usr/bin/env bash
set -Eeuo pipefail

# Deterministic, local-only account-deletion concurrency regression tests.
#
# Scenarios:
# 1. Cancellation wins before the deadline; the worker cannot claim it.
# 2. Worker claims first; cancellation waits and returns PROCESSING.
# 3. Worker skips an eligible row locked by another transaction (SKIP LOCKED).
#
# Existing deletion rows are locked and snapshotted before fixtures are
# created. The test never intentionally modifies or deletes those rows.

export PGHOST="${PGHOST:-127.0.0.1}"
export PGPORT="${PGPORT:-54322}"
export PGUSER="${PGUSER:-postgres}"
export PGDATABASE="${PGDATABASE:-postgres}"
export PGPASSWORD="${PGPASSWORD:-postgres}"
export PAGER=cat
export PSQL_PAGER=cat

if [[ "${ACCOUNT_DELETION_TEST_CI:-}" == "true" ]]; then
  if [[ "$PGHOST" != "127.0.0.1" ||
        "$PGPORT" != "5432" ||
        "$PGDATABASE" != "social_account_deletion_test" ]]; then
    echo "REFUSED: CI mode only allows the isolated account-deletion database." >&2
    exit 1
  fi
else
  if [[ "$PGHOST" != "127.0.0.1" ||
        "$PGPORT" != "54322" ||
        "$PGDATABASE" != "postgres" ]]; then
    echo "REFUSED: only local Supabase at 127.0.0.1:54322/postgres is allowed." >&2
    exit 1
  fi
fi

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT_DIR"

TMP_DIR="$(mktemp -d)"
RUN_ID="$$"
GATE_BASE=$((817263541000 + ($$ % 100000)))

APP_GUARD="acctdel-guard-$RUN_ID"

USER_CANCEL_FIRST=""
EMAIL_CANCEL_FIRST=""
USER_WORKER_FIRST=""
EMAIL_WORKER_FIRST=""
USER_SKIP_LOCKED=""
EMAIL_SKIP_LOCKED=""

BACKGROUND_PIDS=()
CLEANUP_RUNNING=0

psql_local() {
  psql -X -v ON_ERROR_STOP=1 -P pager=off "$@"
}

psql_app() {
  local app_name="$1"
  shift
  PGAPPNAME="$app_name" psql_local "$@"
}

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

wait_for_query() {
  local sql="$1"
  local expected="$2"
  local description="$3"
  local result=""

  for ((i = 0; i < 600; i++)); do
    result="$(psql_local -qAtc "$sql" 2>/dev/null || true)"

    if [[ "$result" == "$expected" ]]; then
      return 0
    fi

    sleep 0.05
  done

  fail "Timed out waiting for: $description"
}

wait_for_advisory_lock() {
  local app_name="$1"

  wait_for_query "
    SELECT count(*)::text
    FROM pg_locks l
    JOIN pg_stat_activity a ON a.pid = l.pid
    WHERE a.application_name = '$app_name'
      AND l.locktype = 'advisory'
      AND l.granted;
  " "1" "advisory lock held by $app_name"
}

wait_for_blocked_by() {
  local blocked_app="$1"
  local blocker_app="$2"

  wait_for_query "
    SELECT EXISTS (
      SELECT 1
      FROM pg_stat_activity blocked
      WHERE blocked.application_name = '$blocked_app'
        AND blocked.wait_event_type = 'Lock'
        AND EXISTS (
          SELECT 1
          FROM unnest(pg_blocking_pids(blocked.pid)) AS blocker_pid(pid)
          JOIN pg_stat_activity blocker
            ON blocker.pid = blocker_pid.pid
          WHERE blocker.application_name = '$blocker_app'
        )
    )::text;
  " "true" "$blocked_app being blocked by $blocker_app"
}

wait_for_pid() {
  local pid="$1"
  local log_file="$2"
  local description="$3"

  if ! wait "$pid"; then
    echo "----- $description output -----" >&2
    cat "$log_file" >&2 || true
    fail "$description failed"
  fi
}

start_gate() {
  local app_name="$1"
  local gate_id="$2"
  local log_file="$3"

  psql_app "$app_name" >"$log_file" 2>&1 <<SQL &
BEGIN;
SELECT pg_advisory_xact_lock(${gate_id}::bigint);
SELECT pg_sleep(600);
COMMIT;
SQL

  LAST_PID=$!
  BACKGROUND_PIDS+=("$LAST_PID")

  wait_for_advisory_lock "$app_name"
}

release_gate() {
  local app_name="$1"
  local pid="$2"

  psql_local -q -c "
    SELECT pg_terminate_backend(pid)
    FROM pg_stat_activity
    WHERE application_name = '$app_name'
      AND pid <> pg_backend_pid();
  " >/dev/null

  # PostgreSQL intentionally terminates the gate backend. psql may
  # therefore exit nonzero; that is expected for this synchronization.
  wait "$pid" 2>/dev/null || true
}

new_fixture() {
  local prefix="$1"
  local deadline_mode="$2"
  local user_id
  local email
  local ready

  if [[ "$deadline_mode" != "due" && "$deadline_mode" != "not_due" ]]; then
    fail "Invalid fixture deadline mode: $deadline_mode"
  fi

  user_id="$(psql_local -qAtc "SELECT extensions.gen_random_uuid();")"
  email="${prefix}-${user_id}@example.invalid"

  psql_local -q -v user_id="$user_id" -v email="$email" \
    -v deadline_mode="$deadline_mode" >/dev/null <<'SQL'
BEGIN;

INSERT INTO auth.users (
  id,
  email,
  created_at,
  updated_at
)
VALUES (
  :'user_id'::uuid,
  :'email',
  clock_timestamp(),
  clock_timestamp()
);

SELECT public.request_account_deletion(:'user_id'::uuid);

UPDATE account_security.pending_account_deletions
SET
  requested_at = CASE
    WHEN :'deadline_mode' = 'due'
      THEN clock_timestamp() - interval '31 days'
    ELSE clock_timestamp()
  END,
  delete_after = CASE
    WHEN :'deadline_mode' = 'due'
      THEN clock_timestamp() - interval '1 minute'
    ELSE clock_timestamp() + interval '30 days'
  END,
  next_attempt_at = NULL
WHERE user_id = :'user_id'::uuid;

COMMIT;
SQL

  ready="$(psql_local -qAt -v user_id="$user_id" \
    -v deadline_mode="$deadline_mode" <<'SQL'
SELECT EXISTS (
  SELECT 1
  FROM account_security.pending_account_deletions
  WHERE user_id = :'user_id'::uuid
    AND state = 'pending'
    AND (
      (
        :'deadline_mode' = 'due'
        AND delete_after <= clock_timestamp()
      )
      OR
      (
        :'deadline_mode' = 'not_due'
        AND delete_after > clock_timestamp()
      )
    )
    AND next_attempt_at IS NULL
);
SQL
)"

  [[ "$ready" == "t" ]] ||
    fail "Fixture creation failed validation for $user_id."

  printf '%s\n%s\n' "$user_id" "$email"
}

cleanup_fixture() {
  local user_id="$1"
  local email="$2"

  [[ -n "$user_id" && -n "$email" ]] || return 0

  # Delete only this exact synthetic user and its corresponding audit event.
  psql_local -q -v user_id="$user_id" -v email="$email" \
    >/dev/null <<'SQL'
DELETE FROM auth.users
WHERE id = :'user_id'::uuid
  AND email = :'email';

DELETE FROM account_security.account_deletion_events
WHERE email_fingerprint =
  account_security.email_fingerprint(:'email');
SQL
}

cleanup() {
  local original_status=$?
  local cleanup_failed=0
  local remaining=""
  local pid

  [[ "$CLEANUP_RUNNING" -eq 0 ]] || return
  CLEANUP_RUNNING=1

  trap - EXIT INT TERM

  # Terminate only database sessions created by this test run.
  if ! psql_local -q -c "
    SELECT pg_terminate_backend(pid)
    FROM pg_stat_activity
    WHERE application_name LIKE 'acctdel-%-$RUN_ID'
      AND pid <> pg_backend_pid();
  " >/dev/null; then
    echo "CLEANUP ERROR: could not terminate test database sessions." >&2
    cleanup_failed=1
  fi

  # Confirm all test sessions have disconnected before deleting fixtures.
  for ((i = 0; i < 200; i++)); do
    remaining="$(psql_local -qAtc "
      SELECT count(*)
      FROM pg_stat_activity
      WHERE application_name LIKE 'acctdel-%-$RUN_ID';
    " 2>/dev/null || true)"

    [[ "$remaining" == "0" ]] && break
    sleep 0.05
  done

  if [[ "$remaining" != "0" ]]; then
    echo "CLEANUP ERROR: test sessions remain; preserving fixtures." >&2
    cleanup_failed=1
  fi

  # Reap background shell processes.
  for pid in "${BACKGROUND_PIDS[@]:-}"; do
    if kill -0 "$pid" 2>/dev/null; then
      kill "$pid" 2>/dev/null || true
    fi
  done

  for pid in "${BACKGROUND_PIDS[@]:-}"; do
    wait "$pid" 2>/dev/null || true
  done

  if [[ "$cleanup_failed" -eq 0 ]]; then
    for fixture in \
      "USER_CANCEL_FIRST:EMAIL_CANCEL_FIRST" \
      "USER_WORKER_FIRST:EMAIL_WORKER_FIRST" \
      "USER_SKIP_LOCKED:EMAIL_SKIP_LOCKED"; do
      user_var="${fixture%%:*}"
      email_var="${fixture##*:}"
      cleanup_fixture "${!user_var}" "${!email_var}" || cleanup_failed=1
    done
  fi

  if [[ "$original_status" -eq 0 && "$cleanup_failed" -eq 0 ]]; then
    rm -rf "$TMP_DIR"
    echo "Fixture cleanup completed."
  else
    echo "Diagnostic logs retained at: $TMP_DIR" >&2
  fi

  if [[ "$original_status" -ne 0 || "$cleanup_failed" -ne 0 ]]; then
    exit 1
  fi
}

trap cleanup EXIT

echo "=== Account deletion concurrency regression tests ==="

echo
psql_local -qAtc "
  SELECT
    current_database() = '$PGDATABASE'
    AND to_regprocedure(
      'public.cancel_pending_account_deletion(uuid)'
    ) IS NOT NULL
    AND to_regprocedure(
      'public.claim_account_deletions(integer)'
    ) IS NOT NULL
    AND to_regclass(
      'account_security.pending_account_deletions'
    ) IS NOT NULL
    AND to_regclass(
      'account_security.account_deletion_events'
    ) IS NOT NULL;
" | grep -qx 't' ||
  fail "Local database identity or required account-deletion objects are invalid."

# -------------------------------------------------------------------
# Guard all pre-existing pending deletion rows.
# -------------------------------------------------------------------

echo
echo "Starting guard session for pre-existing deletion rows..."

GATE_GUARD=$((GATE_BASE + 10))

psql_app "$APP_GUARD" >"$TMP_DIR/guard.log" 2>&1 <<SQL &
BEGIN;

SELECT user_id
FROM account_security.pending_account_deletions
ORDER BY user_id
FOR UPDATE;

SELECT pg_advisory_xact_lock(${GATE_GUARD}::bigint);
SELECT pg_sleep(600);

COMMIT;
SQL

GUARD_PID=$!
BACKGROUND_PIDS+=("$GUARD_PID")
wait_for_advisory_lock "$APP_GUARD"

BASELINE="$(psql_local -qAtc "
  SELECT COALESCE(
    jsonb_agg(to_jsonb(d) ORDER BY d.user_id),
    '[]'::jsonb
  )::text
  FROM account_security.pending_account_deletions d;
")"

echo "Guard acquired row locks. Existing requests are protected."

# -------------------------------------------------------------------
# Scenario 1: cancellation wins before the deadline.
#
# The cancellation function deletes the row in its transaction. The
# transaction then waits at an advisory gate, keeping its row changes
# uncommitted while the worker runs. The worker must not claim it.
# -------------------------------------------------------------------

echo
echo "Scenario 1: cancellation wins before the deadline."

FIXTURE_OUTPUT="$(new_fixture "concurrency-cancel-first" "not_due")"
mapfile -t FIXTURE <<< "$FIXTURE_OUTPUT"
USER_CANCEL_FIRST="${FIXTURE[0]}"
EMAIL_CANCEL_FIRST="${FIXTURE[1]}"

APP_GATE="acctdel-gate-cancel-$RUN_ID"
APP_CANCEL="acctdel-cancel-first-$RUN_ID"
APP_CLAIM="acctdel-claim-cancel-first-$RUN_ID"
GATE_CANCEL=$((GATE_BASE + 1))

start_gate "$APP_GATE" "$GATE_CANCEL" "$TMP_DIR/cancel-gate.log"

psql_app "$APP_CANCEL" >"$TMP_DIR/scenario1-cancel.log" 2>&1 <<SQL &
BEGIN;

DO \$assert\$
DECLARE
  v_status text;
BEGIN
  v_status :=
    public.cancel_pending_account_deletion(
      '$USER_CANCEL_FIRST'::uuid
    );

  IF v_status <> 'CANCELLED' THEN
    RAISE EXCEPTION
      'TEST_FAILED: expected CANCELLED, received %',
      v_status;
  END IF;
END;
\$assert\$;

SELECT pg_advisory_xact_lock(${GATE_CANCEL}::bigint);

COMMIT;
SQL

CANCEL_PID=$!
BACKGROUND_PIDS+=("$CANCEL_PID")

wait_for_blocked_by "$APP_CANCEL" "$APP_GATE"

# The cancellation transaction has removed the row but has not committed.
# The worker must not return this fixture from its claim function.
psql_app "$APP_CLAIM" -qAtc "
  SELECT count(*)::text
  FROM public.claim_account_deletions(100) c
  WHERE c.user_id = '$USER_CANCEL_FIRST'::uuid;
" >"$TMP_DIR/scenario1-claim-count.txt"

SCENARIO1_CLAIM_COUNT="$(cat "$TMP_DIR/scenario1-claim-count.txt")"

[[ "$SCENARIO1_CLAIM_COUNT" == "0" ]] ||
  fail "Scenario 1: worker claimed a request being cancelled."

release_gate "$APP_GATE" "$LAST_PID"
wait_for_pid "$CANCEL_PID" "$TMP_DIR/scenario1-cancel.log" \
  "Scenario 1 cancellation"

SCENARIO1_STATE="$(psql_local -qAtc "
  SELECT count(*)::text
  FROM account_security.pending_account_deletions
  WHERE user_id = '$USER_CANCEL_FIRST'::uuid;
")"

[[ "$SCENARIO1_STATE" == "0" ]] ||
  fail "Scenario 1: cancellation did not remove its pending request."

echo "PASS: cancellation completed; worker did not claim the request."

# -------------------------------------------------------------------
# Scenario 2: worker claims first; cancellation waits.
# -------------------------------------------------------------------

echo
echo "Scenario 2: worker claims first; cancellation returns PROCESSING."

FIXTURE_OUTPUT="$(new_fixture "concurrency-worker-first" "due")"
mapfile -t FIXTURE <<< "$FIXTURE_OUTPUT"
USER_WORKER_FIRST="${FIXTURE[0]}"
EMAIL_WORKER_FIRST="${FIXTURE[1]}"

APP_GATE="acctdel-gate-worker-$RUN_ID"
APP_WORKER="acctdel-worker-first-$RUN_ID"
APP_CANCEL="acctdel-cancel-after-claim-$RUN_ID"
GATE_WORKER=$((GATE_BASE + 2))

start_gate "$APP_GATE" "$GATE_WORKER" "$TMP_DIR/worker-gate.log"

psql_app "$APP_WORKER" >"$TMP_DIR/scenario2-worker.log" 2>&1 <<SQL &
BEGIN;

DO \$assert\$
DECLARE
  v_count integer;
BEGIN
  SELECT count(*)
  INTO v_count
  FROM public.claim_account_deletions(100) c
  WHERE c.user_id = '$USER_WORKER_FIRST'::uuid;

  IF v_count <> 1 THEN
    RAISE EXCEPTION
      'TEST_FAILED: expected one worker claim, received %',
      v_count;
  END IF;
END;
\$assert\$;

SELECT pg_advisory_xact_lock(${GATE_WORKER}::bigint);

COMMIT;
SQL

WORKER_PID=$!
BACKGROUND_PIDS+=("$WORKER_PID")

# Worker has claimed and holds the row lock while waiting at the gate.
wait_for_blocked_by "$APP_WORKER" "$APP_GATE"

psql_app "$APP_CANCEL" >"$TMP_DIR/scenario2-cancel.log" 2>&1 <<SQL &
BEGIN;

DO \$assert\$
DECLARE
  v_status text;
BEGIN
  v_status :=
    public.cancel_pending_account_deletion(
      '$USER_WORKER_FIRST'::uuid
    );

  IF v_status <> 'PROCESSING' THEN
    RAISE EXCEPTION
      'TEST_FAILED: expected PROCESSING, received %',
      v_status;
  END IF;
END;
\$assert\$;

COMMIT;
SQL

CANCEL_PID=$!
BACKGROUND_PIDS+=("$CANCEL_PID")

wait_for_blocked_by "$APP_CANCEL" "$APP_WORKER"

# Releasing the gate lets the worker commit its claim. Cancellation then
# acquires the row lock and observes the processing state.
release_gate "$APP_GATE" "$LAST_PID"

wait_for_pid "$WORKER_PID" "$TMP_DIR/scenario2-worker.log" \
  "Scenario 2 worker"
wait_for_pid "$CANCEL_PID" "$TMP_DIR/scenario2-cancel.log" \
  "Scenario 2 cancellation"

SCENARIO2_STATE="$(psql_local -qAtc "
  SELECT CASE
    WHEN state = 'processing'
      AND lease_token IS NOT NULL
      AND attempt_count = 1
    THEN 'PASS'
    ELSE 'FAIL'
  END
  FROM account_security.pending_account_deletions
  WHERE user_id = '$USER_WORKER_FIRST'::uuid;
")"

[[ "$SCENARIO2_STATE" == "PASS" ]] ||
  fail "Scenario 2: expected processing state, lease, and attempt count 1."

echo "PASS: worker claimed first; cancellation waited and returned PROCESSING."

# -------------------------------------------------------------------
# Scenario 3: SKIP LOCKED skips a due request held by another session.
# -------------------------------------------------------------------

echo
echo "Scenario 3: worker skips a locked, eligible deletion request."

FIXTURE_OUTPUT="$(new_fixture "concurrency-skip-locked" "due")"
mapfile -t FIXTURE <<< "$FIXTURE_OUTPUT"
USER_SKIP_LOCKED="${FIXTURE[0]}"
EMAIL_SKIP_LOCKED="${FIXTURE[1]}"

APP_GATE="acctdel-gate-skip-locked-$RUN_ID"
APP_HOLDER="acctdel-holder-skip-locked-$RUN_ID"
APP_CLAIM="acctdel-claim-skip-locked-$RUN_ID"
GATE_SKIP_LOCKED=$((GATE_BASE + 3))

start_gate "$APP_GATE" "$GATE_SKIP_LOCKED" "$TMP_DIR/skip-locked-gate.log"

psql_app "$APP_HOLDER" >"$TMP_DIR/scenario3-holder.log" 2>&1 <<SQL &
BEGIN;

SELECT user_id
FROM account_security.pending_account_deletions
WHERE user_id = '$USER_SKIP_LOCKED'::uuid
FOR UPDATE;

SELECT pg_advisory_xact_lock(${GATE_SKIP_LOCKED}::bigint);

COMMIT;
SQL

HOLDER_PID=$!
BACKGROUND_PIDS+=("$HOLDER_PID")

# The holder is blocked at the gate only after its SELECT FOR UPDATE.
wait_for_blocked_by "$APP_HOLDER" "$APP_GATE"

# This invokes the real global claim function while the target row is
# eligible but locked by the holder. It must skip the target.
psql_app "$APP_CLAIM" -qAtc "
  SELECT count(*)::text
  FROM public.claim_account_deletions(100) c
  WHERE c.user_id = '$USER_SKIP_LOCKED'::uuid;
" >"$TMP_DIR/scenario3-claim-count.txt"

SCENARIO3_CLAIM_COUNT="$(cat "$TMP_DIR/scenario3-claim-count.txt")"

[[ "$SCENARIO3_CLAIM_COUNT" == "0" ]] ||
  fail "Scenario 3: worker claimed a row locked by another transaction."

release_gate "$APP_GATE" "$LAST_PID"
wait_for_pid "$HOLDER_PID" "$TMP_DIR/scenario3-holder.log" \
  "Scenario 3 row-lock holder"

SCENARIO3_STATE="$(psql_local -qAtc "
  SELECT CASE
    WHEN state = 'pending'
      AND lease_token IS NULL
      AND attempt_count = 0
      AND delete_after <= clock_timestamp()
    THEN 'PASS'
    ELSE 'FAIL'
  END
  FROM account_security.pending_account_deletions
  WHERE user_id = '$USER_SKIP_LOCKED'::uuid;
")"

[[ "$SCENARIO3_STATE" == "PASS" ]] ||
  fail "Scenario 3: skipped request was unexpectedly changed."

echo "PASS: worker skipped the locked, eligible request."

# -------------------------------------------------------------------
# Verify pre-existing rows remain byte-for-byte equivalent as JSON.
# -------------------------------------------------------------------

echo
echo "Verifying pre-existing deletion rows were not modified..."

CURRENT_SNAPSHOT="$(psql_local -qAtc "
  SELECT COALESCE(
    jsonb_agg(to_jsonb(d) ORDER BY d.user_id),
    '[]'::jsonb
  )::text
  FROM account_security.pending_account_deletions d
  WHERE user_id NOT IN (
    '$USER_CANCEL_FIRST'::uuid,
    '$USER_WORKER_FIRST'::uuid,
    '$USER_SKIP_LOCKED'::uuid
  );
")"

[[ "$CURRENT_SNAPSHOT" == "$BASELINE" ]] ||
  fail "Pre-existing deletion rows changed during the concurrency test."

echo "PASS: all pre-existing deletion rows remain unchanged."

echo
echo "PASS: all three account-deletion concurrency scenarios."
