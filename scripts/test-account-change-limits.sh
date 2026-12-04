#!/usr/bin/env bash
set -Eeuo pipefail

# Local and explicitly opted-in CI regression tests for account-change limits.
# Sequential SQL tests run in rolled-back transactions. The concurrency fixture
# is removed by the EXIT trap, including when the test is interrupted.

: "${PGHOST:=/tmp}"
: "${PGPORT:=55432}"
: "${PGUSER:=postgres}"
: "${PGDATABASE:=social_rate_limit_test}"
export PGHOST PGPORT PGUSER PGDATABASE

LOCAL_TEST_TARGET=false
CI_TEST_TARGET=false
HELIUM_LOCAL_TEST_TARGET=false

if [[ ( "$PGHOST" == "/tmp" && "$PGPORT" == "55432" ) ||
      ( "$PGHOST" == "/var/run/postgresql" && "$PGPORT" == "5432" ) ]]; then
  LOCAL_TEST_TARGET=true
fi

# Replit's verified PostgreSQL connection uses the helium Unix-socket endpoint.
# Require an explicit opt-in and verify the actual connection below.
if [[ "${ACCOUNT_CHANGE_LIMIT_TEST_LOCAL:-}" == "true" &&
      "$PGHOST" == "helium" &&
      "$PGPORT" == "5432" ]]; then
  LOCAL_TEST_TARGET=true
  HELIUM_LOCAL_TEST_TARGET=true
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

# The helium exception is valid only when PostgreSQL confirms a Unix-socket
# connection to the exact disposable database and expected server port.
if [[ "$HELIUM_LOCAL_TEST_TARGET" == "true" ]]; then
  "${PSQL[@]}" <<'SQL'
DO $connection_guard$
BEGIN
  IF current_database() <> 'social_rate_limit_test' THEN
    RAISE EXCEPTION 'Unexpected database for helium local test connection';
  END IF;

  IF current_setting('port') <> '5432' THEN
    RAISE EXCEPTION 'Unexpected PostgreSQL port for helium local test connection';
  END IF;

  IF inet_client_addr() IS NOT NULL OR inet_server_addr() IS NOT NULL THEN
    RAISE EXCEPTION 'The helium local test connection must use a Unix socket';
  END IF;
END
$connection_guard$;
SQL
fi

# Confirm the target database and all migration objects before running tests.
"${PSQL[@]}" <<'SQL'
DO $guard$
BEGIN
  IF current_database() <> 'social_rate_limit_test' THEN
    RAISE EXCEPTION 'Unexpected database: %', current_database();
  END IF;

  IF to_regclass('auth.users') IS NULL
     OR to_regclass('account_security.account_change_events') IS NULL
     OR to_regprocedure('account_security.enforce_account_change_limits()') IS NULL
     OR to_regprocedure('public.get_current_password_change_limit()') IS NULL THEN
    RAISE EXCEPTION 'Required account-change rate-limit objects are missing';
  END IF;
END
$guard$;
SQL

printf '%s\n' 'Running database privilege and RPC security tests...'

"${PSQL[@]}" <<'SQL'
BEGIN;

DO $privileges$
DECLARE
  v_rpc_oid oid := 'public.get_current_password_change_limit()'::regprocedure;
  v_trigger_oid oid := 'account_security.enforce_account_change_limits()'::regprocedure;
  v_role text;
  v_privilege text;
  v_has_privilege boolean;
