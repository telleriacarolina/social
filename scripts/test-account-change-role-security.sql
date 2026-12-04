-- Exercise account-change RPC and account_security audit-table permissions as real
-- application roles. This runs only in the isolated account-change test DB.

BEGIN;

DO $setup$
DECLARE
  v_user_id uuid := gen_random_uuid();
BEGIN
  INSERT INTO auth.users (id, email, encrypted_password)
  VALUES (
    v_user_id,
    'role-security-' || v_user_id || '@example.invalid',
    'test-password'
  );

  -- Four recent password events should make the authenticated caller's
  -- informational RPC return the 24-hour limit token.
  INSERT INTO account_security.account_change_events (
    user_id,
    change_type,
    changed_at
  )
  SELECT
    v_user_id,
    'password',
    clock_timestamp() - interval '1 hour'
  FROM generate_series(1, 4);

  -- auth.uid() supports both claim formats used by Supabase.
  PERFORM set_config('request.jwt.claim.sub', v_user_id::text, true);
  PERFORM set_config(
    'request.jwt.claims',
    json_build_object(
      'sub', v_user_id::text,
      'role', 'authenticated'
    )::text,
    true
  );
END
$setup$;

-- Authenticated may execute the status RPC, but must not read the audit table.
SET LOCAL ROLE authenticated;

DO $authenticated$
DECLARE
  v_status text;
BEGIN
  v_status := public.get_current_password_change_limit();

  IF v_status IS DISTINCT FROM 'PASSWORD_CHANGE_LIMIT_24H' THEN
    RAISE EXCEPTION
      'authenticated RPC returned %, expected PASSWORD_CHANGE_LIMIT_24H',
      v_status;
  END IF;

  BEGIN
    PERFORM 1
    FROM account_security.account_change_events
    LIMIT 1;

    RAISE EXCEPTION
      'authenticated unexpectedly read account_security.account_change_events';
  EXCEPTION
    WHEN insufficient_privilege THEN
      NULL;
  END;
END
$authenticated$;

RESET ROLE;

-- anon must neither execute the RPC nor read the account_security audit table.
SET LOCAL ROLE anon;

DO $anon$
BEGIN
  BEGIN
    PERFORM public.get_current_password_change_limit();

    RAISE EXCEPTION
      'anon unexpectedly executed get_current_password_change_limit()';
  EXCEPTION
    WHEN insufficient_privilege THEN
      NULL;
  END;

  BEGIN
    PERFORM 1
    FROM account_security.account_change_events
    LIMIT 1;

    RAISE EXCEPTION
      'anon unexpectedly read account_security.account_change_events';
  EXCEPTION
    WHEN insufficient_privilege THEN
      NULL;
  END;
END
$anon$;

RESET ROLE;

-- service_role is deliberately not granted this informational RPC or
-- direct access to the account_security audit table.
SET LOCAL ROLE service_role;

DO $service_role$
BEGIN
  BEGIN
    PERFORM public.get_current_password_change_limit();

    RAISE EXCEPTION
      'service_role unexpectedly executed get_current_password_change_limit()';
  EXCEPTION
    WHEN insufficient_privilege THEN
      NULL;
  END;

  BEGIN
    PERFORM 1
    FROM account_security.account_change_events
    LIMIT 1;

    RAISE EXCEPTION
      'service_role unexpectedly read account_security.account_change_events';
  EXCEPTION
    WHEN insufficient_privilege THEN
      NULL;
  END;
END
$service_role$;

RESET ROLE;

ROLLBACK;

\echo 'Actual database-role authorization tests passed.'