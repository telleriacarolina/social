-- Return only the authenticated caller's password-change limit status.
--
-- This function is informational. The auth.users trigger remains the
-- authoritative enforcement mechanism and retains its transaction lock.
--
-- No user ID is accepted as an argument. The caller is derived from auth.uid().

create or replace function public.get_current_password_change_limit()
returns text
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_user_id uuid;
  v_now timestamptz := pg_catalog.clock_timestamp();

  v_24h bigint;
  v_14d bigint;
  v_31d bigint;
begin
  v_user_id := auth.uid();

  if v_user_id is null then
    raise exception using
      errcode = '42501',
      message = 'Authentication required';
  end if;

  select
    count(*) filter (
      where changed_at >= v_now - interval '24 hours'
    ),
    count(*) filter (
      where changed_at >= v_now - interval '14 days'
    ),
    count(*) filter (
      where changed_at >= v_now - interval '31 days'
    )
  into v_24h, v_14d, v_31d
  from account_security.account_change_events
  where user_id = v_user_id
    and change_type = 'password'
    and changed_at >= v_now - interval '31 days';

  if v_24h >= 4 then
    return 'PASSWORD_CHANGE_LIMIT_24H';
  end if;

  if v_14d >= 8 then
    return 'PASSWORD_CHANGE_LIMIT_14D';
  end if;

  if v_31d >= 10 then
    return 'PASSWORD_CHANGE_LIMIT_31D';
  end if;

  return null;
end;
$function$;

-- Ensure the function executes with the trusted migration owner.
alter function public.get_current_password_change_limit()
  owner to postgres;

-- Only authenticated callers may execute the function.
revoke all on function public.get_current_password_change_limit()
  from public, anon, authenticated, service_role;

grant execute on function public.get_current_password_change_limit()
  to authenticated;