BEGIN
  -- The RPC must be SECURITY DEFINER with an explicitly empty search_path.
  IF NOT EXISTS (
    SELECT 1
    FROM pg_proc p
    WHERE p.oid = v_rpc_oid
      AND p.prosecdef
      AND EXISTS (
        SELECT 1
        FROM pg_options_to_table(p.proconfig) option
        WHERE option.option_name = 'search_path'
          AND btrim(option.option_value, '"') = ''
      )
  ) THEN
    RAISE EXCEPTION 'Password-limit RPC must be SECURITY DEFINER with empty search_path';
  END IF;

  -- The trigger function has the same hardening requirements.
  IF NOT EXISTS (
    SELECT 1
    FROM pg_proc p
    WHERE p.oid = v_trigger_oid
      AND p.prosecdef
      AND EXISTS (
        SELECT 1
        FROM pg_options_to_table(p.proconfig) option
        WHERE option.option_name = 'search_path'
          AND btrim(option.option_value, '"') = ''
      )
  ) THEN
    RAISE EXCEPTION 'Rate-limit trigger must be SECURITY DEFINER with empty search_path';
  END IF;

  IF NOT has_function_privilege('authenticated', v_rpc_oid, 'EXECUTE') THEN
    RAISE EXCEPTION 'authenticated must be able to execute the status RPC';
  END IF;

  FOREACH v_role IN ARRAY ARRAY['anon', 'service_role'] LOOP
    IF has_function_privilege(v_role, v_rpc_oid, 'EXECUTE') THEN
      RAISE EXCEPTION '% must not be able to execute the status RPC', v_role;
    END IF;
  END LOOP;

  -- Check the ACL itself so an inherited PUBLIC grant cannot go unnoticed.
  IF EXISTS (
    SELECT 1
    FROM aclexplode(
      coalesce(
        (SELECT p.proacl FROM pg_proc p WHERE p.oid = v_rpc_oid),
        acldefault('f', (SELECT p.proowner FROM pg_proc p WHERE p.oid = v_rpc_oid))
      )
    ) acl
    WHERE acl.grantee = 0
      AND acl.privilege_type = 'EXECUTE'
  ) THEN
    RAISE EXCEPTION 'PUBLIC must not have EXECUTE on the password-limit RPC';
  END IF;

  IF to_regprocedure('public.get_current_password_change_limit(uuid)') IS NOT NULL THEN
    RAISE EXCEPTION 'Unexpected user-ID accepting RPC overload exists';
  END IF;

  IF (SELECT pg_get_userbyid(nspowner) FROM pg_namespace WHERE nspname = 'account_security')
     <> 'postgres' THEN
    RAISE EXCEPTION 'account_security schema must be owned by postgres';
  END IF;

  IF (SELECT pg_get_userbyid(relowner)
      FROM pg_class
      WHERE oid = 'account_security.account_change_events'::regclass)
     <> 'postgres' THEN
    RAISE EXCEPTION 'account-change audit table must be owned by postgres';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM pg_class
    WHERE oid = 'account_security.account_change_events'::regclass
      AND relrowsecurity
  ) THEN
    RAISE EXCEPTION 'account-change audit table must enable RLS';
  END IF;

  IF (SELECT pg_get_userbyid(p.proowner)
      FROM pg_proc p
      WHERE p.oid = v_trigger_oid)
     <> 'postgres' THEN
    RAISE EXCEPTION 'rate-limit trigger function must be owned by postgres';
  END IF;

  IF (SELECT pg_get_userbyid(p.proowner)
      FROM pg_proc p
      WHERE p.oid = v_rpc_oid)
     <> 'postgres' THEN
    RAISE EXCEPTION 'password-limit RPC must be owned by postgres';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM pg_trigger t
    WHERE t.tgrelid = 'auth.users'::regclass
      AND t.tgname = 'enforce_account_change_limits'
      AND NOT t.tgisinternal
      AND t.tgtype & 2 <> 0
  ) THEN
    RAISE EXCEPTION 'BEFORE trigger enforce_account_change_limits is missing';
  END IF;

  -- App roles must not access the account_security schema, audit table, or trigger function.
  FOREACH v_role IN ARRAY ARRAY['anon', 'authenticated', 'service_role'] LOOP
    IF has_schema_privilege(v_role, 'account_security', 'USAGE')
       OR has_schema_privilege(v_role, 'account_security', 'CREATE') THEN
      RAISE EXCEPTION '% has privileges on the account_security schema', v_role;
    END IF;

    FOREACH v_privilege IN ARRAY ARRAY[
      'SELECT', 'INSERT', 'UPDATE', 'DELETE', 'TRUNCATE', 'REFERENCES', 'TRIGGER'
    ] LOOP
      v_has_privilege := has_table_privilege(
        v_role,
        'account_security.account_change_events',
        v_privilege
      );
      IF v_has_privilege THEN
        RAISE EXCEPTION '% has % on account_security account-change audit table',
          v_role, v_privilege;
      END IF;
    END LOOP;

    IF has_function_privilege(v_role, v_trigger_oid, 'EXECUTE') THEN
      RAISE EXCEPTION '% must not execute the rate-limit trigger function', v_role;
    END IF;
  END LOOP;

  IF EXISTS (
    SELECT 1
    FROM aclexplode(
      coalesce(
        (SELECT p.proacl FROM pg_proc p WHERE p.oid = v_trigger_oid),
        acldefault('f', (SELECT p.proowner FROM pg_proc p WHERE p.oid = v_trigger_oid))
      )
    ) acl
    WHERE acl.grantee = 0
      AND acl.privilege_type = 'EXECUTE'
  ) THEN
    RAISE EXCEPTION 'PUBLIC must not have EXECUTE on the rate-limit trigger function';
  END IF;
