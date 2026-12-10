DO $test$
DECLARE
  v_email text;
  v_user_id uuid;
  v_fingerprint bytea;
  v_message text;
  v_rejected boolean;
  v_now timestamptz := pg_catalog.clock_timestamp();
  v_case integer;
  v_expected_message text;
BEGIN
  FOR v_case IN 1..4 LOOP
    v_email :=
      'account-deletion-window-' ||
      v_case::text || '-' ||
      pg_catalog.gen_random_uuid()::text ||
      '@example.invalid';

    v_user_id := pg_catalog.gen_random_uuid();

    INSERT INTO auth.users (
      id, email, created_at, updated_at
    )
    VALUES (
      v_user_id, v_email, v_now, v_now
    );

    v_fingerprint :=
      account_security.email_fingerprint(v_email);

    IF v_case = 1 THEN
      INSERT INTO account_security.account_deletion_events
        (email_fingerprint, deleted_at)
      VALUES
        (v_fingerprint, v_now - interval '2 days'),
        (v_fingerprint, v_now - interval '3 days');

      v_expected_message := 'ACCOUNT_DELETION_LIMIT_14D';

    ELSIF v_case = 2 THEN
      INSERT INTO account_security.account_deletion_events
        (email_fingerprint, deleted_at)
      VALUES
        (v_fingerprint, v_now - interval '15 days'),
        (v_fingerprint, v_now - interval '16 days'),
        (v_fingerprint, v_now - interval '17 days');

      v_expected_message := 'ACCOUNT_DELETION_LIMIT_30D';

    ELSIF v_case = 3 THEN
      INSERT INTO account_security.account_deletion_events
        (email_fingerprint, deleted_at)
      VALUES
        (v_fingerprint, v_now - interval '31 days'),
        (v_fingerprint, v_now - interval '60 days'),
        (v_fingerprint, v_now - interval '90 days'),
        (v_fingerprint, v_now - interval '120 days'),
        (v_fingerprint, v_now - interval '150 days'),
        (v_fingerprint, v_now - interval '180 days'),
        (v_fingerprint, v_now - interval '210 days');

      v_expected_message := 'ACCOUNT_DELETION_LIMIT_365D';

    ELSE
      INSERT INTO account_security.account_deletion_events
        (email_fingerprint, deleted_at)
      VALUES
        (v_fingerprint, v_now - interval '1 hour');

      v_expected_message := 'ACCOUNT_DELETION_LIMIT_24H';
    END IF;

    v_rejected := false;
    v_message := null;

    BEGIN
      DELETE FROM auth.users
      WHERE id = v_user_id;

    EXCEPTION
      WHEN SQLSTATE 'P0001' THEN
        GET STACKED DIAGNOSTICS
          v_message = MESSAGE_TEXT;

        IF v_message = v_expected_message THEN
          v_rejected := true;
        ELSE
          RAISE EXCEPTION
            'TEST_FAILED: case %, unexpected rejection: %',
            v_case, v_message;
        END IF;
    END;

    IF NOT v_rejected THEN
      RAISE EXCEPTION
        'TEST_FAILED: case % was not rejected',
        v_case;
    END IF;

    IF NOT EXISTS (
      SELECT 1
      FROM auth.users
      WHERE id = v_user_id
    ) THEN
      RAISE EXCEPTION
        'TEST_FAILED: Auth user disappeared in case %',
        v_case;
    END IF;

    -- Remove synthetic history before cleanup deletion.
    DELETE FROM account_security.account_deletion_events
    WHERE email_fingerprint = v_fingerprint;

    -- This cleanup deletion should now succeed.
    DELETE FROM auth.users
    WHERE id = v_user_id;

    -- Remove the event created by the cleanup deletion.
    DELETE FROM account_security.account_deletion_events
    WHERE email_fingerprint = v_fingerprint;
  END LOOP;

  RAISE NOTICE
    'PASS: 24-hour, 14-day, 30-day, and 365-day limits.';
END;
$test$;
