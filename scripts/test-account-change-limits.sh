#!/usr/bin/env bash
set -Eeuo pipefail

# Local and explicitly opted-in CI regression tests for account-change limits.
# Sequential tests are rolled back. The concurrency fixture is deleted on exit.

: "${PGHOST:=/tmp}"
: "${PGPORT:=55432}"
: "${PGUSER:=postgres}"
: "${PGDATABASE:=social_rate_limit_test}"
export PGHOST PGPORT PGUSER PGDATABASE

LOCAL_TEST_TARGET=false
CI_TEST_TARGET=false

if [[ "$PGHOST" == "/tmp" && "$PGPORT" == "55432" ]]; then
  LOCAL_TEST_TARGET=true
fi

# GitHub Actions must explicitly opt in to its isolated PostgreSQL service.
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

# Confirm this is the expected isolated database and that required objects exist.
"${PSQL[@]}" <<'SQL'
DO $guard$
BEGIN
  IF current_database() <> 'social_rate_limit_test' THEN
    RAISE EXCEPTION 'Unexpected database: %', current_database();
  END IF;

  IF to_regclass('auth.users') IS NULL
     OR to_regclass('private.account_change_events') IS NULL
     OR to_regprocedure('private.enforce_account_change_limits()') IS NULL
     OR to_regprocedure('public.get_current_password_change_limit()') IS NULL THEN
    RAISE EXCEPTION 'Required account-change rate-limit objects are missing';
  END IF;
END
$guard$;
SQL

printf '%s\n' 'Running password-limit RPC security tests...'

"${PSQL[@]}" <<'SQL'
BEGIN;

DO $rpc_security$
DECLARE
  v_user_id uuid := gen_random_uuid();
  v_other_user_id uuid := gen_random_uuid();
  v_status text;
BEGIN
  -- Verify execution privileges.
  IF NOT has_function_privilege(
    'authenticated',
    'public.get_current_password_change_limit()',
    'EXECUTE'
  ) THEN
    RAISE EXCEPTION 'authenticated must be able to execute the status RPC';
  END IF;

  IF has_function_privilege(
    'anon',
    'public.get_current_password_change_limit()',
    'EXECUTE'
  ) THEN
    RAISE EXCEPTION 'anon must not be able to execute the status RPC';
  END IF;

  -- Authenticated users must not be able to read audit records directly.
  IF has_table_privilege(
    'authenticated',
    'private.account_change_events',
    'SELECT'
  ) THEN
    RAISE EXCEPTION 'authenticated must not read private audit records';
  END IF;

  -- The function must not accept a caller-supplied user ID.
  IF to_regprocedure(
    'public.get_current_password_change_limit(uuid)'
  ) IS NOT NULL THEN
    RAISE EXCEPTION 'Unexpected user-ID accepting RPC overload exists';
  END IF;

  INSERT INTO auth.users (id, email, encrypted_password)
  VALUES
    (
      v_user_id,
      'rpc-test-' || v_user_id || '@example.invalid',
      'test-password'
    ),
    (
      v_other_user_id,
      'rpc-test-' || v_other_user_id || '@example.invalid',
      'test-password'
    );

  -- Seed four successful password-change audit events for one user.
  INSERT INTO private.account_change_events (
    user_id,
    change_type,
    changed_at
  )
  SELECT
    v_user_id,
    'password',
    clock_timestamp() - interval '1 hour'
  FROM generate_series(1, 4);

  -- The other authenticated user must not see the first user's limit.
  PERFORM set_config(
    'request.jwt.claim.sub',
    v_other_user_id::text,
    true
  );

  PERFORM set_config(
    'request.jwt.claims',
    json_build_object(
      'sub', v_other_user_id::text,
      'role', 'authenticated'
    )::text,
    true
  );

  v_status := public.get_current_password_change_limit();

  IF v_status IS NOT NULL THEN
    RAISE EXCEPTION
      'RPC exposed another user''s password limit: %',
      v_status;
  END IF;

  -- The user with four events must see their own 24-hour limit.
  PERFORM set_config(
    'request.jwt.claim.sub',
    v_user_id::text,
    true
  );

  PERFORM set_config(
    'request.jwt.claims',
    json_build_object(
      'sub', v_user_id::text,
      'role', 'authenticated'
    )::text,
    true
  );

  v_status := public.get_current_password_change_limit();

  IF v_status IS DISTINCT FROM 'PASSWORD_CHANGE_LIMIT_24H' THEN
    RAISE EXCEPTION
      'Expected PASSWORD_CHANGE_LIMIT_24H, received %',
      v_status;
  END IF;

  -- Unauthenticated invocation must fail closed.
  PERFORM set_config('request.jwt.claim.sub', '', true);
  PERFORM set_config('request.jwt.claims', '{}', true);

  BEGIN
    PERFORM public.get_current_password_change_limit();

    RAISE EXCEPTION
      'Expected unauthenticated RPC call to be rejected';
  EXCEPTION
    WHEN insufficient_privilege THEN
      NULL;
  END;