END
$privileges$;

DO $rpc_isolation$
DECLARE
  v_user_id uuid := gen_random_uuid();
  v_other_user_id uuid := gen_random_uuid();
  v_status text;
BEGIN
  INSERT INTO auth.users (id, email, encrypted_password)
  VALUES
    (v_user_id, 'rpc-test-' || v_user_id || '@example.invalid', 'test-password'),
    (v_other_user_id, 'rpc-test-' || v_other_user_id || '@example.invalid', 'test-password');

  INSERT INTO account_security.account_change_events (user_id, change_type, changed_at)
  SELECT v_user_id, 'password', clock_timestamp() - interval '1 hour'
  FROM generate_series(1, 4);

  PERFORM set_config('request.jwt.claim.sub', v_other_user_id::text, true);
  PERFORM set_config(
    'request.jwt.claims',
    json_build_object('sub', v_other_user_id::text, 'role', 'authenticated')::text,
    true
  );
  v_status := public.get_current_password_change_limit();
  IF v_status IS NOT NULL THEN
    RAISE EXCEPTION 'RPC exposed another user''s password limit: %', v_status;
  END IF;

  PERFORM set_config('request.jwt.claim.sub', v_user_id::text, true);
  PERFORM set_config(
    'request.jwt.claims',
    json_build_object('sub', v_user_id::text, 'role', 'authenticated')::text,
    true
  );
  v_status := public.get_current_password_change_limit();
  IF v_status IS DISTINCT FROM 'PASSWORD_CHANGE_LIMIT_24H' THEN
    RAISE EXCEPTION 'Expected PASSWORD_CHANGE_LIMIT_24H, received %', v_status;
  END IF;

  PERFORM set_config('request.jwt.claim.sub', '', true);
  PERFORM set_config('request.jwt.claims', '{}', true);
  BEGIN
    PERFORM public.get_current_password_change_limit();
    RAISE EXCEPTION 'Expected unauthenticated RPC call to be rejected';
  EXCEPTION
    WHEN insufficient_privilege THEN NULL;
  END;
END
$rpc_isolation$;

ROLLBACK;
SQL

printf '%s\n' 'Database privilege and RPC security tests passed.'
printf '%s\n' 'Running transactional account-change tests...'

"${PSQL[@]}" <<'SQL'
BEGIN;

DO $success_noop_and_combined$
DECLARE
  v_user uuid := gen_random_uuid();
  v_events bigint;
BEGIN
  INSERT INTO auth.users (id, email, encrypted_password)
  VALUES (v_user, 'limit-test-' || v_user || '@example.invalid', 'test-password-0');

  UPDATE auth.users
  SET email = 'limit-test-updated-' || v_user || '@example.invalid'
  WHERE id = v_user;

  UPDATE auth.users
  SET encrypted_password = 'test-password-1'
  WHERE id = v_user;

  SELECT count(*) INTO v_events
  FROM account_security.account_change_events
  WHERE user_id = v_user;
  IF v_events <> 2 THEN
    RAISE EXCEPTION 'Expected 2 events after separate changes; got %', v_events;
  END IF;

  -- A single update changing both protected fields must create both events.
  UPDATE auth.users
  SET email = 'limit-test-combined-' || v_user || '@example.invalid',
      encrypted_password = 'test-password-2'
  WHERE id = v_user;

  SELECT count(*) INTO v_events
  FROM account_security.account_change_events
  WHERE user_id = v_user;
  IF v_events <> 4 THEN
    RAISE EXCEPTION 'Combined update should create 2 events; total expected 4, got %', v_events;
  END IF;

  -- A no-op update must not create more events.
  UPDATE auth.users
  SET email = email, encrypted_password = encrypted_password
  WHERE id = v_user;

  SELECT count(*) INTO v_events
  FROM account_security.account_change_events
  WHERE user_id = v_user;
  IF v_events <> 4 THEN
    RAISE EXCEPTION 'No-op update changed audit count; expected 4, got %', v_events;
  END IF;
