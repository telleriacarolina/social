-- Harden account deletion worker leases.
--
-- Guarantees:
--   - Expired lease owners cannot renew or release their claims.
--   - Superseded lease tokens cannot operate on a claim.
--   - Workers can validate current ownership before external operations.
--   - Lease renewal is fixed at 15 minutes.
--   - Existing deletion deadlines and rate limits remain unchanged.
--
-- External Supabase Storage and Auth API operations cannot be made
-- transactionally atomic with these database lease checks. Workers must
-- validate immediately before each irreversible external operation.

begin;

-- ---------------------------------------------------------------------
-- 1. Validate current lease ownership
-- ---------------------------------------------------------------------

create or replace function public.validate_account_deletion_claim(
  p_user_id uuid,
  p_lease_token uuid
)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_now timestamptz := pg_catalog.clock_timestamp();
begin
  if p_user_id is null or p_lease_token is null then
    return false;
  end if;

  return exists (
    select 1
    from account_security.pending_account_deletions d
    where d.user_id = p_user_id
      and d.state = 'processing'
      and d.lease_token = p_lease_token
      and d.lease_until > v_now
      and d.delete_after <= v_now
  );
end;
$$;

alter function public.validate_account_deletion_claim(uuid, uuid)
  owner to postgres;

revoke all on function public.validate_account_deletion_claim(uuid, uuid)
  from public, anon, authenticated, service_role;

grant execute on function public.validate_account_deletion_claim(uuid, uuid)
  to service_role;


-- ---------------------------------------------------------------------
-- 2. Renew a current, unexpired lease
-- ---------------------------------------------------------------------

create or replace function public.renew_account_deletion_claim(
  p_user_id uuid,
  p_lease_token uuid
)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_now timestamptz;
  v_lease_until timestamptz;
  v_delete_after timestamptz;
begin
  if p_user_id is null or p_lease_token is null then
    return false;
  end if;

  select d.lease_until, d.delete_after
  into v_lease_until, v_delete_after
  from account_security.pending_account_deletions d
  where d.user_id = p_user_id
    and d.state = 'processing'
    and d.lease_token = p_lease_token
  for update;

  if not found then
    return false;
  end if;

  v_now := pg_catalog.clock_timestamp();

  if v_lease_until <= v_now or v_delete_after > v_now then
    return false;
  end if;

  update account_security.pending_account_deletions d
  set lease_until = v_now + interval '15 minutes'
  where d.user_id = p_user_id;

  return true;
end;
$$;

alter function public.renew_account_deletion_claim(uuid, uuid)
  owner to postgres;

revoke all on function public.renew_account_deletion_claim(uuid, uuid)
  from public, anon, authenticated, service_role;

grant execute on function public.renew_account_deletion_claim(uuid, uuid)
  to service_role;


-- ---------------------------------------------------------------------
-- 3. Replace release with an expiry-aware implementation
-- ---------------------------------------------------------------------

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
  v_now timestamptz := pg_catalog.clock_timestamp();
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
      v_now + pg_catalog.make_interval(secs => p_retry_seconds),
    last_error_code = p_error_code
  where d.user_id = p_user_id
    and d.state = 'processing'
    and d.lease_token = p_lease_token
    and d.lease_until > v_now
    and d.delete_after <= v_now;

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
) from public, anon, authenticated, service_role;

grant execute on function public.release_account_deletion_claim(
  uuid,
  uuid,
  integer,
  text
) to service_role;

commit;
