-- Test events close to both sides of each rolling account-change window.
-- A three-second margin avoids depending on an exact clock_timestamp()
-- equality while still testing boundary-adjacent behavior.

BEGIN;

CREATE FUNCTION pg_temp.assert_boundary_case(
  p_change_type text,
  p_window text,
  p_seed_count integer,
  p_inside_window boolean
)
RETURNS void
LANGUAGE plpgsql
AS $test$
DECLARE
  v_user_id uuid := gen_random_uuid();
  v_original_email text :=
    'boundary-' || gen_random_uuid() || '@example.invalid';
  v_window interval;
  v_event_age interval;
  v_expected_message text;
  v_actual_message text;
  v_rejected boolean := false;
  v_event_count bigint;
BEGIN
  v_window := CASE p_window
    WHEN '24h' THEN interval '24 hours'
    WHEN '14d' THEN interval '14 days'
    WHEN '31d' THEN interval '31 days'
    ELSE NULL
  END;

  IF v_window IS NULL THEN
    RAISE EXCEPTION 'Unsupported boundary window: %', p_window;
  END IF;

  IF p_change_type NOT IN ('email', 'password') THEN
    RAISE EXCEPTION 'Unsupported change type: %', p_change_type;
  END IF;

  v_expected_message :=
    upper(p_change_type) || '_CHANGE_LIMIT_' || upper(p_window);

  -- Inside: events are three seconds newer than the cutoff.
  -- Outside: events are three seconds older than the cutoff.
  v_event_age := CASE
    WHEN p_inside_window THEN v_window - interval '3 seconds'
    ELSE v_window + interval '3 seconds'
  END;

  INSERT INTO auth.users (id, email, encrypted_password)
  VALUES (v_user_id, v_original_email, 'boundary-password-initial');

  INSERT INTO account_security.account_change_events (
    user_id,
    change_type,
    changed_at
  )
  SELECT
    v_user_id,
    p_change_type,
    clock_timestamp() - v_event_age
  FROM generate_series(1, p_seed_count);

  BEGIN
    IF p_change_type = 'email' THEN
      UPDATE auth.users
      SET email =
        'boundary-updated-' || v_user_id || '@example.invalid'
      WHERE id = v_user_id;
    ELSE
      UPDATE auth.users
      SET encrypted_password = 'boundary-password-updated'
      WHERE id = v_user_id;
    END IF;
  EXCEPTION
    WHEN OTHERS THEN
      GET STACKED DIAGNOSTICS v_actual_message = MESSAGE_TEXT;

      IF v_actual_message <> v_expected_message THEN
        RAISE EXCEPTION
          'Expected %, received %',
          v_expected_message,
          v_actual_message;
      END IF;

      v_rejected := true;
  END;

  IF p_inside_window AND NOT v_rejected THEN
    RAISE EXCEPTION
      'Expected % to be rejected for events inside the % window',
      p_change_type,
      p_window;
  END IF;

  IF NOT p_inside_window AND v_rejected THEN
    RAISE EXCEPTION
      'Expected % to be allowed for events outside the % window',
      p_change_type,
      p_window;
  END IF;

  IF p_change_type = 'email' AND p_inside_window THEN
    IF (
      SELECT email
      FROM auth.users
      WHERE id = v_user_id
    ) IS DISTINCT FROM v_original_email THEN
      RAISE EXCEPTION 'Rejected boundary email update changed auth.users';
    END IF;
  END IF;

  SELECT count(*)
  INTO v_event_count
  FROM account_security.account_change_events
  WHERE user_id = v_user_id
    AND change_type = p_change_type;

  IF p_inside_window AND v_event_count <> p_seed_count THEN
    RAISE EXCEPTION
      'Rejected boundary update changed event count: expected %, received %',
      p_seed_count,
      v_event_count;
  END IF;

  IF NOT p_inside_window AND v_event_count <> p_seed_count + 1 THEN
    RAISE EXCEPTION
      'Allowed boundary update should add one event: expected %, received %',
      p_seed_count + 1,
      v_event_count;
  END IF;
END
$test$;

-- Email: two, four, and five events just inside each cutoff must block.
SELECT pg_temp.assert_boundary_case('email', '24h', 2, true);
SELECT pg_temp.assert_boundary_case('email', '14d', 4, true);
SELECT pg_temp.assert_boundary_case('email', '31d', 5, true);

-- Email: the same counts just outside each cutoff must not block.
SELECT pg_temp.assert_boundary_case('email', '24h', 2, false);
SELECT pg_temp.assert_boundary_case('email', '14d', 4, false);
SELECT pg_temp.assert_boundary_case('email', '31d', 5, false);

-- Password: four, eight, and ten events just inside each cutoff must block.
SELECT pg_temp.assert_boundary_case('password', '24h', 4, true);
SELECT pg_temp.assert_boundary_case('password', '14d', 8, true);
SELECT pg_temp.assert_boundary_case('password', '31d', 10, true);

-- Password: the same counts just outside each cutoff must not block.
SELECT pg_temp.assert_boundary_case('password', '24h', 4, false);
SELECT pg_temp.assert_boundary_case('password', '14d', 8, false);
SELECT pg_temp.assert_boundary_case('password', '31d', 10, false);

ROLLBACK;

\echo 'Account-change rolling-window boundary tests passed.'