END
$success_noop_and_combined$;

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
BEGIN
  INSERT INTO auth.users (id, email, encrypted_password)
  VALUES (v_user, v_email, v_password);

  INSERT INTO account_security.account_change_events (user_id, change_type, changed_at)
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

    RAISE EXCEPTION 'Expected limit rejection %, but update succeeded', p_expected_message;
  EXCEPTION
    WHEN OTHERS THEN
      GET STACKED DIAGNOSTICS v_actual_message = MESSAGE_TEXT;
      IF v_actual_message <> p_expected_message THEN
        RAISE EXCEPTION 'Expected error %, got %', p_expected_message, v_actual_message;
      END IF;
  END;

  IF (SELECT email FROM auth.users WHERE id = v_user) IS DISTINCT FROM v_email
     OR (SELECT encrypted_password FROM auth.users WHERE id = v_user) IS DISTINCT FROM v_password THEN
    RAISE EXCEPTION 'Rejected % update changed auth.users row', p_change_type;
  END IF;

  SELECT count(*) INTO v_events
  FROM account_security.account_change_events
  WHERE user_id = v_user AND change_type = p_change_type;
  IF v_events <> p_seed_count THEN
    RAISE EXCEPTION 'Rejected % update changed audit count: expected %, got %',
      p_change_type, p_seed_count, v_events;
  END IF;
END
$test$;

CREATE FUNCTION pg_temp.assert_change_allowed(
  p_change_type text,
  p_event_age interval,
  p_seed_count integer
)
RETURNS void
LANGUAGE plpgsql
AS $test$
DECLARE
  v_user uuid := gen_random_uuid();
  v_email text := 'expired-test-' || gen_random_uuid() || '@example.invalid';
  v_events bigint;
BEGIN
  INSERT INTO auth.users (id, email, encrypted_password)
  VALUES (v_user, v_email, 'test-password-initial');

  INSERT INTO account_security.account_change_events (user_id, change_type, changed_at)
  SELECT v_user, p_change_type, clock_timestamp() - p_event_age
  FROM generate_series(1, p_seed_count);

  IF p_change_type = 'email' THEN
    UPDATE auth.users
    SET email = 'expired-test-updated-' || v_user || '@example.invalid'
    WHERE id = v_user;
  ELSE
    UPDATE auth.users
    SET encrypted_password = 'test-password-updated'
    WHERE id = v_user;
  END IF;

  SELECT count(*) INTO v_events
  FROM account_security.account_change_events
  WHERE user_id = v_user AND change_type = p_change_type;
  IF v_events <> p_seed_count + 1 THEN
    RAISE EXCEPTION 'Expired events should permit change and add one event; expected %, got %',
      p_seed_count + 1, v_events;
  END IF;
END
$test$;

CREATE FUNCTION pg_temp.assert_combined_rejected(
  p_blocked_type text,
  p_expected_message text
)
RETURNS void
LANGUAGE plpgsql
AS $test$
DECLARE
  v_user uuid := gen_random_uuid();
  v_email text := 'combined-test-' || gen_random_uuid() || '@example.invalid';
  v_password text := 'combined-password-initial';
  v_actual_message text;
  v_email_events bigint;
  v_password_events bigint;
