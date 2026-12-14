-- Account deletion lease lifecycle regression tests.
--
-- Run only against a disposable local Supabase database after migrations.
-- This is a standalone SQL test script, not a pgTAP test.

begin;

do $test$
declare
  v_user_id uuid := extensions.gen_random_uuid();
  v_email text :=
    'account-deletion-lease-' ||
    extensions.gen_random_uuid()::text ||
    '@example.invalid';

  v_fingerprint bytea;
  v_deadline timestamptz;

  v_first_token uuid;
  v_second_token uuid;
  v_third_token uuid;

  v_attempt integer;
  v_returned_deadline timestamptz;
  v_status text;
begin
  -- ---------------------------------------------------------------
  -- Fixture
  -- ---------------------------------------------------------------

  insert into auth.users (
    id,
    email,
    created_at,
    updated_at
  )
  values (
    v_user_id,
    v_email,
    pg_catalog.clock_timestamp(),
    pg_catalog.clock_timestamp()
  );

  v_fingerprint :=
    account_security.email_fingerprint(v_email);

  v_deadline :=
    public.request_account_deletion(v_user_id);

  if v_deadline <= pg_catalog.clock_timestamp() then
    raise exception 'TEST_FAILED: deletion deadline is not in the future';
  end if;

  -- ---------------------------------------------------------------
  -- Function authorization
  -- ---------------------------------------------------------------

  if has_function_privilege(
    'authenticated',
    'public.validate_account_deletion_claim(uuid,uuid)',
    'EXECUTE'
  ) then
    raise exception 'TEST_FAILED: authenticated can validate worker leases';
  end if;

  if has_function_privilege(
    'authenticated',
    'public.renew_account_deletion_claim(uuid,uuid)',
    'EXECUTE'
  ) then
    raise exception 'TEST_FAILED: authenticated can renew worker leases';
  end if;

  if has_function_privilege(
    'authenticated',
    'public.release_account_deletion_claim(uuid,uuid,integer,text)',
    'EXECUTE'
  ) then
    raise exception 'TEST_FAILED: authenticated can release worker leases';
  end if;

  if not has_function_privilege(
    'service_role',
    'public.validate_account_deletion_claim(uuid,uuid)',
    'EXECUTE'
  ) then
    raise exception 'TEST_FAILED: service_role cannot validate worker leases';
  end if;

  if not has_function_privilege(
    'service_role',
    'public.renew_account_deletion_claim(uuid,uuid)',
    'EXECUTE'
  ) then
    raise exception 'TEST_FAILED: service_role cannot renew worker leases';
  end if;

  if not has_function_privilege(
    'service_role',
    'public.release_account_deletion_claim(uuid,uuid,integer,text)',
    'EXECUTE'
  ) then
    raise exception 'TEST_FAILED: service_role cannot release worker leases';
  end if;

  -- ---------------------------------------------------------------
  -- Make the fixture due and claim it
  -- ---------------------------------------------------------------

  update account_security.pending_account_deletions
  set
    requested_at = pg_catalog.clock_timestamp() - interval '31 days',
    delete_after = pg_catalog.clock_timestamp() - interval '1 minute'
  where user_id = v_user_id;

  -- Capture the fixture deadline after deliberately moving it into the past.
  select d.delete_after
  into v_deadline
  from account_security.pending_account_deletions d
  where d.user_id = v_user_id;

  select c.lease_token, c.attempt_count, c.delete_after
  into v_first_token, v_attempt, v_returned_deadline
  from public.claim_account_deletions(1) c
  where c.user_id = v_user_id;

  if v_first_token is null then
    raise exception 'TEST_FAILED: first worker claim was not created';
  end if;

  if v_attempt <> 1 then
    raise exception 'TEST_FAILED: first claim attempt count is not 1';
  end if;

  if v_returned_deadline <> v_deadline then
    raise exception 'TEST_FAILED: claim returned an incorrect deadline';
  end if;

  -- ---------------------------------------------------------------
  -- Current lease validates and renews
  -- ---------------------------------------------------------------

  if not public.validate_account_deletion_claim(
    v_user_id,
    v_first_token
  ) then
    raise exception 'TEST_FAILED: current lease did not validate';
  end if;

  if not public.renew_account_deletion_claim(
    v_user_id,
    v_first_token
  ) then
    raise exception 'TEST_FAILED: current lease could not be renewed';
  end if;

  if not public.validate_account_deletion_claim(
    v_user_id,
    v_first_token
  ) then
    raise exception 'TEST_FAILED: renewed lease did not validate';
  end if;

  -- ---------------------------------------------------------------
  -- Expired lease cannot validate, renew, or release
  -- ---------------------------------------------------------------

  update account_security.pending_account_deletions
  set lease_until = pg_catalog.clock_timestamp() - interval '1 second'
  where user_id = v_user_id;

  if public.validate_account_deletion_claim(
    v_user_id,
    v_first_token
  ) then
    raise exception 'TEST_FAILED: expired lease validated';
  end if;

  if public.renew_account_deletion_claim(
    v_user_id,
    v_first_token
  ) then
    raise exception 'TEST_FAILED: expired lease was renewed';
  end if;

  if public.release_account_deletion_claim(
    v_user_id,
    v_first_token,
    30,
    'TEST_EXPIRED_LEASE'
  ) then
    raise exception 'TEST_FAILED: expired lease was released';
  end if;

  -- ---------------------------------------------------------------
  -- Expired lease can be reclaimed with a new token
  -- ---------------------------------------------------------------

  select c.lease_token, c.attempt_count
  into v_second_token, v_attempt
  from public.claim_account_deletions(1) c
  where c.user_id = v_user_id;

  if v_second_token is null or v_second_token = v_first_token then
    raise exception 'TEST_FAILED: expired lease was not replaced';
  end if;

  if v_attempt <> 2 then
    raise exception 'TEST_FAILED: reclaimed attempt count is not 2';
  end if;

  if public.validate_account_deletion_claim(
    v_user_id,
    v_first_token
  ) then
    raise exception 'TEST_FAILED: superseded token still validates';
  end if;

  if public.release_account_deletion_claim(
    v_user_id,
    v_first_token,
    30,
    'TEST_STALE_TOKEN'
  ) then
    raise exception 'TEST_FAILED: superseded token released the claim';
  end if;

  -- ---------------------------------------------------------------
  -- Valid claim can be released for retry
  -- ---------------------------------------------------------------

  if not public.release_account_deletion_claim(
    v_user_id,
    v_second_token,
    30,
    'TEST_RETRY'
  ) then
    raise exception 'TEST_FAILED: valid claim could not be released';
  end if;

  if public.validate_account_deletion_claim(
    v_user_id,
    v_second_token
  ) then
    raise exception 'TEST_FAILED: released token still validates';
  end if;

  if exists (
    select 1
    from account_security.pending_account_deletions
    where user_id = v_user_id
      and (
        state <> 'pending'
        or lease_token is not null
        or lease_until is not null
        or next_attempt_at is null
      )
  ) then
    raise exception 'TEST_FAILED: retry state was not persisted correctly';
  end if;

  -- A retry must not alter the existing deadline.
  if (
    select delete_after
    from account_security.pending_account_deletions
    where user_id = v_user_id
  ) <> v_deadline then
    raise exception 'TEST_FAILED: retry changed the existing deadline';
  end if;

  -- ---------------------------------------------------------------
  -- Retry is not claimable before next_attempt_at
  -- ---------------------------------------------------------------

  if exists (
    select 1
    from public.claim_account_deletions(100) c
    where c.user_id = v_user_id
  ) then
    raise exception 'TEST_FAILED: retry was claimed before its retry time';
  end if;

  -- Move retry time into the past for deterministic test progression.
  update account_security.pending_account_deletions
  set next_attempt_at = pg_catalog.clock_timestamp() - interval '1 second'
  where user_id = v_user_id;

  select c.lease_token, c.attempt_count
  into v_third_token, v_attempt
  from public.claim_account_deletions(1) c
  where c.user_id = v_user_id;

  if v_third_token is null or v_third_token = v_second_token then
    raise exception 'TEST_FAILED: retry did not create a new lease';
  end if;

  if v_attempt <> 3 then
    raise exception 'TEST_FAILED: retry attempt count is not 3';
  end if;

  -- ---------------------------------------------------------------
  -- Cancellation is prohibited after the deadline
  -- ---------------------------------------------------------------

  if not public.release_account_deletion_claim(
    v_user_id,
    v_third_token,
    30,
    'TEST_EXPIRED_DEADLINE'
  ) then
    raise exception 'TEST_FAILED: third claim could not be released';
  end if;

  update account_security.pending_account_deletions
  set
    delete_after = pg_catalog.clock_timestamp() - interval '1 second',
    next_attempt_at = null
  where user_id = v_user_id;

  v_status :=
    public.cancel_pending_account_deletion(v_user_id);

  if v_status <> 'EXPIRED' then
    raise exception
      'TEST_FAILED: expected EXPIRED cancellation result, got %',
      v_status;
  end if;

  -- ---------------------------------------------------------------
  -- Cleanup
  -- ---------------------------------------------------------------

  delete from auth.users
  where id = v_user_id;

  delete from account_security.account_deletion_events
  where email_fingerprint = v_fingerprint;

  raise notice
    'PASS: lease validation, renewal, expiry, stale tokens, retries, deadline, and authorization.';
end;
$test$;

rollback;
