-- A referral link opened after signing up still counts: within 7 days, once per person, and only from an account older than their own.
create or replace function public.add_referral(ref text) returns text language plpgsql security definer set search_path to '' as $$
declare uid uuid := auth.uid(); c text := lower(trim(coalesce(ref, ''))); me record; by_id uuid; by_at timestamptz; m text; n integer;
begin
  if uid is null then raise exception 'not_signed_in'; end if;
  if c !~ '^[0-9a-f]{12}$' then return 'invalid'; end if;
  select u.email, u.created_at into me from auth.users u where u.id = uid;
  select r.user_id, u.created_at into by_id, by_at from public.ref_codes r join auth.users u on u.id = r.user_id where r.code = c;
  if by_id is null then return 'invalid'; end if;
  if by_id = uid then return 'own'; end if;
  if exists (select 1 from public.referrals x where x.friend = uid) then return 'already'; end if;
  if me.created_at < now() - interval '7 days' or by_at >= me.created_at then return 'not_new'; end if;
  m := public.plain_mail(me.email);
  if split_part(m, '@', 2) in ('mailinator.com','guerrillamail.com','sharklasers.com','10minutemail.com','temp-mail.org','tempmail.com','yopmail.com','trashmail.com','getnada.com','maildrop.cc','dispostable.com','throwawaymail.com','moakt.com','mohmal.com','emailondeck.com','fakeinbox.com','mintemail.com','tempr.email','1secmail.com','mail.tm')
     or exists (select 1 from auth.users u where u.id <> uid and public.plain_mail(u.email) = m) then return 'not_new'; end if;
  insert into public.referrals (friend, referrer, mail_hash)
    select uid, by_id, encode(sha256(convert_to(k.ref_salt || m, 'UTF8')), 'hex') from public.admin_config k where k.id = 1 on conflict do nothing;
  get diagnostics n = row_count;
  return case when n = 1 then 'added' else 'not_new' end;
end $$;
revoke all on function public.add_referral(text) from public, anon;
grant execute on function public.add_referral(text) to authenticated;