BEGIN
  INSERT INTO auth.users (id, email, encrypted_password)
  VALUES (v_user, v_email, v_password);

  IF p_blocked_type = 'email' THEN
    INSERT INTO account_security.account_change_events (user_id, change_type, changed_at)
    SELECT v_user, 'email', clock_timestamp() - interval '1 hour'
    FROM generate_series(1, 2);
  ELSE
    INSERT INTO account_security.account_change_events (user_id, change_type, changed_at)
    SELECT v_user, 'password', clock_timestamp() - interval '1 hour'
    FROM generate_series(1, 4);
  END IF;

  BEGIN
    UPDATE auth.users
    SET email = 'combined-test-updated-' || v_user || '@example.invalid',
        encrypted_password = 'combined-password-updated'
    WHERE id = v_user;
    RAISE EXCEPTION 'Expected combined update rejection %, but update succeeded', p_expected_message;
  EXCEPTION
    WHEN OTHERS THEN
      GET STACKED DIAGNOSTICS v_actual_message = MESSAGE_TEXT;
      IF v_actual_message <> p_expected_message THEN
        RAISE EXCEPTION 'Expected combined update error %, got %',
          p_expected_message, v_actual_message;
      END IF;
  END;

  IF (SELECT email FROM auth.users WHERE id = v_user) IS DISTINCT FROM v_email
     OR (SELECT encrypted_password FROM auth.users WHERE id = v_user) IS DISTINCT FROM v_password THEN
    RAISE EXCEPTION 'Rejected combined update changed auth.users row';
  END IF;

  SELECT count(*) INTO v_email_events
  FROM account_security.account_change_events WHERE user_id = v_user AND change_type = 'email';
  SELECT count(*) INTO v_password_events
  FROM account_security.account_change_events WHERE user_id = v_user AND change_type = 'password';

  IF p_blocked_type = 'email' AND (v_email_events <> 2 OR v_password_events <> 0) THEN
    RAISE EXCEPTION 'Email-rejected combined update changed audit records';
  END IF;
  IF p_blocked_type = 'password' AND (v_email_events <> 0 OR v_password_events <> 4) THEN
    RAISE EXCEPTION 'Password-rejected combined update changed audit records';
  END IF;
END
$test$;

-- All six configured rejection thresholds.
SELECT pg_temp.assert_limit_rejected('email', '24h', 2, 'EMAIL_CHANGE_LIMIT_24H');
SELECT pg_temp.assert_limit_rejected('email', '14d', 4, 'EMAIL_CHANGE_LIMIT_14D');
SELECT pg_temp.assert_limit_rejected('email', '31d', 5, 'EMAIL_CHANGE_LIMIT_31D');
SELECT pg_temp.assert_limit_rejected('password', '24h', 4, 'PASSWORD_CHANGE_LIMIT_24H');
SELECT pg_temp.assert_limit_rejected('password', '14d', 8, 'PASSWORD_CHANGE_LIMIT_14D');
SELECT pg_temp.assert_limit_rejected('password', '31d', 10, 'PASSWORD_CHANGE_LIMIT_31D');

-- Events just outside each window must not count toward that window.
SELECT pg_temp.assert_change_allowed('email', interval '24 hours 5 seconds', 2);
SELECT pg_temp.assert_change_allowed('email', interval '14 days 5 seconds', 4);
SELECT pg_temp.assert_change_allowed('email', interval '31 days 5 seconds', 5);
SELECT pg_temp.assert_change_allowed('password', interval '24 hours 5 seconds', 4);
SELECT pg_temp.assert_change_allowed('password', interval '14 days 5 seconds', 8);
SELECT pg_temp.assert_change_allowed('password', interval '31 days 5 seconds', 10);

-- A rejected combined update must roll back both protected values and audit writes.
SELECT pg_temp.assert_combined_rejected('email', 'EMAIL_CHANGE_LIMIT_24H');
SELECT pg_temp.assert_combined_rejected('password', 'PASSWORD_CHANGE_LIMIT_24H');

-- A later trigger failure must roll back the earlier BEFORE-trigger audit insert.
CREATE FUNCTION pg_temp.reject_account_change_after_limit_trigger()
RETURNS trigger
LANGUAGE plpgsql
AS $failure$
BEGIN
  RAISE EXCEPTION 'TEST_DOWNSTREAM_UPDATE_FAILURE';
END
$failure$;

CREATE TRIGGER test_reject_account_change_after_limit_trigger
AFTER UPDATE OF email, encrypted_password ON auth.users
FOR EACH ROW
EXECUTE FUNCTION pg_temp.reject_account_change_after_limit_trigger();

DO $downstream_rollback$
DECLARE
  v_user uuid := gen_random_uuid();
  v_email text := 'rollback-test-' || gen_random_uuid() || '@example.invalid';
  v_actual_message text;
  v_events bigint;
