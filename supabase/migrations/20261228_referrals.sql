create table public.ref_codes (
  user_id uuid primary key references auth.users(id) on delete cascade,
  code text not null unique,
  created_at timestamptz not null default now()
);
alter table public.ref_codes enable row level security;
revoke all on public.ref_codes from anon, authenticated;

/* One row per person who signed up through a link. It outlives both accounts (without names or addresses), so deleting and signing up again earns nothing. */
create table public.referrals (
  id uuid primary key default gen_random_uuid(),
  friend uuid unique references auth.users(id) on delete set null,
  referrer uuid references auth.users(id) on delete set null,
  mail_hash text not null unique,
  created_at timestamptz not null default now(),
  done_at timestamptz,
  referrer_paid boolean not null default false
);
create index referrals_referrer on public.referrals (referrer);
alter table public.referrals enable row level security;
revoke all on public.referrals from anon, authenticated;

alter table public.admin_config add column ref_bonus integer not null default 3, add column ref_cap integer not null default 5, add column ref_salt text not null default gen_random_uuid()::text;
alter table public.plan_uses add column bonus boolean not null default false;

/* The same inbox written differently counts as one address. */
create function public.plain_mail(m text) returns text language sql immutable set search_path to '' as $f$
  select case when d in ('gmail.com','googlemail.com') then replace(n, '.', '') || '@gmail.com' else n || '@' || d end
  from (select split_part(split_part(lower(trim(m)), '@', 1), '+', 1) n, split_part(lower(trim(m)), '@', 2) d) x;
$f$;

create function public.bonus_left(uid uuid) returns integer language sql stable security definer set search_path to '' as $f$
  select greatest(0, (select c.ref_bonus from public.admin_config c where c.id = 1)
    * (select count(*) from public.referrals r where r.done_at is not null and (r.friend = uid or (r.referrer = uid and r.referrer_paid)))
    - (select count(*) from public.plan_uses u where u.user_id = uid and u.kind = 'match' and u.bonus))::integer;
$f$;

create or replace function public.sessions_used(uid uuid) returns integer language sql stable security definer set search_path to '' as $f$
  select count(*)::integer from public.plan_uses u where u.user_id = uid and u.kind = 'match' and not u.bonus and u.used_at >= public.month_start();
$f$;

create or replace function public.my_sessions() returns jsonb language sql stable security definer set search_path to '' as $f$
  select case when auth.uid() is null then null else jsonb_build_object('used', public.sessions_used(auth.uid()), 'limit', public.session_limit(auth.uid()), 'bonus', public.bonus_left(auth.uid()),
    'scans_used', public.scans_used(auth.uid()), 'scans_limit', public.scan_limit(auth.uid()), 'resets', public.month_start() + interval '1 month') end;
$f$;

create or replace function public.match_before_insert() returns trigger language plpgsql security definer set search_path to '' as $f$
begin
  if exists (select 1 from public.matches m where m.id = new.id) then return new; end if;
  perform pg_advisory_xact_lock(hashtextextended(new.user_id::text, 0));
  if new.ended_at is null and public.is_paid(new.user_id) and exists (select 1 from public.matches m where m.user_id = new.user_id and m.ended_at is null) then
    raise exception 'active_elsewhere' using errcode = 'P0001';
  end if;
  if not exists (select 1 from public.plan_uses u where u.ref = new.id and u.user_id = new.user_id) and public.sessions_used(new.user_id) >= public.session_limit(new.user_id)
     and public.bonus_left(new.user_id) = 0 then
    raise exception 'no_sessions' using errcode = 'P0001';
  end if;
  return new;
end $f$;

create or replace function public.match_session() returns trigger language plpgsql security definer set search_path to '' as $f$
declare p record; was boolean := false; now_on boolean := coalesce(new.periods, '{}'::jsonb) <> '{}'::jsonb;
begin
  if tg_op = 'UPDATE' then was := coalesce(old.periods, '{}'::jsonb) <> '{}'::jsonb; end if;
  if now_on and not was then
    if exists (select 1 from public.plan_uses u where u.ref = new.id and u.user_id = new.user_id and u.kind = 'scan') then return null; end if;
    perform pg_advisory_xact_lock(hashtextextended(new.user_id::text, 0));
    select * into p from public.plan_for(new.user_id);
    /* the monthly sessions go first, the extra ones after */
    insert into public.plan_uses (ref, kind, user_id, pool, bonus) values (new.id, 'match', new.user_id, p.pool,
      public.sessions_used(new.user_id) >= public.session_limit(new.user_id) and public.bonus_left(new.user_id) > 0) on conflict (ref, kind) do nothing;
  elsif was and not now_on and new.ended_at is null then
    perform public.return_session(new.id);
  end if;
  return null;
