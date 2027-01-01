-- Every new account starts with the sample logs in Past matches. Applied 1 Jan 2027 (migration sample_logs).
-- sample_logs holds a fixed copy: { match: row of matches, events: rows of events }. Nobody can read it through the API.
create table if not exists public.sample_logs (ord smallint primary key, data jsonb not null);
alter table public.sample_logs enable row level security;
revoke all on public.sample_logs from anon, authenticated;

create or replace function public.give_sample_logs(uid uuid) returns integer language plpgsql security definer set search_path to '' as $$
declare s record; e jsonb; mid uuid; nid uuid; pd text; ev jsonb; n integer := 0;
begin
  for s in select data from public.sample_logs order by ord loop
    mid := gen_random_uuid(); pd := (s.data->'match'->'periods')::text; ev := '[]'::jsonb;
    for e in select x from jsonb_array_elements(s.data->'events') x loop
      nid := gen_random_uuid(); pd := replace(pd, e->>'id', nid::text);  -- the clock points at its own rows
      ev := ev || jsonb_build_array(e || jsonb_build_object('id', nid, 'match_id', mid, 'user_id', uid));
    end loop;
    -- A sample never costs a session: it is noted as one while it is added, so no limit applies, and taken off again.
    insert into public.plan_uses (ref, kind, user_id, pool) values (mid, 'match', uid, uid);
    insert into public.matches select (jsonb_populate_record(null::public.matches, (s.data->'match') || jsonb_build_object('id', mid, 'user_id', uid, 'periods', pd::jsonb, 'group_id', null, 'group_ids', '[]'::jsonb))).*;
    insert into public.events select * from jsonb_populate_recordset(null::public.events, ev);
    delete from public.plan_uses where ref = mid and kind = 'match';
    n := n + 1;
  end loop;
  return n;
end $$;
revoke execute on function public.give_sample_logs(uuid) from public, anon, authenticated;

create or replace function public.sample_logs_signup() returns trigger language plpgsql security definer set search_path to '' as $$
begin
  begin perform public.give_sample_logs(new.id);
  exception when others then raise warning 'sample logs: %', sqlerrm;  -- a sample must never stop a sign-up
  end;
  return new;
end $$;
revoke execute on function public.sample_logs_signup() from public, anon, authenticated;
drop trigger if exists sample_logs_signup on auth.users;
create trigger sample_logs_signup after insert on auth.users for each row execute function public.sample_logs_signup();
-- Filled once from the three logs on the classenjulian24 account (26 and 27 December 2026); to change the samples, update sample_logs.

-- Migration sample_label: marks the sample logs, so Past matches can label them.
alter table public.matches add column if not exists sample boolean not null default false;
update public.sample_logs set data = jsonb_set(data, '{match,sample}', 'true');