BEGIN
  INSERT INTO auth.users (id, email, encrypted_password)
  VALUES (v_user, v_email, 'rollback-password-initial');

  BEGIN
    UPDATE auth.users
    SET email = 'rollback-test-updated-' || v_user || '@example.invalid'
    WHERE id = v_user;
    RAISE EXCEPTION 'Expected downstream trigger failure, but update succeeded';
  EXCEPTION
    WHEN OTHERS THEN
      GET STACKED DIAGNOSTICS v_actual_message = MESSAGE_TEXT;
      IF v_actual_message <> 'TEST_DOWNSTREAM_UPDATE_FAILURE' THEN
        RAISE EXCEPTION 'Expected downstream failure, got %', v_actual_message;
      END IF;
  END;

  IF (SELECT email FROM auth.users WHERE id = v_user) IS DISTINCT FROM v_email THEN
    RAISE EXCEPTION 'Downstream failure did not roll back auth.users email';
  END IF;

  SELECT count(*) INTO v_events
  FROM account_security.account_change_events
  WHERE user_id = v_user;
  IF v_events <> 0 THEN
    RAISE EXCEPTION 'Downstream failure left % audit events behind', v_events;
  END IF;
END
$downstream_rollback$;

ROLLBACK;
SQL

printf '%s\n' 'Transactional rate-limit, combined-update, cutoff, and rollback tests passed.'
printf '%s\n' 'Running synchronized concurrent email-change test...'

CONCURRENCY_USER=''
TMP_A=''
TMP_B=''
COORDINATOR_LOG=''
COORDINATOR_PID=''
PID_A=''
PID_B=''

