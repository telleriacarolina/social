BEGIN;

-- Temporary test-only trigger function.
-- It deliberately fails after the account deletion audit trigger runs.
CREATE FUNCTION account_security.test_fail_after_auth_delete()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $function$
BEGIN
  RAISE EXCEPTION USING
    ERRCODE = 'P0001',
    MESSAGE = 'TEST_FORCED_AFTER_DELETE_FAILURE';
END;
$function$;

-- AFTER DELETE executes after the production BEFORE DELETE audit trigger.
CREATE TRIGGER zz_test_account_deletion_rollback_failure
AFTER DELETE ON auth.users
FOR EACH ROW
EXECUTE FUNCTION account_security.test_fail_after_auth_delete();

-- Store synthetic test data for use throughout this transaction.
CREATE TEMP TABLE account_deletion_rollback_test_data (
  user_id uuid PRIMARY KEY,
  email text NOT NULL,
  email_fingerprint bytea NOT NULL
) ON COMMIT DROP;

DO $test$
DECLARE
  v_email text :=
    'account-deletion-rollback-' ||
    pg_catalog.gen_random_uuid()::text ||
    '@example.invalid';

  v_user_id uuid := pg_catalog.gen_random_uuid();
  v_fingerprint bytea;
  v_message text;
  v_rejection_caught boolean := false;
  v_event_count bigint;
BEGIN
  -- Create a synthetic Auth user.
  INSERT INTO auth.users (
    id,
    email,
    created_at,
    updated_at
  )
  VALUES (
    v_user_id,
    v_email,
    pg_catalog.clock_timestamp(),
    pg_catalog.clock_timestamp()
  );

  -- Compute the same keyed fingerprint used by the production trigger.
  v_fingerprint :=
    account_security.email_fingerprint(v_email);

  INSERT INTO pg_temp.account_deletion_rollback_test_data (
    user_id,
    email,
    email_fingerprint
  )
  VALUES (
    v_user_id,
    v_email,
    v_fingerprint
  );

  -- Attempt deletion. The production BEFORE DELETE trigger inserts
  -- the audit event. The test AFTER DELETE trigger then raises an error.
  BEGIN
    DELETE FROM auth.users
    WHERE id = v_user_id;

  EXCEPTION
    WHEN SQLSTATE 'P0001' THEN
      GET STACKED DIAGNOSTICS
        v_message = MESSAGE_TEXT;

      IF v_message = 'TEST_FORCED_AFTER_DELETE_FAILURE' THEN
        v_rejection_caught := true;
      ELSE
        RAISE EXCEPTION
          'TEST_FAILED: unexpected exception: %',
          v_message;
      END IF;
  END;

  IF NOT v_rejection_caught THEN
    RAISE EXCEPTION
      'TEST_FAILED: expected AFTER DELETE failure was not raised';
  END IF;

  -- The failed DELETE must have rolled back.
  IF NOT EXISTS (
    SELECT 1
    FROM auth.users
    WHERE id = v_user_id
  ) THEN
    RAISE EXCEPTION
      'TEST_FAILED: Auth user was deleted despite transaction failure';
  END IF;

  -- The BEFORE DELETE audit insert must also have rolled back.
  SELECT count(*)
  INTO v_event_count
  FROM account_security.account_deletion_events
  WHERE email_fingerprint = v_fingerprint;

  IF v_event_count <> 0 THEN
    RAISE EXCEPTION
      'TEST_FAILED: expected zero audit events after rollback, found %',
      v_event_count;
  END IF;
END;
$test$;

-- Remove the test-only failure trigger before normal cleanup.
DROP TRIGGER zz_test_account_deletion_rollback_failure
ON auth.users;

DROP FUNCTION account_security.test_fail_after_auth_delete();

-- The synthetic user can now be deleted normally.
-- The production trigger records one audit event.
DELETE FROM auth.users AS u
USING pg_temp.account_deletion_rollback_test_data AS t
WHERE u.id = t.user_id;

-- Remove the synthetic cleanup event.
DELETE FROM account_security.account_deletion_events AS e
USING pg_temp.account_deletion_rollback_test_data AS t
WHERE e.email_fingerprint = t.email_fingerprint;

COMMIT;
