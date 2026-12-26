-- Plans (Free, Basic, Pro, Team) replace session packs. Still dormant until admin_config.paid_live is on, testers excepted (is_paid).
-- The old session_packs and session_uses tables are kept but no longer used.
create table if not exists public.subscriptions (
  user_id uuid primary key references auth.users(id) on delete cascade,
  plan text not null check (plan in ('basic', 'pro', 'team')),
  status text not null,                 -- as at Stripe: active, trialing, past_due, canceled ...
  customer text,
  subscription_id text unique,          -- null = a Team set up by hand, paid by invoice
  price_pence integer,
  started_at timestamptz not null default now(),
  period_start timestamptz not null default now(),
  period_end timestamptz not null,
  cancelling boolean not null default false,
  next_plan text,
  refunded_pence integer,
  updated_at timestamptz not null default now()
);
-- People on someone else's Team.
create table if not exists public.team_members (
  user_id uuid primary key references auth.users(id) on delete cascade,
  owner_id uuid not null references auth.users(id) on delete cascade
);
-- One row per match logged and per paper log scanned. pool: whose monthly scans it counts towards.
create table if not exists public.plan_uses (
  ref uuid not null, kind text not null check (kind in ('match', 'scan')),
  user_id uuid not null references auth.users(id) on delete cascade,
  pool uuid not null, used_at timestamptz not null default now(),
  primary key (ref, kind)
);
create index if not exists plan_uses_user on public.plan_uses (user_id, kind, used_at);
create index if not exists plan_uses_pool on public.plan_uses (pool, kind, used_at);
-- Which plan emails have gone out, so none is sent twice.
create table if not exists public.plan_mails (
  subscription_id text not null, kind text not null, period_end timestamptz not null, sent_at timestamptz not null default now(),
  primary key (subscription_id, kind, period_end)
);
do $$ declare t text; begin
  foreach t in array array['subscriptions', 'team_members', 'plan_uses', 'plan_mails'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on public.%I from anon, authenticated', t);
    execute format('grant select, insert, update, delete on public.%I to service_role', t);
  end loop;
end $$;

create or replace function public.sub_on(s public.subscriptions) returns boolean
language sql stable set search_path = '' as $$
  select s.status in ('active', 'trialing', 'past_due') and s.period_end > now() - interval '7 days';  -- a week for a late renewal to come through
$$;

create or replace function public.plan_for(uid uuid, out plan text, out pool uuid)
language plpgsql stable security definer set search_path = '' as $$
begin
  select s.plan, s.user_id into plan, pool from public.subscriptions s where s.user_id = uid and public.sub_on(s);
  if plan is null or plan <> 'team' then
    select 'team', s.user_id into plan, pool from public.team_members t join public.subscriptions s on s.user_id = t.owner_id
     where t.user_id = uid and s.plan = 'team' and public.sub_on(s);
    if not found then select s.plan, s.user_id into plan, pool from public.subscriptions s where s.user_id = uid and public.sub_on(s); end if;
  end if;
  plan := coalesce(plan, 'free'); pool := coalesce(pool, uid);
end $$;

-- Team is sold as unlimited; 100 a month per person is the fair use limit named in the Terms.
create or replace function public.plan_limit(p text, k text) returns integer
language sql immutable set search_path = '' as $$
  select case k when 'match' then case p when 'team' then 100 when 'pro' then 25 when 'basic' then 10 else 3 end
                else case p when 'team' then 30 when 'pro' then 5 else 0 end end;
$$;

create or replace function public.month_start() returns timestamptz
language sql stable set search_path = '' as $$ select date_trunc('month', now() at time zone 'utc') at time zone 'utc'; $$;

create or replace function public.can_share(uid uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select not public.is_paid(uid) or (select plan in ('pro', 'team') from public.plan_for(uid));
$$;

create or replace function public.credits_for(uid uuid) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare p record; s public.subscriptions; m integer; c integer; lm integer; ls integer;
begin
  if not public.is_paid(uid) then return null; end if;
  select * into p from public.plan_for(uid);
  lm := public.plan_limit(p.plan, 'match'); ls := public.plan_limit(p.plan, 'scan');
  select count(*) into m from public.plan_uses u where u.user_id = uid and u.kind = 'match' and u.used_at >= public.month_start();
  select count(*) into c from public.plan_uses u where u.pool = p.pool and u.kind = 'scan' and u.used_at >= public.month_start();
  select * into s from public.subscriptions x where x.user_id = uid and public.sub_on(x);
  return jsonb_build_object('plan', p.plan, 'left', greatest(lm - m, 0), 'limit', lm, 'unlimited', p.plan = 'team', 'scans_left', greatest(ls - c, 0), 'scans', ls,
    'share', p.plan in ('pro', 'team'), 'resets', public.month_start() + interval '1 month')
    || case when s.subscription_id is not null then jsonb_build_object('own', true, 'price', s.price_pence, 'ends', s.period_end, 'cancelling', s.cancelling, 'next_plan', s.next_plan,
         'refund_until', case when s.period_start > now() - interval '14 days' then s.period_start + interval '14 days' end) else '{}'::jsonb end;
end $$;

-- A new match takes one session of this month. One live match per account.
create or replace function public.match_before_insert() returns trigger
language plpgsql security definer set search_path = '' as $$
declare p record;
begin
  if exists (select 1 from public.matches m where m.id = new.id) then return new; end if;  -- the app saves with upsert
  if not public.is_paid(new.user_id) then return new; end if;
  perform pg_advisory_xact_lock(hashtextextended(new.user_id::text, 0));
  if new.ended_at is null and exists (select 1 from public.matches m where m.user_id = new.user_id and m.ended_at is null) then
    raise exception 'active_elsewhere' using errcode = 'P0001';
  end if;
  if exists (select 1 from public.plan_uses u where u.ref = new.id and u.kind = 'match') then return new; end if;
  select * into p from public.plan_for(new.user_id);
  if (select count(*) from public.plan_uses u where u.user_id = new.user_id and u.kind = 'match' and u.used_at >= public.month_start()) >= public.plan_limit(p.plan, 'match') then
    raise exception 'no_sessions' using errcode = 'P0001';
  end if;
  insert into public.plan_uses (ref, kind, user_id, pool) values (new.id, 'match', new.user_id, p.pool);
  return new;
end $$;

create or replace function public.return_session(mid uuid) returns void
language sql security definer set search_path = '' as $$ delete from public.plan_uses where ref = mid and kind = 'match'; $$;

-- Called by read-log before a page is read. Several pages of one log are one scan.
create or replace function public.use_scan(uid uuid, scan uuid) returns text
language plpgsql security definer set search_path = '' as $$
declare p record; own uuid;
begin
  if not public.is_paid(uid) then return 'ok'; end if;
  select * into p from public.plan_for(uid);
  if public.plan_limit(p.plan, 'scan') = 0 then return 'plan'; end if;
  perform pg_advisory_xact_lock(hashtextextended(p.pool::text, 1));
  select u.user_id into own from public.plan_uses u where u.ref = scan and u.kind = 'scan';
  if found then return case when own = uid then 'ok' else 'limit' end; end if;
  if (select count(*) from public.plan_uses u where u.pool = p.pool and u.kind = 'scan' and u.used_at >= public.month_start()) >= public.plan_limit(p.plan, 'scan') then return 'limit'; end if;
  insert into public.plan_uses (ref, kind, user_id, pool) values (scan, 'scan', uid, p.pool);
  return 'ok';
end $$;

-- Sharing is part of Pro and Team. Without it nothing new can be shared, but what is already shared stays, and so do the groups.
create or replace function public.match_check_group() returns trigger
language plpgsql security definer set search_path = '' as $$
declare had uuid[]; may boolean;
begin
  if coalesce(cardinality(new.group_ids), 0) = 0 then new.group_ids := '{}'; return new; end if;
  if tg_op = 'UPDATE' then had := old.group_ids; else select m.group_ids into had from public.matches m where m.id = new.id and m.user_id = new.user_id; end if;
  may := public.can_share(new.user_id);
  new.group_ids := array(select distinct g from unnest(new.group_ids[1:20]) g
    where (may and public.in_group(g, new.user_id)) or (g = any(coalesce(had, '{}')) and exists (select 1 from public.groups x where x.id = g)));
  return new;
end $$;

create or replace function public.share_gate() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if auth.uid() is not null and not public.can_share(auth.uid()) then raise exception 'plan_needed' using errcode = 'P0001'; end if;
  return new;
end $$;
drop trigger if exists share_gate on public.groups;
create trigger share_gate before insert on public.groups for each row execute function public.share_gate();
drop trigger if exists share_gate on public.match_shares;
create trigger share_gate before insert on public.match_shares for each row execute function public.share_gate();

-- An account with a plan that would still renew cannot be deleted: Stripe would go on charging. The app says to cancel first.
create or replace function public.delete_account_with_code(code text) returns text
language plpgsql security definer set search_path = '' as $$
declare d public.delete_codes;
begin
  if auth.uid() is null then raise exception 'not_signed_in'; end if;
  if exists (select 1 from public.subscriptions s where s.user_id = auth.uid() and s.subscription_id is not null and not s.cancelling and s.status not in ('canceled', 'incomplete_expired')) then return 'plan'; end if;
  select * into d from public.delete_codes c where c.user_id = auth.uid() for update;
  if not found or d.expires_at < now() or d.tries >= 5 then return 'expired'; end if;
  if d.code_hash <> encode(sha256(convert_to(auth.uid()::text || coalesce(code, ''), 'UTF8')), 'hex') then
    update public.delete_codes set tries = tries + 1 where user_id = auth.uid();
    return case when d.tries >= 4 then 'expired' else 'wrong' end;
  end if;
  perform public.delete_my_account();
  return 'ok';
end $$;

-- Emails that are due now. Each is marked as sent here; the function takes the mark off again if sending fails.
create or replace function public.claim_plan_mails() returns table (subscription_id text, kind text, period_end timestamptz, period_start timestamptz, email text, name text, plan text, next_plan text, price_pence integer, refunded_pence integer)
language plpgsql security definer set search_path = '' as $$
#variable_conflict use_column
begin
  return query
  with due as (
    select s.*, k.kind from public.subscriptions s cross join lateral (
      select 'plan_' || s.plan kind where public.sub_on(s) and not (s.period_start > s.started_at + interval '30 days' and s.period_start > now() - interval '14 days')
        and not exists (select 1 from public.plan_mails m where m.subscription_id = s.subscription_id and m.kind = 'plan_' || s.plan)  -- new or changed plan, once each
      union all select 'renewed' where public.sub_on(s) and s.status <> 'past_due' and s.period_start > s.started_at + interval '30 days' and s.period_start > now() - interval '14 days'
      union all select 'soon' where public.sub_on(s) and not s.cancelling and s.period_end <= now() + interval '30 days' and s.period_end > now() + interval '7 days'
      union all select 'week' where public.sub_on(s) and not s.cancelling and s.period_end <= now() + interval '7 days' and s.period_end > now()
      union all select 'cancelled' where s.cancelling and public.sub_on(s)
      union all select 'refunded' where s.refunded_pence is not null) k
    where s.subscription_id is not null
  ), ins as (
    insert into public.plan_mails (subscription_id, kind, period_end) select d.subscription_id, d.kind, d.period_end from due d on conflict do nothing
    returning plan_mails.subscription_id, plan_mails.kind, plan_mails.period_end
  )
  select d.subscription_id, d.kind, d.period_end, d.period_start, u.email::text, p.display_name, d.plan, d.next_plan, d.price_pence, d.refunded_pence
  from ins i join due d on d.subscription_id = i.subscription_id and d.kind = i.kind and d.period_end = i.period_end
  join auth.users u on u.id = d.user_id left join public.profiles p on p.id = d.user_id;
end $$;

revoke execute on function public.sub_on(public.subscriptions), public.plan_for(uuid), public.plan_limit(text, text), public.month_start(), public.can_share(uuid), public.credits_for(uuid), public.match_before_insert(), public.return_session(uuid), public.use_scan(uuid, uuid), public.match_check_group(), public.share_gate(), public.claim_plan_mails() from public, anon, authenticated;
grant execute on function public.credits_for(uuid), public.use_scan(uuid, uuid), public.claim_plan_mails() to service_role;