END
$rpc_security$;

ROLLBACK;
SQL

printf '%s\n' 'Password-limit RPC security tests passed.'
printf '%s\n' 'Running transactional rate-limit tests...'

"${PSQL[@]}" <<'SQL'
BEGIN;

DO $success_and_noop$
DECLARE
  v_user uuid := gen_random_uuid();
  v_events bigint;
BEGIN
  INSERT INTO auth.users (id, email, encrypted_password)
  VALUES (
    v_user,
    'limit-test-' || v_user || '@example.invalid',
    'test-password-0'
  );

  UPDATE auth.users
  SET email = 'limit-test-updated-' || v_user || '@example.invalid'
  WHERE id = v_user;

  UPDATE auth.users
  SET encrypted_password = 'test-password-1'
  WHERE id = v_user;

  SELECT count(*) INTO v_events
  FROM private.account_change_events
  WHERE user_id = v_user;

  IF v_events <> 2 THEN
    RAISE EXCEPTION
      'Expected 2 audit events after successful email/password changes; got %',
      v_events;
  END IF;

  -- No-op updates must not create audit events.
  UPDATE auth.users
  SET email = email, encrypted_password = encrypted_password
  WHERE id = v_user;

  SELECT count(*) INTO v_events
  FROM private.account_change_events
  WHERE user_id = v_user;

  IF v_events <> 2 THEN
    RAISE EXCEPTION
      'No-op updates changed audit count; expected 2, got %',
      v_events;
  END IF;
END
$success_and_noop$;

CREATE FUNCTION pg_temp.assert_limit_rejected(
  p_change_type text,
  p_window text,
  p_seed_count integer,
  p_expected_message text
)
RETURNS void
LANGUAGE plpgsql
AS $test$
DECLARE
  v_user uuid := gen_random_uuid();
  v_email text := 'limit-test-' || gen_random_uuid() || '@example.invalid';
  v_password text := 'test-password-initial';
  v_actual_message text;
  v_events bigint;
  v_expected_email text;
  v_expected_password text;
BEGIN
  INSERT INTO auth.users (id, email, encrypted_password)
  VALUES (v_user, v_email, v_password);

  INSERT INTO private.account_change_events (
    user_id,
    change_type,
    changed_at
  )
  SELECT
    v_user,
    p_change_type,
    CASE p_window
      WHEN '24h' THEN clock_timestamp() - interval '1 hour'
      WHEN '14d' THEN clock_timestamp() - interval '2 days'
      WHEN '31d' THEN clock_timestamp() - interval '20 days'
      ELSE NULL
    END
  FROM generate_series(1, p_seed_count);

  v_expected_email := v_email;
  v_expected_password := v_password;

  BEGIN
    IF p_change_type = 'email' THEN
      UPDATE auth.users
      SET email = 'limit-test-rejected-' || v_user || '@example.invalid'
      WHERE id = v_user;
    ELSE
      UPDATE auth.users
      SET encrypted_password = 'test-password-rejected'
      WHERE id = v_user;
    END IF;

    RAISE EXCEPTION
      'Expected limit rejection %, but update succeeded',
      p_expected_message;
  EXCEPTION
    WHEN OTHERS THEN
      GET STACKED DIAGNOSTICS
        v_actual_message = MESSAGE_TEXT;

      IF v_actual_message <> p_expected_message THEN
        RAISE EXCEPTION
          'Expected error %, got %',
          p_expected_message,
          v_actual_message;
      END IF;
  END;

  IF (SELECT email FROM auth.users WHERE id = v_user)
       IS DISTINCT FROM v_expected_email
     OR
     (SELECT encrypted_password FROM auth.users WHERE id = v_user)
       IS DISTINCT FROM v_expected_password THEN
    RAISE EXCEPTION
      'Rejected % update changed auth.users row',
      p_change_type;
  END IF;

  SELECT count(*) INTO v_events
  FROM private.account_change_events
  WHERE user_id = v_user
    AND change_type = p_change_type;

  IF v_events <> p_seed_count THEN
    RAISE EXCEPTION
      'Rejected % update changed audit count: expected %, got %',
      p_change_type,
      p_seed_count,
      v_events;
  END IF;
END
$test$;

-- Email: 2/24h, 4/14d, 5/31d.
SELECT pg_temp.assert_limit_rejected(
  'email', '24h', 2, 'EMAIL_CHANGE_LIMIT_24H'
);
SELECT pg_temp.assert_limit_rejected(
  'email', '14d', 4, 'EMAIL_CHANGE_LIMIT_14D'
);
SELECT pg_temp.assert_limit_rejected(
  'email', '31d', 5, 'EMAIL_CHANGE_LIMIT_31D'
);

