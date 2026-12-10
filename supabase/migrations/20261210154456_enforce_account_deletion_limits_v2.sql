-- Enforce durable account-deletion limits using a keyed email fingerprint.
--
-- Limits:
--   1 successful deletion per rolling 24 hours
--   2 successful deletions per rolling 14 days
--   3 successful deletions per rolling 30 days
--   7 successful deletions per rolling 365 days
--
-- Security properties:
--   - Raw email addresses are never stored in the deletion audit table.
--   - Deleted Auth user IDs are never stored in the deletion audit table.
--   - A keyed HMAC fingerprint preserves history across account recreation.
--   - The HMAC key is generated using pgcrypto and stored in Supabase Vault.
--   - Application roles cannot directly read or modify deletion audit records.
--   - The BEFORE DELETE trigger records the event in the Auth deletion
--     transaction. Failed deletions roll back their audit event.
--   - An advisory transaction lock serializes deletion attempts for the
--     same normalized email address.
--
-- This migration enforces deletion limits. It does not implement Storage,
-- authored-content, or background-job cleanup.

-- pgcrypto is already installed in the local environment under extensions.
create extension if not exists pgcrypto with schema extensions;

-- Keep the HMAC key in Vault rather than an application-accessible table.
-- Generate it once. Do not rotate this key without re-fingerprinting
-- retained deletion history.
do $migration$
begin
  if not exists (
    select 1
    from vault.decrypted_secrets
    where name = 'account_deletion_email_hmac_key'
  ) then
    perform vault.create_secret(
      pg_catalog.encode(extensions.gen_random_bytes(32), 'hex'),
      'account_deletion_email_hmac_key',
      'HMAC key for durable account-deletion email fingerprints.'
    );
  end if;
end;
$migration$;

-- Keep deletion history independent of auth.users so it survives deletion
-- and recreation of an account using the same email address.
create table account_security.account_deletion_events (
  id bigint generated always as identity primary key,

  email_fingerprint bytea not null
    check (pg_catalog.octet_length(email_fingerprint) = 32),

  deleted_at timestamptz not null default pg_catalog.clock_timestamp()
);

comment on table account_security.account_deletion_events is
  'Private audit history used to enforce rolling account-deletion limits. Contains keyed email fingerprints, not raw email addresses or Auth user IDs.';

comment on column account_security.account_deletion_events.email_fingerprint is
  'SHA-256 HMAC of the normalized email address, using a key stored in Supabase Vault.';

comment on column account_security.account_deletion_events.deleted_at is
  'Database timestamp of the successful Auth deletion transaction.';

create index account_deletion_events_fingerprint_time_idx
  on account_security.account_deletion_events (
    email_fingerprint,
    deleted_at desc
  );

alter table account_security.account_deletion_events owner to postgres;
alter table account_security.account_deletion_events enable row level security;

-- No application role may read or modify deletion history directly.
revoke all on table account_security.account_deletion_events
  from public, anon, authenticated, service_role;

-- Convert an email address into a stable keyed fingerprint.
--
-- Normalization is deliberately limited to trimming surrounding whitespace
-- and lowercasing. Provider-specific aliases such as plus-addressing and
-- dots are not rewritten.
create or replace function account_security.email_fingerprint(
  p_email text
)
returns bytea
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_secret text;
begin
  if p_email is null or pg_catalog.btrim(p_email) = '' then
    raise exception using
      errcode = '22023',
      message = 'ACCOUNT_DELETION_EMAIL_REQUIRED';
  end if;

  select decrypted_secret
  into v_secret
  from vault.decrypted_secrets
  where name = 'account_deletion_email_hmac_key';

  if v_secret is null or pg_catalog.length(v_secret) <> 64 then
    raise exception using
      errcode = '55000',
      message = 'ACCOUNT_DELETION_HMAC_KEY_UNAVAILABLE';
  end if;

  return extensions.hmac(
    pg_catalog.convert_to(
      pg_catalog.lower(pg_catalog.btrim(p_email)),
      'UTF8'
    ),
    pg_catalog.convert_to(v_secret, 'UTF8'),
    'sha256'
  );
end;
$function$;

alter function account_security.email_fingerprint(text)
  owner to postgres;

revoke all on function account_security.email_fingerprint(text)
  from public, anon, authenticated, service_role;

-- Enforce limits transactionally whenever an Auth user is deleted.
create or replace function account_security.enforce_account_deletion_limits()
returns trigger
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_fingerprint bytea;
  v_now timestamptz;

  v_24h bigint;
  v_14d bigint;
  v_30d bigint;
  v_365d bigint;
