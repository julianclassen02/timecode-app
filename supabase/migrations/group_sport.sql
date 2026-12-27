-- Applied 27 Dec 2026 as migration group_sport: groups.sport, create_group with a sport, sport in my_groups / my_invites / link_preview / group_matches / shared_with_me,
-- and match_check_group only lets a log into a group of its own sport.
alter table public.groups add column if not exists sport text not null default 'football' check (sport in ('football','rugby'));
