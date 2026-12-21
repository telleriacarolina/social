#!/usr/bin/env bash
set -Eeuo pipefail

: "${PGHOST:=/tmp}"
: "${PGPORT:=55432}"
: "${PGUSER:=postgres}"
: "${PGDATABASE:=social_rate_limit_test}"
export PGHOST PGPORT PGUSER PGDATABASE

LOCAL_TEST_TARGET=false
CI_TEST_TARGET=false

if [[ ( "$PGHOST" == "/tmp" && "$PGPORT" == "55432" ) ||
      ( "$PGHOST" == "/var/run/postgresql" && "$PGPORT" == "5432" ) ]]; then
  LOCAL_TEST_TARGET=true
fi

if [[ "${CI:-}" == "true" &&
      "${ACCOUNT_CHANGE_LIMIT_TEST_CI:-}" == "true" &&
      "$PGHOST" == "127.0.0.1" &&
      "$PGPORT" == "5432" ]]; then
  CI_TEST_TARGET=true
fi

if [[ "$PGDATABASE" != "social_rate_limit_test" ||
      ( "$LOCAL_TEST_TARGET" != "true" && "$CI_TEST_TARGET" != "true" ) ]]; then
  printf 'Refusing to run: expected the isolated local test DB or explicitly opted-in CI DB.\n' >&2
  exit 2
fi

PSQL=(psql -X -v ON_ERROR_STOP=1 -q)

"${PSQL[@]}" <<'SQL'
DO $guard$
BEGIN
  IF current_database() <> 'social_rate_limit_test' THEN
    RAISE EXCEPTION 'Unexpected database: %', current_database();
  END IF;

  IF to_regclass('auth.users') IS NULL
     OR to_regclass('account_security.account_change_events') IS NULL
     OR to_regprocedure('account_security.enforce_account_change_limits()') IS NULL THEN
    RAISE EXCEPTION 'Required account-change rate-limit objects are missing';
  END IF;
END
$guard$;
SQL

COORDINATOR_PID=''
CLIENT_A_PID=''
CLIENT_B_PID=''
CONCURRENCY_USER=''
TMP_A=''
TMP_B=''
COORDINATOR_LOG=''