-- Password: 4/24h, 8/14d, 10/31d.
-- Password resets use the same encrypted_password update.
SELECT pg_temp.assert_limit_rejected(
  'password', '24h', 4, 'PASSWORD_CHANGE_LIMIT_24H'
);
SELECT pg_temp.assert_limit_rejected(
  'password', '14d', 8, 'PASSWORD_CHANGE_LIMIT_14D'
);
SELECT pg_temp.assert_limit_rejected(
  'password', '31d', 10, 'PASSWORD_CHANGE_LIMIT_31D'
);

ROLLBACK;
SQL

printf '%s\n' 'Sequential tests passed.'
printf '%s\n' 'Running concurrent email-change test...'

CONCURRENCY_USER="$(
  "${PSQL[@]}" -Atc "
    INSERT INTO auth.users (id, email, encrypted_password)
    VALUES (
      gen_random_uuid(),
      'limit-concurrency-' || gen_random_uuid() || '@example.invalid',
      'test-password'
    )
    RETURNING id;
  "
)"

if [[ -z "$CONCURRENCY_USER" ]]; then
  printf 'Could not create concurrency fixture user.\n' >&2
  exit 1
fi

TMP_A=""
TMP_B=""

cleanup() {
  if [[ -n "${CONCURRENCY_USER:-}" ]]; then
    "${PSQL[@]}" \
      -c "DELETE FROM auth.users WHERE id = '${CONCURRENCY_USER}'::uuid;" \
      >/dev/null 2>&1 || true
  fi

  rm -f "${TMP_A:-}" "${TMP_B:-}"
}

trap cleanup EXIT INT TERM

"${PSQL[@]}" \
  -c "
    INSERT INTO private.account_change_events (
      user_id,
      change_type,
      changed_at
    )
    VALUES (
      '${CONCURRENCY_USER}'::uuid,
      'email',
      clock_timestamp() - interval '1 hour'
    );
  " >/dev/null

TMP_A="$(mktemp)"
TMP_B="$(mktemp)"

set +e

"${PSQL[@]}" -c "
  SELECT pg_sleep(0.3);
  UPDATE auth.users
  SET email = 'concurrency-a-${CONCURRENCY_USER}@example.invalid'
  WHERE id = '${CONCURRENCY_USER}'::uuid;
" >"$TMP_A" 2>&1 &
PID_A=$!

"${PSQL[@]}" -c "
  SELECT pg_sleep(0.3);
  UPDATE auth.users
  SET email = 'concurrency-b-${CONCURRENCY_USER}@example.invalid'
  WHERE id = '${CONCURRENCY_USER}'::uuid;
" >"$TMP_B" 2>&1 &
PID_B=$!

wait "$PID_A"
STATUS_A=$?

wait "$PID_B"
STATUS_B=$?

set -e

SUCCESS_COUNT=0
FAIL_COUNT=0

[[ "$STATUS_A" -eq 0 ]] \
  && SUCCESS_COUNT=$((SUCCESS_COUNT + 1)) \
  || FAIL_COUNT=$((FAIL_COUNT + 1))

[[ "$STATUS_B" -eq 0 ]] \
  && SUCCESS_COUNT=$((SUCCESS_COUNT + 1)) \
  || FAIL_COUNT=$((FAIL_COUNT + 1))

if [[ "$SUCCESS_COUNT" -ne 1 || "$FAIL_COUNT" -ne 1 ]]; then
  printf \
    'Concurrency test expected one success and one rejection; statuses were A=%s B=%s.\n' \
    "$STATUS_A" "$STATUS_B" >&2

  cat "$TMP_A" "$TMP_B" >&2
  exit 1
fi

if ! grep -q 'EMAIL_CHANGE_LIMIT_24H' "$TMP_A" "$TMP_B"; then
  printf \
    'Concurrency test rejection did not report EMAIL_CHANGE_LIMIT_24H.\n' \
    >&2

  cat "$TMP_A" "$TMP_B" >&2
  exit 1
fi

FINAL_EVENT_COUNT="$(
  "${PSQL[@]}" -Atc "
    SELECT count(*)
    FROM private.account_change_events
    WHERE user_id = '${CONCURRENCY_USER}'::uuid
      AND change_type = 'email';
  "
)"

if [[ "$FINAL_EVENT_COUNT" != "2" ]]; then
  printf \
    'Concurrency test expected 2 total email audit events (one seed + one success), got %s.\n' \
    "$FINAL_EVENT_COUNT" >&2
  exit 1
fi

printf '%s\n' \
  'Concurrency test passed: exactly one concurrent change succeeded and one was rejected.'

printf '%s\n' 'All account-change rate-limit tests passed.'