cleanup() {
  local exit_status=$?

  for child_pid in "${PID_A:-}" "${PID_B:-}"; do
    if [[ -n "$child_pid" ]]; then
      kill "$child_pid" >/dev/null 2>&1 || true
      wait "$child_pid" >/dev/null 2>&1 || true
    fi
  done

  if [[ -n "${COORDINATOR_PID:-}" ]]; then
    kill "${COORDINATOR_PID}" >/dev/null 2>&1 || true
    wait "${COORDINATOR_PID}" >/dev/null 2>&1 || true
  fi

  if [[ -n "${CONCURRENCY_USER:-}" && "$CONCURRENCY_USER" =~ ^[0-9a-fA-F-]{36}$ ]]; then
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

if [[ ! "$CONCURRENCY_USER" =~ ^[0-9a-fA-F-]{36}$ ]]; then
  printf 'Could not create a valid concurrency fixture user ID.\n' >&2
  exit 1
fi

"${PSQL[@]}" -c "
  INSERT INTO account_security.account_change_events (user_id, change_type, changed_at)
  VALUES ('${CONCURRENCY_USER}'::uuid, 'email', clock_timestamp() - interval '1 hour');
" >/dev/null

TMP_A="$(mktemp)"
TMP_B="$(mktemp)"
COORDINATOR_LOG="$(mktemp)"

# Hold a barrier advisory lock until both clients are observed waiting on it.
# Canceling this coordinator query releases the barrier; the two clients then
# proceed to the actual account update and contend on the trigger's per-user lock.
BARRIER_KEY=771122334455
PGAPPNAME=account_change_barrier_coordinator "${PSQL[@]}" -c "
  BEGIN;
  SELECT pg_advisory_xact_lock(${BARRIER_KEY});
  SELECT pg_sleep(60);
  COMMIT;
" >"$COORDINATOR_LOG" 2>&1 &
COORDINATOR_PID=$!

# Wait until the coordinator owns the barrier lock.
COORDINATOR_LOCKED=false
for _ in $(seq 1 100); do
  if "${PSQL[@]}" -Atc "
    SELECT count(*)
    FROM pg_locks l
    JOIN pg_stat_activity a ON a.pid = l.pid
    WHERE a.application_name = 'account_change_barrier_coordinator'
      AND l.locktype = 'advisory'
      AND l.granted;
  " | grep -qx '1'; then
    COORDINATOR_LOCKED=true
    break
  fi
  sleep 0.05
done

if [[ "$COORDINATOR_LOCKED" != "true" ]]; then
  printf 'Concurrency barrier coordinator did not acquire its lock.\n' >&2
  exit 1
fi

PGAPPNAME=account_change_barrier_client_a "${PSQL[@]}" -c "
  SELECT pg_advisory_lock(${BARRIER_KEY});
  SELECT pg_advisory_unlock(${BARRIER_KEY});
  UPDATE auth.users
  SET email = 'concurrency-a-${CONCURRENCY_USER}@example.invalid'
  WHERE id = '${CONCURRENCY_USER}'::uuid;
" >"$TMP_A" 2>&1 &
PID_A=$!

PGAPPNAME=account_change_barrier_client_b "${PSQL[@]}" -c "
  SELECT pg_advisory_lock(${BARRIER_KEY});
  SELECT pg_advisory_unlock(${BARRIER_KEY});
  UPDATE auth.users
  SET email = 'concurrency-b-${CONCURRENCY_USER}@example.invalid'
  WHERE id = '${CONCURRENCY_USER}'::uuid;
" >"$TMP_B" 2>&1 &
PID_B=$!

BOTH_WAITING=false
for _ in $(seq 1 200); do
  WAITING_COUNT="$("${PSQL[@]}" -Atc "
    SELECT count(*)
    FROM pg_stat_activity
    WHERE application_name IN (
      'account_change_barrier_client_a',
      'account_change_barrier_client_b'
    )
      AND wait_event_type = 'Lock'
      AND wait_event = 'advisory';
  ")"
  if [[ "$WAITING_COUNT" == "2" ]]; then
    BOTH_WAITING=true
    break
  fi
  sleep 0.05
done

if [[ "$BOTH_WAITING" != "true" ]]; then
  printf 'Concurrency barrier failed: both clients did not reach the barrier.\n' >&2
  cat "$COORDINATOR_LOG" "$TMP_A" "$TMP_B" >&2
  exit 1
fi

COORDINATOR_BACKEND="$("${PSQL[@]}" -Atc "
  SELECT pid
  FROM pg_stat_activity
  WHERE application_name = 'account_change_barrier_coordinator'
  LIMIT 1;")"

if [[ ! "$COORDINATOR_BACKEND" =~ ^[0-9]+$ ]]; then
  printf 'Could not identify concurrency barrier coordinator backend.\n' >&2
  exit 1
fi

"${PSQL[@]}" -c "SELECT pg_cancel_backend(${COORDINATOR_BACKEND});" >/dev/null
wait "$COORDINATOR_PID" >/dev/null 2>&1 || true
COORDINATOR_PID=''

STATUS_A=0
STATUS_B=0
wait "$PID_A" || STATUS_A=$?
wait "$PID_B" || STATUS_B=$?

SUCCESS_COUNT=0
FAIL_COUNT=0
[[ "$STATUS_A" -eq 0 ]] && SUCCESS_COUNT=$((SUCCESS_COUNT + 1)) || FAIL_COUNT=$((FAIL_COUNT + 1))
[[ "$STATUS_B" -eq 0 ]] && SUCCESS_COUNT=$((SUCCESS_COUNT + 1)) || FAIL_COUNT=$((FAIL_COUNT + 1))

if [[ "$SUCCESS_COUNT" -ne 1 || "$FAIL_COUNT" -ne 1 ]]; then
  printf 'Concurrency test expected one success and one rejection; statuses A=%s B=%s.\n' \
    "$STATUS_A" "$STATUS_B" >&2
  cat "$TMP_A" "$TMP_B" >&2
  exit 1
fi

if ! grep -q 'EMAIL_CHANGE_LIMIT_24H' "$TMP_A" "$TMP_B"; then
  printf 'Concurrency rejection did not report EMAIL_CHANGE_LIMIT_24H.\n' >&2
  cat "$TMP_A" "$TMP_B" >&2
  exit 1
fi

FINAL_EVENT_COUNT="$("${PSQL[@]}" -Atc "
  SELECT count(*)
  FROM account_security.account_change_events
  WHERE user_id = '${CONCURRENCY_USER}'::uuid
    AND change_type = 'email';
")"

if [[ "$FINAL_EVENT_COUNT" != "2" ]]; then
  printf 'Expected 2 email audit events (seed + one success), got %s.\n' \
    "$FINAL_EVENT_COUNT" >&2
  exit 1
fi

printf '%s\n' 'Concurrency test passed: one update succeeded and one was rejected.'
printf '%s\n' 'All account-change rate-limit tests passed.'