cleanup() {
  local exit_status=$?

  for child_pid in \
    "${CLIENT_A_PID:-}" \
    "${CLIENT_B_PID:-}" \
    "${COORDINATOR_PID:-}"; do
    if [[ -n "$child_pid" ]]; then
      kill "$child_pid" >/dev/null 2>&1 || true
      wait "$child_pid" >/dev/null 2>&1 || true
    fi
  done

  if [[ -n "${CONCURRENCY_USER:-}" &&
        "$CONCURRENCY_USER" =~ ^[0-9a-fA-F-]{36}$ ]]; then
    "${PSQL[@]}" \
      -c "DELETE FROM auth.users WHERE id = '${CONCURRENCY_USER}'::uuid;" \
      >/dev/null 2>&1 || true
  fi

  rm -f "${TMP_A:-}" "${TMP_B:-}" "${COORDINATOR_LOG:-}"
  return "$exit_status"
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

run_concurrency_case() {
  local scenario="$1"
  local expected_error="$2"
  local barrier_key=771122334455
  local coordinator_app="account_change_${scenario}_coordinator"
  local client_a_app="account_change_${scenario}_client_a"
  local client_b_app="account_change_${scenario}_client_b"
  local coordinator_locked=false
  local both_waiting=false
  local coordinator_backend=''
  local status_a=0
  local status_b=0
  local success_count=0
  local failure_count=0
  local email_event_count=0
  local password_event_count=0
  local update_a=''
  local update_b=''

  printf 'Running concurrent %s update test...\n' "$scenario"

  CONCURRENCY_USER="$(
    "${PSQL[@]}" -Atc "
      INSERT INTO auth.users (id, email, encrypted_password)
      VALUES (
        gen_random_uuid(),
        'concurrency-${scenario}-' || gen_random_uuid() || '@example.invalid',
        'concurrency-password-initial'
      )
      RETURNING id;
    "
  )"

  if [[ ! "$CONCURRENCY_USER" =~ ^[0-9a-fA-F-]{36}$ ]]; then
    printf 'Could not create a valid concurrency fixture user ID.\n' >&2
    return 1
  fi

  case "$scenario" in
    password)
      # Three existing events leave one successful password update available.
      "${PSQL[@]}" -c "
        INSERT INTO account_security.account_change_events (
          user_id, change_type, changed_at
        )
        SELECT
          '${CONCURRENCY_USER}'::uuid,
          'password',
          clock_timestamp() - interval '1 hour'
        FROM generate_series(1, 3);
      " >/dev/null

      update_a="
        UPDATE auth.users
        SET encrypted_password = 'concurrency-password-a-${CONCURRENCY_USER}'
        WHERE id = '${CONCURRENCY_USER}'::uuid;
      "
      update_b="
        UPDATE auth.users
        SET encrypted_password = 'concurrency-password-b-${CONCURRENCY_USER}'
        WHERE id = '${CONCURRENCY_USER}'::uuid;
      "
      ;;

    combined)
      # One email and three password events leave one combined update
      # available under both 24-hour limits.
      "${PSQL[@]}" -c "
        INSERT INTO account_security.account_change_events (
          user_id, change_type, changed_at
        )
        VALUES (
          '${CONCURRENCY_USER}'::uuid,
          'email',
          clock_timestamp() - interval '1 hour'
        );

        INSERT INTO account_security.account_change_events (
          user_id, change_type, changed_at
        )
        SELECT
          '${CONCURRENCY_USER}'::uuid,
          'password',
          clock_timestamp() - interval '1 hour'
        FROM generate_series(1, 3);
      " >/dev/null

      update_a="
        UPDATE auth.users
        SET
          email = 'concurrency-combined-a-${CONCURRENCY_USER}@example.invalid',
          encrypted_password = 'concurrency-combined-password-a-${CONCURRENCY_USER}'
        WHERE id = '${CONCURRENCY_USER}'::uuid;
      "
      update_b="
        UPDATE auth.users
        SET
          email = 'concurrency-combined-b-${CONCURRENCY_USER}@example.invalid',
          encrypted_password = 'concurrency-combined-password-b-${CONCURRENCY_USER}'
        WHERE id = '${CONCURRENCY_USER}'::uuid;
      "
      ;;

    *)
      printf 'Unknown concurrency scenario: %s\n' "$scenario" >&2
      return 2
      ;;
  esac

  TMP_A="$(mktemp)"
  TMP_B="$(mktemp)"
  COORDINATOR_LOG="$(mktemp)"

  # Hold a barrier advisory lock until both clients are waiting on it.
  PGAPPNAME="$coordinator_app" "${PSQL[@]}" -c "
    BEGIN;
    SELECT pg_advisory_xact_lock(${barrier_key});
    SELECT pg_sleep(60);
    COMMIT;
  " >"$COORDINATOR_LOG" 2>&1 &
  COORDINATOR_PID=$!

  for _ in $(seq 1 100); do
    if "${PSQL[@]}" -Atc "
      SELECT count(*)
      FROM pg_locks l
      JOIN pg_stat_activity a ON a.pid = l.pid
      WHERE a.application_name = '${coordinator_app}'
        AND l.locktype = 'advisory'
        AND l.granted;
    " | grep -qx '1'; then
      coordinator_locked=true
      break
    fi
    sleep 0.05
  done

  if [[ "$coordinator_locked" != "true" ]]; then
    printf 'Concurrency coordinator did not acquire its barrier lock.\n' >&2
    cat "$COORDINATOR_LOG" >&2
    return 1
  fi

  PGAPPNAME="$client_a_app" "${PSQL[@]}" -c "
    SELECT pg_advisory_lock(${barrier_key});
    SELECT pg_advisory_unlock(${barrier_key});
    ${update_a}
  " >"$TMP_A" 2>&1 &
  CLIENT_A_PID=$!

  PGAPPNAME="$client_b_app" "${PSQL[@]}" -c "
    SELECT pg_advisory_lock(${barrier_key});
    SELECT pg_advisory_unlock(${barrier_key});
    ${update_b}
  " >"$TMP_B" 2>&1 &
  CLIENT_B_PID=$!

  for _ in $(seq 1 200); do
    local waiting_count

    waiting_count="$("${PSQL[@]}" -Atc "
      SELECT count(*)
      FROM pg_stat_activity
      WHERE application_name IN (
        '${client_a_app}',
        '${client_b_app}'
      )
        AND wait_event_type = 'Lock'
        AND wait_event = 'advisory';
    ")"

    if [[ "$waiting_count" == "2" ]]; then
      both_waiting=true
      break
    fi
    sleep 0.05
  done

  if [[ "$both_waiting" != "true" ]]; then
    printf 'Both %s clients did not reach the concurrency barrier.\n' \
      "$scenario" >&2
    cat "$COORDINATOR_LOG" "$TMP_A" "$TMP_B" >&2
    return 1
  fi

  coordinator_backend="$("${PSQL[@]}" -Atc "
    SELECT pid
    FROM pg_stat_activity
    WHERE application_name = '${coordinator_app}'
    LIMIT 1;
  ")"

  if [[ ! "$coordinator_backend" =~ ^[0-9]+$ ]]; then
    printf 'Could not identify the %s coordinator backend.\n' \
      "$scenario" >&2
    return 1
  fi

  "${PSQL[@]}" \
    -c "SELECT pg_cancel_backend(${coordinator_backend});" \
    >/dev/null

  wait "$COORDINATOR_PID" >/dev/null 2>&1 || true
  COORDINATOR_PID=''

  wait "$CLIENT_A_PID" || status_a=$?
  wait "$CLIENT_B_PID" || status_b=$?
  CLIENT_A_PID=''
  CLIENT_B_PID=''

  [[ "$status_a" -eq 0 ]] && success_count=$((success_count + 1)) \
    || failure_count=$((failure_count + 1))
  [[ "$status_b" -eq 0 ]] && success_count=$((success_count + 1)) \
    || failure_count=$((failure_count + 1))

  if [[ "$success_count" -ne 1 || "$failure_count" -ne 1 ]]; then
    printf '%s concurrency expected one success and one rejection; statuses A=%s B=%s.\n' \
      "$scenario" "$status_a" "$status_b" >&2
    cat "$TMP_A" "$TMP_B" >&2
    return 1
  fi

  if ! grep -q "$expected_error" "$TMP_A" "$TMP_B"; then
    printf '%s concurrency rejection did not report %s.\n' \
      "$scenario" "$expected_error" >&2
    cat "$TMP_A" "$TMP_B" >&2
    return 1
  fi

  email_event_count="$("${PSQL[@]}" -Atc "
    SELECT count(*)
    FROM account_security.account_change_events
    WHERE user_id = '${CONCURRENCY_USER}'::uuid
      AND change_type = 'email';
  ")"

  password_event_count="$("${PSQL[@]}" -Atc "
    SELECT count(*)
    FROM account_security.account_change_events
    WHERE user_id = '${CONCURRENCY_USER}'::uuid
      AND change_type = 'password';
  ")"

  case "$scenario" in
    password)
      if [[ "$email_event_count" != "0" ||
            "$password_event_count" != "4" ]]; then
        printf 'Password concurrency expected 0 email and 4 password events; got %s and %s.\n' \
          "$email_event_count" "$password_event_count" >&2
        return 1
      fi
      ;;

    combined)
      if [[ "$email_event_count" != "2" ||
            "$password_event_count" != "4" ]]; then
        printf 'Combined concurrency expected 2 email and 4 password events; got %s and %s.\n' \
          "$email_event_count" "$password_event_count" >&2
        return 1
      fi
      ;;
  esac

  printf '%s concurrency passed: exactly one update succeeded and one was rejected.\n' \
    "$scenario"

  # Remove this fixture before the next case. The EXIT trap remains a
  # fallback if the script exits before this cleanup completes.
  "${PSQL[@]}" \
    -c "DELETE FROM auth.users WHERE id = '${CONCURRENCY_USER}'::uuid;" \
    >/dev/null

  CONCURRENCY_USER=''
  rm -f "$TMP_A" "$TMP_B" "$COORDINATOR_LOG"
  TMP_A=''
  TMP_B=''
  COORDINATOR_LOG=''
}

run_concurrency_case \
  "password" \
  "PASSWORD_CHANGE_LIMIT_24H"

run_concurrency_case \
  "combined" \
  "EMAIL_CHANGE_LIMIT_24H"

printf '%s\n' 'All additional account-change concurrency tests passed.'