-- Temporary, from 2 January 2027: new accounts count as confirmed at once, because work email scanners use up the confirmation link.
-- To switch confirmation back on: drop trigger skip_confirm on auth.users; drop function public.skip_confirm();
create or replace function public.skip_confirm() returns trigger language plpgsql security definer set search_path to '' as $$
begin
  if new.email is not null and new.email_confirmed_at is null then new.email_confirmed_at := now(); end if;
  return new;
end $$;
revoke all on function public.skip_confirm() from public, anon, authenticated;
create trigger skip_confirm before insert on auth.users for each row execute function public.skip_confirm();