begin
  -- Email-based deletion limits cannot be evaluated without an email.
  -- The currently supported Social signup flow requires an email address.
  if old.email is null or pg_catalog.btrim(old.email) = '' then
    raise exception using
      errcode = 'P0001',
      message = 'ACCOUNT_DELETION_EMAIL_REQUIRED';
  end if;

  v_fingerprint :=
    account_security.email_fingerprint(old.email);

  -- Serialize deletion attempts for this email fingerprint.
  -- Hash collisions can only cause additional serialization; they cannot
  -- bypass a deletion limit.
  perform pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(
      pg_catalog.encode(v_fingerprint, 'hex'),
      0
    )
  );

  -- Capture time only after acquiring the lock.
  v_now := pg_catalog.clock_timestamp();

  -- Events older than the longest rolling window cannot affect future
  -- decisions. Remove them while holding the fingerprint lock.
  delete from account_security.account_deletion_events
  where email_fingerprint = v_fingerprint
    and deleted_at < v_now - interval '365 days';

  select
    count(*) filter (
      where deleted_at >= v_now - interval '24 hours'
    ),
    count(*) filter (
      where deleted_at >= v_now - interval '14 days'
    ),
    count(*) filter (
      where deleted_at >= v_now - interval '30 days'
    ),
    count(*)
  into
    v_24h,
    v_14d,
    v_30d,
    v_365d
  from account_security.account_deletion_events
  where email_fingerprint = v_fingerprint
    and deleted_at >= v_now - interval '365 days';

  if v_24h >= 1 then
    raise exception using
      errcode = 'P0001',
      message = 'ACCOUNT_DELETION_LIMIT_24H';
  end if;

  if v_14d >= 2 then
    raise exception using
      errcode = 'P0001',
      message = 'ACCOUNT_DELETION_LIMIT_14D';
  end if;

  if v_30d >= 3 then
    raise exception using
      errcode = 'P0001',
      message = 'ACCOUNT_DELETION_LIMIT_30D';
  end if;

  if v_365d >= 7 then
    raise exception using
      errcode = 'P0001',
      message = 'ACCOUNT_DELETION_LIMIT_365D';
  end if;

  -- This insert shares the Auth deletion transaction.
  -- If the Auth deletion fails, the audit event rolls back as well.
  insert into account_security.account_deletion_events (
    email_fingerprint,
    deleted_at
  )
  values (
    v_fingerprint,
    v_now
  );

  return old;
end;
$function$;

alter function account_security.enforce_account_deletion_limits()
  owner to postgres;

revoke all on function account_security.enforce_account_deletion_limits()
  from public, anon, authenticated, service_role;

-- The trigger is authoritative. It cannot be bypassed by skipping the
-- informational status RPC.
create trigger enforce_account_deletion_limits
before delete on auth.users
for each row
execute function account_security.enforce_account_deletion_limits();

-- Return only the authenticated caller's current deletion-limit status.
--
-- This RPC is informational. The BEFORE DELETE trigger remains authoritative.
-- No email address or user ID is accepted as an argument.
create or replace function public.get_current_account_deletion_limit()
returns text
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_user_id uuid;
  v_email text;
  v_fingerprint bytea;
  v_now timestamptz := pg_catalog.clock_timestamp();

  v_24h bigint;
  v_14d bigint;
  v_30d bigint;
  v_365d bigint;
begin
  v_user_id := auth.uid();

  if v_user_id is null then
    raise exception using
      errcode = '42501',
      message = 'Authentication required';
  end if;

  select email
  into v_email
  from auth.users
  where id = v_user_id;

  if v_email is null or pg_catalog.btrim(v_email) = '' then
    raise exception using
      errcode = 'P0001',
      message = 'ACCOUNT_DELETION_EMAIL_REQUIRED';
  end if;

  v_fingerprint :=
    account_security.email_fingerprint(v_email);

  select
    count(*) filter (
      where deleted_at >= v_now - interval '24 hours'
    ),
    count(*) filter (
      where deleted_at >= v_now - interval '14 days'
    ),
    count(*) filter (
      where deleted_at >= v_now - interval '30 days'
    ),
    count(*)
  into
    v_24h,
    v_14d,
    v_30d,
    v_365d
  from account_security.account_deletion_events
  where email_fingerprint = v_fingerprint
    and deleted_at >= v_now - interval '365 days';

  if v_24h >= 1 then
    return 'ACCOUNT_DELETION_LIMIT_24H';
  end if;

  if v_14d >= 2 then
    return 'ACCOUNT_DELETION_LIMIT_14D';
  end if;

  if v_30d >= 3 then
    return 'ACCOUNT_DELETION_LIMIT_30D';
  end if;

  if v_365d >= 7 then
    return 'ACCOUNT_DELETION_LIMIT_365D';
  end if;

  return null;
end;
$function$;

alter function public.get_current_account_deletion_limit()
  owner to postgres;

-- Only authenticated callers may inspect their own deletion-limit status.
revoke all on function public.get_current_account_deletion_limit()
  from public, anon, authenticated, service_role;

grant execute on function public.get_current_account_deletion_limit()
  to authenticated;
