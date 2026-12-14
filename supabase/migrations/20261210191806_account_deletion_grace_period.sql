-- Account deletion with a 30-day grace period.
--
-- Lifecycle:
--   1. The application server verifies the user's current password.
--   2. The server requests deletion using its service-role client.
--   3. The account is immediately restricted by RLS.
--   4. The account remains pending for 30 days.
--   5. A successful password login can cancel deletion before the deadline.
--   6. Once a worker claims an expired deletion, cancellation is prohibited.
--   7. The worker deletes Storage objects and then deletes the Auth user.
--
-- Security:
--   - Request and cancellation RPCs are service_role-only.
--   - The application server must derive user IDs from verified Supabase
--     identities, never from untrusted form input.
--   - Failed authentication must never invoke cancellation.
--   - Worker claims use leases and can be retried after worker failure.
--
-- This migration does not execute deletions, revoke sessions, or schedule
-- a worker. Those operations belong to trusted server-side application code.

begin;

-- ---------------------------------------------------------------------
-- 1. Private deletion state
-- ---------------------------------------------------------------------

create table account_security.pending_account_deletions (
  user_id uuid primary key
    references auth.users (id)
    on delete cascade,

  requested_at timestamptz not null,

  delete_after timestamptz not null,

  state text not null default 'pending'
    check (state in ('pending', 'processing')),

  attempt_count integer not null default 0
    check (attempt_count >= 0),

  next_attempt_at timestamptz,

  lease_token uuid,

  lease_until timestamptz,

  last_error_code text
    check (
      last_error_code is null
      or last_error_code ~ '^[A-Z0-9_]{1,64}$'
    ),

  constraint pending_account_deletions_deadline_check
    check (delete_after > requested_at),

  constraint pending_account_deletions_lease_check
    check (
      (
        state = 'pending'
        and lease_token is null
        and lease_until is null
      )
      or
      (
        state = 'processing'
        and lease_token is not null
        and lease_until is not null
      )
    )
);

comment on table account_security.pending_account_deletions is
  'Private account deletion queue with a 30-day grace period and worker leases.';

comment on column account_security.pending_account_deletions.delete_after is
  'Earliest time at which permanent account deletion may begin.';

comment on column account_security.pending_account_deletions.lease_token is
  'Unpredictable token identifying the worker claim currently processing this account.';

create index pending_account_deletions_due_idx
  on account_security.pending_account_deletions (
    delete_after,
    next_attempt_at
  )
  where state = 'pending';

create index pending_account_deletions_expired_lease_idx
  on account_security.pending_account_deletions (lease_until)
  where state = 'processing';

alter table account_security.pending_account_deletions owner to postgres;
alter table account_security.pending_account_deletions enable row level security;
alter table account_security.pending_account_deletions force row level security;

revoke all on table account_security.pending_account_deletions
  from public, anon, authenticated, service_role;


-- ---------------------------------------------------------------------
-- 2. Account-active helper used by RLS
-- ---------------------------------------------------------------------

-- No user ID is accepted from the caller. This function checks only the
-- identity established by the authenticated request.
create or replace function public.is_account_active()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select
    auth.uid() is not null
    and not exists (
      select 1
      from account_security.pending_account_deletions d
      where d.user_id = auth.uid()
    );
$$;

alter function public.is_account_active() owner to postgres;

revoke all on function public.is_account_active()
  from public, anon, service_role;

grant execute on function public.is_account_active()
  to authenticated;


-- ---------------------------------------------------------------------
-- 3. Request deletion
-- ---------------------------------------------------------------------

-- This function is intentionally service_role-only.
--
-- The application server must:
--   1. Verify the current authenticated user.
--   2. Verify the current password.
--   3. Derive the user ID from the verified Supabase identity.
--   4. Call this function using a server-only service-role client.
--
-- The caller cannot supply a grace-period duration.
-- Repeated requests return the original deadline.
create or replace function public.request_account_deletion(
  p_user_id uuid
)
returns timestamptz
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_now timestamptz := clock_timestamp();
  v_delete_after timestamptz;
begin
  if p_user_id is null then
    raise exception using
      errcode = '22023',
      message = 'INVALID_USER_ID';
  end if;

  insert into account_security.pending_account_deletions (
    user_id,
    requested_at,
    delete_after
  )
  values (
    p_user_id,
    v_now,
    v_now + interval '30 days'
  )
  on conflict (user_id) do nothing;

  select d.delete_after
  into v_delete_after
  from account_security.pending_account_deletions d
  where d.user_id = p_user_id;

  if v_delete_after is null then
    raise exception using
      errcode = 'P0001',
      message = 'ACCOUNT_DELETION_REQUEST_FAILED';
  end if;

  return v_delete_after;
end;
$$;

alter function public.request_account_deletion(uuid) owner to postgres;

revoke all on function public.request_account_deletion(uuid)
  from public, anon, authenticated;

grant execute on function public.request_account_deletion(uuid)
  to service_role;


-- ---------------------------------------------------------------------
-- 4. Cancel deletion after successful password authentication
-- ---------------------------------------------------------------------

-- This function is intentionally service_role-only.
--
-- Call it only after Supabase has successfully authenticated the user
-- with their password.
--
-- The application server must derive p_user_id from the successful
-- authentication result. Never accept it from an untrusted form field.
--
-- A failed login must never call this function.
--
-- The row lock serializes cancellation against worker claims.
create or replace function public.cancel_pending_account_deletion(
  p_user_id uuid
)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_state text;
  v_delete_after timestamptz;
