-- Read-only, service-role-only discovery of Storage objects owned by an
-- account being permanently deleted.
--
-- Storage records must only be deleted through the Supabase Storage API.
-- This function deliberately performs SELECT operations only.
--
-- Ownership is established exclusively by storage.objects.owner_id.
-- Null-owned objects and objects belonging to other users are excluded.

begin;

create or replace function public.list_account_storage_objects(
  p_user_id uuid,
  p_after_id uuid default null,
  p_limit integer default 200
)
returns table (
  id uuid,
  bucket_id text,
  name text,
  owner_id text,
  version text,
  archived_at timestamptz,
  is_versioned boolean,
  is_delete_marker boolean
)
language plpgsql
security definer
set search_path = ''
as $$
begin
  if p_user_id is null then
    raise exception using
      errcode = '22023',
      message = 'INVALID_USER_ID';
  end if;

  if p_limit is null or p_limit < 1 or p_limit > 200 then
    raise exception using
      errcode = '22023',
      message = 'INVALID_PAGE_LIMIT';
  end if;

  return query
  select
    o.id,
    o.bucket_id,
    o.name,
    o.owner_id,
    o.version,
    o.archived_at,
    o.is_versioned,
    o.is_delete_marker
  from storage.objects o
  where o.owner_id = p_user_id::text
    and (
      p_after_id is null
      or o.id > p_after_id
    )
  order by o.id
  limit p_limit;
end;
$$;

alter function public.list_account_storage_objects(uuid, uuid, integer)
  owner to postgres;

revoke all on function public.list_account_storage_objects(uuid, uuid, integer)
  from public, anon, authenticated, service_role;

grant execute on function public.list_account_storage_objects(uuid, uuid, integer)
  to service_role;

commit;
