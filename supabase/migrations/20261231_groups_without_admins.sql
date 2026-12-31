-- Only a group's owner manages it; joining works by the invite link alone. Applied 31 Dec 2026 (migration groups_without_admins).
update public.groups set all_admin = false where all_admin;
create or replace function public.can_manage(gid uuid, uid uuid) returns boolean language sql stable security definer set search_path to '' as $$
  select exists (select 1 from public.groups g where g.id = gid and g.owner_id = uid);
$$;
revoke execute on function public.set_group_admins(uuid, boolean) from public, anon, authenticated;
