-- The owner can rename a group.
create or replace function public.rename_group(gid uuid, gname text) returns void
language plpgsql security definer set search_path = '' as $$
declare n text := trim(regexp_replace(coalesce(gname, ''), '\s+', ' ', 'g'));
begin
  if char_length(n) not between 1 and 40 then raise exception 'bad_name'; end if;
  update public.groups set name = n where id = gid and owner_id = auth.uid();
  if not found then raise exception 'not_owner'; end if;
end $$;
revoke execute on function public.rename_group(uuid, text) from public, anon;
grant execute on function public.rename_group(uuid, text) to authenticated;

-- Admins invite; only the owner removes people. Anyone but the owner can still leave.
create or replace function public.remove_group_member(gid uuid, uid uuid) returns void
language plpgsql security definer set search_path = '' as $$
declare own uuid := (select g.owner_id from public.groups g where g.id = gid);
begin
  if own is null or uid = own or auth.uid() is null or (auth.uid() <> uid and auth.uid() <> own) then raise exception 'not_allowed'; end if;
  delete from public.group_members where group_id = gid and user_id = uid;
end $$;