begin
  if p_user_id is null then
    raise exception using
      errcode = '22023',
      message = 'INVALID_USER_ID';
  end if;

  select d.state, d.delete_after
  into v_state, v_delete_after
  from account_security.pending_account_deletions d
  where d.user_id = p_user_id
  for update;

  if not found then
    return 'NOT_PENDING';
  end if;

  if v_state = 'processing' then
    return 'PROCESSING';
  end if;

  if clock_timestamp() >= v_delete_after then
    return 'EXPIRED';
  end if;

  delete from account_security.pending_account_deletions d
  where d.user_id = p_user_id;

  return 'CANCELLED';
end;
$$;

alter function public.cancel_pending_account_deletion(uuid) owner to postgres;

revoke all on function public.cancel_pending_account_deletion(uuid)
  from public, anon, authenticated;

grant execute on function public.cancel_pending_account_deletion(uuid)
  to service_role;


-- ---------------------------------------------------------------------
-- 5. Claim expired deletions for the scheduled worker
-- ---------------------------------------------------------------------

-- The worker must use a server-only service-role client.
-- SKIP LOCKED prevents concurrent workers from claiming the same row.
-- Expired processing leases can be reclaimed after a worker crash.
create or replace function public.claim_account_deletions(
  p_limit integer
)
returns table (
  user_id uuid,
  lease_token uuid,
  attempt_count integer,
  delete_after timestamptz
)
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_now timestamptz := clock_timestamp();
begin
  if p_limit is null or p_limit < 1 or p_limit > 100 then
    raise exception using
      errcode = '22023',
      message = 'INVALID_CLAIM_LIMIT';
  end if;

  return query
  with candidates as (
    select d.user_id
    from account_security.pending_account_deletions d
    where
      (
        d.state = 'pending'
        and d.delete_after <= v_now
        and (
          d.next_attempt_at is null
          or d.next_attempt_at <= v_now
        )
      )
      or
      (
        d.state = 'processing'
        and d.lease_until <= v_now
      )
    order by d.delete_after asc
    limit p_limit
    for update of d skip locked
  )
  update account_security.pending_account_deletions d
  set
    state = 'processing',
    lease_token = pg_catalog.gen_random_uuid(),
    lease_until = v_now + interval '15 minutes',
    attempt_count = d.attempt_count + 1,
    next_attempt_at = null
  from candidates c
  where d.user_id = c.user_id
  returning
    d.user_id,
    d.lease_token,
    d.attempt_count,
    d.delete_after;
end;
$$;

alter function public.claim_account_deletions(integer) owner to postgres;

revoke all on function public.claim_account_deletions(integer)
  from public, anon, authenticated;

grant execute on function public.claim_account_deletions(integer)
  to service_role;


-- ---------------------------------------------------------------------
-- 6. Release a failed worker claim for retry
-- ---------------------------------------------------------------------

-- Store only a short, allow-listed error code. Never store provider
-- messages, credentials, emails, or arbitrary exception text.
create or replace function public.release_account_deletion_claim(
  p_user_id uuid,
  p_lease_token uuid,
  p_retry_seconds integer,
  p_error_code text
)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_updated integer;
begin
  if p_user_id is null or p_lease_token is null then
    raise exception using
      errcode = '22023',
      message = 'INVALID_CLAIM';
  end if;

  if p_retry_seconds is null
    or p_retry_seconds < 30
    or p_retry_seconds > 86400
  then
    raise exception using
      errcode = '22023',
      message = 'INVALID_RETRY_DELAY';
  end if;

  if p_error_code is null
    or p_error_code !~ '^[A-Z0-9_]{1,64}$'
  then
    raise exception using
      errcode = '22023',
      message = 'INVALID_ERROR_CODE';
  end if;

  update account_security.pending_account_deletions d
  set
    state = 'pending',
    lease_token = null,
    lease_until = null,
    next_attempt_at =
      clock_timestamp() + pg_catalog.make_interval(secs => p_retry_seconds),
    last_error_code = p_error_code
  where d.user_id = p_user_id
    and d.state = 'processing'
    and d.lease_token = p_lease_token;

  get diagnostics v_updated = row_count;

  return v_updated = 1;
end;
$$;

alter function public.release_account_deletion_claim(
  uuid,
  uuid,
  integer,
  text
) owner to postgres;

revoke all on function public.release_account_deletion_claim(
  uuid,
  uuid,
  integer,
  text
) from public, anon, authenticated;

grant execute on function public.release_account_deletion_claim(
  uuid,
  uuid,
  integer,
  text
) to service_role;


-- ---------------------------------------------------------------------
-- 7. Restrict profile access while deletion is pending
-- ---------------------------------------------------------------------

-- These are RESTRICTIVE policies. They add an AND condition to existing
-- permissive policies without replacing the app's ownership policies.
create policy "Require active account for profile reads"
  on public.profiles
  as restrictive
  for select
  to authenticated
  using ((select public.is_account_active()));

create policy "Require active account for profile inserts"
  on public.profiles
  as restrictive
  for insert
  to authenticated
  with check ((select public.is_account_active()));

create policy "Require active account for profile updates"
  on public.profiles
  as restrictive
  for update
  to authenticated
  using ((select public.is_account_active()))
  with check ((select public.is_account_active()));


-- ---------------------------------------------------------------------
-- 8. Restrict Storage operations while deletion is pending
-- ---------------------------------------------------------------------

-- This protects authenticated Storage operations.
-- Public bucket objects accessed without authentication remain publicly
-- accessible by design; public content requires separate consideration.
create policy "Require active account for storage operations"
  on storage.objects
  as restrictive
  for all
  to authenticated
  using ((select public.is_account_active()))
  with check ((select public.is_account_active()));

commit;
