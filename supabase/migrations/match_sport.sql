-- Which sport a match is: football or rugby union.
alter table public.matches add column if not exists sport text not null default 'football' check (sport in ('football','rugby'));