end $f$;

/* The signed-in user's own link and what it brought in. */
create function public.my_referral() returns jsonb language plpgsql security definer set search_path to '' as $f$
declare uid uuid := auth.uid(); c text;
begin
  if uid is null then raise exception 'not_signed_in'; end if;
  select r.code into c from public.ref_codes r where r.user_id = uid;
  if c is null then
    insert into public.ref_codes (user_id, code) values (uid, substr(replace(gen_random_uuid()::text, '-', ''), 1, 12)) on conflict (user_id) do nothing;
    select r.code into c from public.ref_codes r where r.user_id = uid;
  end if;
  return (select jsonb_build_object('code', c, 'bonus', k.ref_bonus, 'cap', k.ref_cap, 'left', public.bonus_left(uid),
      'joined', (select count(*) from public.referrals r where r.referrer = uid and r.friend is not null and r.done_at is null
                  and exists (select 1 from auth.users u where u.id = r.friend and u.email_confirmed_at is not null)),
      'done', (select count(*) from public.referrals r where r.referrer = uid and r.referrer_paid),
      'mine', (select case when r.done_at is null then 'waiting' else 'done' end from public.referrals r where r.friend = uid))
    from public.admin_config k where k.id = 1);
end $f$;

/* Only a brand-new account can be somebody's friend, and its referrer always existed before it, so nobody can refer in a circle. */
create function public.referral_signup() returns trigger language plpgsql security definer set search_path to '' as $f$
declare c text := lower(trim(coalesce(new.raw_user_meta_data->>'ref_code', ''))); by_id uuid; m text; d text;
begin
  if c !~ '^[0-9a-f]{12}$' then return new; end if;
  begin
    m := public.plain_mail(new.email); d := split_part(m, '@', 2);
    select r.user_id into by_id from public.ref_codes r where r.code = c;
    if by_id is null or by_id = new.id then return new; end if;
    if d in ('mailinator.com','guerrillamail.com','sharklasers.com','10minutemail.com','temp-mail.org','tempmail.com','yopmail.com','trashmail.com','getnada.com','maildrop.cc','dispostable.com','throwawaymail.com','moakt.com','mohmal.com','emailondeck.com','fakeinbox.com','mintemail.com','tempr.email','1secmail.com','mail.tm') then return new; end if;
    if exists (select 1 from auth.users u where u.id <> new.id and public.plain_mail(u.email) = m) then return new; end if;
    insert into public.referrals (friend, referrer, mail_hash)
      select new.id, by_id, encode(sha256(convert_to(k.ref_salt || m, 'UTF8')), 'hex') from public.admin_config k where k.id = 1 on conflict do nothing;
  exception when others then null;  /* a bonus must never stop a sign-up */
  end;
  return new;
end $f$;
create trigger referral_signup after insert on auth.users for each row execute function public.referral_signup();

/* The extra sessions arrive once the friend has really logged a match: 10 entries, the latest at least 20 minutes after kick-off by the server's clock. Scanned logs do not count. */
create function public.referral_check() returns trigger language plpgsql security definer set search_path to '' as $f$
declare r record; cap integer;
begin
  if new.kind = 'marker' then return null; end if;
  select x.id, x.referrer into r from public.referrals x where x.friend = new.user_id and x.done_at is null;
  if not found then return null; end if;
  begin
    if not exists (select 1 from public.plan_uses u join public.matches m on m.id = u.ref where u.ref = new.match_id and u.kind = 'match' and u.user_id = new.user_id and m.user_id = new.user_id and u.used_at <= now() - interval '20 minutes')
       or (select count(*) from public.events e where e.match_id = new.match_id and e.user_id = new.user_id and e.kind <> 'marker') < 10 then return null; end if;
    perform pg_advisory_xact_lock(hashtextextended(coalesce(r.referrer, new.user_id)::text, 2));
    select k.ref_cap into cap from public.admin_config k where k.id = 1;
    update public.referrals x set done_at = now(), referrer_paid = x.referrer is not null and (select count(*) from public.referrals y where y.referrer = x.referrer and y.referrer_paid) < cap
      where x.id = r.id and x.done_at is null;
  exception when others then null;  /* nor stop an entry from being saved */
  end;
  return null;
end $f$;
create trigger referral_check after insert on public.events for each row execute function public.referral_check();

revoke all on function public.plain_mail(text), public.bonus_left(uuid), public.referral_signup(), public.referral_check(), public.my_referral() from public, anon, authenticated;
grant execute on function public.my_referral() to authenticated;
grant execute on function public.plain_mail(text), public.bonus_left(uuid) to service_role;

update public.admin_config set session_limit = 3 where id = 1;
alter table public.admin_config alter column session_limit set default 3;
