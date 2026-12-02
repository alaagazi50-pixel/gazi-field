-- GAZI FIELD: complete database setup (schema + demo starter data).
-- Supabase → SQL Editor → New query → paste this whole file → Run. Safe to run again.

-- GAZI FIELD database schema (Supabase / Postgres).
-- Run once in Supabase: SQL Editor → New query → paste this file → Run.
-- Safe to re-run: it drops and recreates policies and functions, never data.

-- ---------------------------------------------------------------------------
-- Tables
-- ---------------------------------------------------------------------------
create table if not exists public.project (
  id int primary key default 1 check (id = 1),
  name text not null default '60 Farms Project',
  country text not null default 'Angola'
);
insert into public.project (id) values (1) on conflict do nothing;

create table if not exists public.teams (
  id text primary key,                         -- 'A', 'B', …
  name text not null,
  today_farm_id text
);

create table if not exists public.profiles (
  id uuid primary key references auth.users (id) on delete cascade,
  username text unique not null,
  full_name text not null,
  role text not null check (role in ('worker', 'manager', 'client')),
  team_id text references public.teams (id) on delete set null,
  lang text not null default 'en' check (lang in ('en', 'pt', 'ar')),
  active boolean not null default true,
  created_at timestamptz not null default now()
);

create table if not exists public.farms (
  id text primary key,                         -- 'HM16'
  region text not null,
  lat double precision,
  lng double precision,
  team_id text references public.teams (id) on delete set null,
  stages jsonb not null default '{"room":0,"main_lines":0,"drip":0,"sprinklers":0,"electrical":0,"generator":0,"testing":0}',
  boq jsonb not null default '[]',
  drawing_photo_id uuid,
  updated_at timestamptz not null default now()
);
alter table public.teams drop constraint if exists teams_today_farm_fk;
alter table public.teams add constraint teams_today_farm_fk foreign key (today_farm_id) references public.farms (id) on delete set null;

create table if not exists public.photos (
  id uuid primary key,                         -- generated on the phone so offline retries are idempotent
  farm_id text not null references public.farms (id) on delete cascade,
  stage text,
  progress int check (progress between 0 and 100),
  kind text not null check (kind in ('progress', 'issue', 'drawing')),
  label text not null,
  path text not null,                          -- object path in the "photos" storage bucket
  taken_at timestamptz not null,
  user_id uuid references auth.users (id) on delete set null,
  team_id text,
  loc jsonb,
  approved boolean not null default false,
  created_at timestamptz not null default now()
);
create index if not exists photos_farm_idx on public.photos (farm_id);

create table if not exists public.issues (
  id uuid primary key default gen_random_uuid(),
  farm_id text not null references public.farms (id) on delete cascade,
  stage text,
  category text not null check (category in ('access', 'material', 'equipment', 'technical', 'client', 'other')),
  note text not null default '',
  lang text not null default 'en',
  photo_id uuid references public.photos (id) on delete set null,
  reported_by uuid references auth.users (id) on delete set null,
  team_id text,
  at timestamptz not null default now(),
  status text not null default 'open' check (status in ('open', 'resolved')),
  resolved_at timestamptz
);

create table if not exists public.reports (
  id uuid primary key,                         -- generated on the phone
  farm_id text not null references public.farms (id) on delete cascade,
  team_id text,
  user_id uuid references auth.users (id) on delete set null,
  date date not null,
  submitted_at timestamptz not null,
  received_at timestamptz not null default now(),
  items jsonb not null,
  issue_id uuid references public.issues (id) on delete set null,
  location jsonb,
  connectivity jsonb,
  unique (farm_id, date)
);
create index if not exists reports_date_idx on public.reports (date);

create table if not exists public.follow_ups (
  team_id text not null references public.teams (id) on delete cascade,
  date date not null,
  at timestamptz not null default now(),
  by uuid references auth.users (id) on delete set null,
  primary key (team_id, date)
);

-- ---------------------------------------------------------------------------
-- Who is calling? (security definer so policies can use them without recursion)
-- ---------------------------------------------------------------------------
create or replace function public.my_role() returns text
language sql stable security definer set search_path = public as $$
  select role from public.profiles where id = auth.uid() and active
$$;

create or replace function public.my_team() returns text
language sql stable security definer set search_path = public as $$
  select team_id from public.profiles where id = auth.uid() and active
$$;

-- ---------------------------------------------------------------------------
-- Row level security
--   manager: everything
--   worker:  own team's farms, reports, issues, photos; submits only through submit_report()
--   client:  project, farms (progress) and approved photos only
-- ---------------------------------------------------------------------------
alter table public.project enable row level security;
alter table public.teams enable row level security;
alter table public.profiles enable row level security;
alter table public.farms enable row level security;
alter table public.photos enable row level security;
alter table public.issues enable row level security;
alter table public.reports enable row level security;
alter table public.follow_ups enable row level security;

do $$ declare r record; begin
  for r in select policyname, tablename from pg_policies where schemaname = 'public'
    and tablename in ('project','teams','profiles','farms','photos','issues','reports','follow_ups') loop
    execute format('drop policy %I on public.%I', r.policyname, r.tablename);
  end loop;
end $$;

-- project
create policy project_read on public.project for select to authenticated using ((select public.my_role()) is not null);
create policy project_mgr on public.project for update to authenticated using ((select public.my_role()) = 'manager');

-- teams
create policy teams_read on public.teams for select to authenticated
  using ((select public.my_role()) = 'manager' or id = (select public.my_team()));
create policy teams_mgr on public.teams for all to authenticated
  using ((select public.my_role()) = 'manager') with check ((select public.my_role()) = 'manager');

-- profiles
create policy profiles_read on public.profiles for select to authenticated
  using (id = auth.uid()
      or (select public.my_role()) = 'manager'
      or ((select public.my_role()) = 'worker' and team_id = (select public.my_team())));
create policy profiles_mgr on public.profiles for update to authenticated
  using ((select public.my_role()) = 'manager') with check ((select public.my_role()) = 'manager');

-- farms
create policy farms_read on public.farms for select to authenticated
  using ((select public.my_role()) in ('manager', 'client')
      or ((select public.my_role()) = 'worker' and team_id = (select public.my_team())));
create policy farms_mgr on public.farms for all to authenticated
  using ((select public.my_role()) = 'manager') with check ((select public.my_role()) = 'manager');

-- photos
create policy photos_read on public.photos for select to authenticated
  using ((select public.my_role()) = 'manager'
      or ((select public.my_role()) = 'worker' and farm_id in (select id from public.farms where team_id = (select public.my_team())))
      or ((select public.my_role()) = 'client' and approved));
create policy photos_insert on public.photos for insert to authenticated
  with check ((select public.my_role()) = 'manager'
      or ((select public.my_role()) = 'worker' and user_id = auth.uid() and approved = false
          and farm_id in (select id from public.farms where team_id = (select public.my_team()))));
create policy photos_mgr on public.photos for update to authenticated
  using ((select public.my_role()) = 'manager') with check ((select public.my_role()) = 'manager');
create policy photos_mgr_del on public.photos for delete to authenticated using ((select public.my_role()) = 'manager');

-- issues
create policy issues_read on public.issues for select to authenticated
  using ((select public.my_role()) = 'manager'
      or ((select public.my_role()) = 'worker' and team_id = (select public.my_team())));
create policy issues_mgr on public.issues for update to authenticated
  using ((select public.my_role()) = 'manager') with check ((select public.my_role()) = 'manager');

-- reports
create policy reports_read on public.reports for select to authenticated
  using ((select public.my_role()) = 'manager'
      or ((select public.my_role()) = 'worker' and team_id = (select public.my_team())));

-- follow-ups
create policy follow_ups_mgr on public.follow_ups for all to authenticated
  using ((select public.my_role()) = 'manager') with check ((select public.my_role()) = 'manager');

-- (submit_report is defined further down, in the v0.4 section)
revoke all on function public.my_role from public, anon;
revoke all on function public.my_team from public, anon;
grant execute on function public.my_role to authenticated;
grant execute on function public.my_team to authenticated;

-- ---------------------------------------------------------------------------
-- Photo storage: private bucket, files stored as <farm_id>/<photo_id>.jpg
-- ---------------------------------------------------------------------------
insert into storage.buckets (id, name, public) values ('photos', 'photos', false) on conflict (id) do nothing;

drop policy if exists "gazi photos read" on storage.objects;
drop policy if exists "gazi photos upload" on storage.objects;
drop policy if exists "gazi photos manage" on storage.objects;

create policy "gazi photos read" on storage.objects for select to authenticated using (
  bucket_id = 'photos' and (
    (select public.my_role()) = 'manager'
    or ((select public.my_role()) = 'worker' and (storage.foldername(name))[1] in (select id from public.farms where team_id = (select public.my_team())))
    or ((select public.my_role()) = 'client' and exists (select 1 from public.photos p where p.path = name and p.approved))
  ));
create policy "gazi photos upload" on storage.objects for insert to authenticated with check (
  bucket_id = 'photos' and (
    (select public.my_role()) = 'manager'
    or ((select public.my_role()) = 'worker' and (storage.foldername(name))[1] in (select id from public.farms where team_id = (select public.my_team())))
  ));
create policy "gazi photos manage" on storage.objects for delete to authenticated using (
  bucket_id = 'photos' and (select public.my_role()) = 'manager');

-- ---------------------------------------------------------------------------
-- The very first login created in Authentication → Users becomes the manager automatically.
-- Everyone after that is created from the app's People page (admin-users function).
-- ---------------------------------------------------------------------------
create or replace function public.first_user_is_manager() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from public.profiles where role = 'manager') then
    insert into public.profiles (id, username, full_name, role, lang)
    values (new.id, lower(split_part(new.email, '@', 1)), split_part(new.email, '@', 1), 'manager', 'en')
    on conflict (id) do nothing;
  end if;
  return new;
end $$;
drop trigger if exists first_user_is_manager on auth.users;
create trigger first_user_is_manager after insert on auth.users
  for each row execute function public.first_user_is_manager();

-- ---------------------------------------------------------------------------

create table if not exists public.phone_connectivity (
  user_id uuid not null references auth.users (id) on delete cascade,
  t timestamptz not null,           -- when the phone tested its connection
  online boolean not null,          -- true = a real request to the internet succeeded
  src text,                         -- app | start | resume | event | sw-periodic …
  primary key (user_id, t)
);
create index if not exists phone_connectivity_t_idx on public.phone_connectivity (t);
alter table public.phone_connectivity enable row level security;

drop policy if exists phone_conn_insert on public.phone_connectivity;
drop policy if exists phone_conn_read on public.phone_connectivity;
drop policy if exists phone_conn_mgr_delete on public.phone_connectivity;
-- Each signed-in person can only add checks for themselves.
create policy phone_conn_insert on public.phone_connectivity for insert to authenticated
  with check (user_id = auth.uid() and (select public.my_role()) is not null);
-- Management sees everyone's; a person sees their own. Clients see nothing.
create policy phone_conn_read on public.phone_connectivity for select to authenticated
  using ((select public.my_role()) = 'manager' or user_id = auth.uid());
create policy phone_conn_mgr_delete on public.phone_connectivity for delete to authenticated
  using ((select public.my_role()) = 'manager');

-- One row per person with their checks since p_hours ago: [[epoch_ms, online], …].
-- Runs with the caller's rights, so the rules above still apply.
create or replace function public.phone_status(p_hours int default 24)
returns table (user_id uuid, samples jsonb, last_online timestamptz, last_seen timestamptz)
language sql stable as $$
  select c.user_id,
         jsonb_agg(jsonb_build_array((extract(epoch from c.t) * 1000)::bigint, c.online) order by c.t),
         max(c.t) filter (where c.online),
         max(c.t)
  from public.phone_connectivity c
  where c.t > now() - make_interval(hours => least(greatest(p_hours, 1), 24 * 7))
  group by c.user_id
$$;
revoke all on function public.phone_status from public, anon;
grant execute on function public.phone_status to authenticated;

-- Keep 30 days of checks.
delete from public.phone_connectivity where t < now() - interval '30 days';

-- ---------------------------------------------------------------------------
-- v0.4 (migration 003)
-- GAZI FIELD v0.4
--   * Supervisor role: everything a manager can do, plus team/worker analysis (in the app).
--   * Farm names next to the codes.
--   * Workers can report on any farm (not only their team's).
--   * Several problems per daily report.
--   * Push reminders (subscriptions + a log so nobody is reminded twice).
-- Supabase → SQL Editor → New query → paste → Run. Safe to run again.

-- ---------------------------------------------------------------------------
-- Roles
-- ---------------------------------------------------------------------------
alter table public.profiles drop constraint if exists profiles_role_check;
alter table public.profiles add constraint profiles_role_check
  check (role in ('worker', 'manager', 'supervisor', 'client'));

-- Access rules treat a supervisor exactly like a manager.
create or replace function public.my_role() returns text
language sql stable security definer set search_path = public as $$
  select case when role = 'supervisor' then 'manager' else role end
  from public.profiles where id = auth.uid() and active
$$;

-- ---------------------------------------------------------------------------
-- Farm names, problems linked to their report
-- ---------------------------------------------------------------------------
alter table public.farms add column if not exists name text;
alter table public.issues add column if not exists report_id uuid references public.reports (id) on delete cascade;
update public.issues i set report_id = r.id from public.reports r where r.issue_id = i.id and i.report_id is null;

-- ---------------------------------------------------------------------------
-- Workers may work on any farm: they can read every farm and its history,
-- and upload photos for any farm. Clients still see progress + approved photos only.
-- ---------------------------------------------------------------------------
drop policy if exists teams_read on public.teams;
create policy teams_read on public.teams for select to authenticated
  using ((select public.my_role()) in ('manager', 'worker'));

drop policy if exists profiles_read on public.profiles;
create policy profiles_read on public.profiles for select to authenticated
  using (id = auth.uid()
      or (select public.my_role()) = 'manager'
      or ((select public.my_role()) = 'worker' and role <> 'client'));

drop policy if exists farms_read on public.farms;
create policy farms_read on public.farms for select to authenticated
  using ((select public.my_role()) is not null);

drop policy if exists photos_read on public.photos;
create policy photos_read on public.photos for select to authenticated
  using ((select public.my_role()) in ('manager', 'worker')
      or ((select public.my_role()) = 'client' and approved));
drop policy if exists photos_insert on public.photos;
create policy photos_insert on public.photos for insert to authenticated
  with check ((select public.my_role()) = 'manager'
      or ((select public.my_role()) = 'worker' and user_id = auth.uid() and approved = false));

drop policy if exists issues_read on public.issues;
create policy issues_read on public.issues for select to authenticated
  using ((select public.my_role()) in ('manager', 'worker'));

drop policy if exists reports_read on public.reports;
create policy reports_read on public.reports for select to authenticated
  using ((select public.my_role()) in ('manager', 'worker'));

drop policy if exists "gazi photos read" on storage.objects;
drop policy if exists "gazi photos upload" on storage.objects;
create policy "gazi photos read" on storage.objects for select to authenticated using (
  bucket_id = 'photos' and (
    (select public.my_role()) in ('manager', 'worker')
    or ((select public.my_role()) = 'client' and exists (select 1 from public.photos p where p.path = name and p.approved))
  ));
create policy "gazi photos upload" on storage.objects for insert to authenticated with check (
  bucket_id = 'photos' and (select public.my_role()) in ('manager', 'worker'));

-- ---------------------------------------------------------------------------
-- submit_report: any farm, several problems (p_issues). p_issue still accepted
-- so reports queued on phones by older versions of the app still go through.
-- ---------------------------------------------------------------------------
drop function if exists public.submit_report(uuid, text, date, jsonb, jsonb, jsonb, jsonb, timestamptz);
drop function if exists public.submit_report(uuid, text, date, jsonb, jsonb, jsonb, timestamptz, jsonb, jsonb, text);
drop function if exists public.submit_report(uuid, text, date, jsonb, jsonb, jsonb, timestamptz, jsonb, jsonb);
create function public.submit_report(
  p_id uuid, p_farm text, p_date date, p_items jsonb,
  p_location jsonb, p_connectivity jsonb, p_submitted_at timestamptz,
  p_issue jsonb default null, p_issues jsonb default null
) returns uuid
language plpgsql security definer set search_path = public as $$
declare
  v_role text := public.my_role();
  v_team text := public.my_team();
  v_farm public.farms;
  v_stage text;
  v_item jsonb;
  v_prev int;
  v_next int;
  v_items jsonb := '[]';
  v_stages jsonb;
  v_issues jsonb;
  v_issue jsonb;
  v_issue_id uuid;
  v_first_issue uuid;
  v_at timestamptz := least(coalesce(p_submitted_at, now()), now());
begin
  if v_role is distinct from 'worker' then raise exception 'Only field workers can submit daily reports'; end if;
  if exists (select 1 from public.reports where id = p_id) then return p_id; end if;   -- retry of a report already received

  select * into v_farm from public.farms where id = p_farm for update;
  if not found then raise exception 'Unknown farm %', p_farm; end if;
  if exists (select 1 from public.reports where farm_id = p_farm and date = p_date) then
    raise exception 'ALREADY_SUBMITTED: % already has a report for %', p_farm, p_date;
  end if;

  v_stages := v_farm.stages;
  foreach v_stage in array array['room','main_lines','drip','sprinklers','electrical','generator','testing'] loop
    select x into v_item from jsonb_array_elements(p_items) x where x->>'stage' = v_stage limit 1;
    if v_item is null then raise exception 'Stage % was not reviewed', v_stage; end if;
    v_prev := coalesce((v_stages->>v_stage)::int, 0);
    if v_item->>'action' = 'updated' then
      v_next := (v_item->>'next')::int;
      if v_next is null or v_next < 0 or v_next > 100 then raise exception 'Invalid progress for %', v_stage; end if;
      if not exists (select 1 from public.photos where id = (v_item->>'photoId')::uuid and farm_id = p_farm and user_id = auth.uid()) then
        raise exception 'Photo missing for %', v_stage;
      end if;
      v_next := greatest(v_prev, v_next);                                 -- never move progress backwards
      v_stages := jsonb_set(v_stages, array[v_stage], to_jsonb(v_next));
      v_items := v_items || jsonb_build_object('stage', v_stage, 'prev', v_prev, 'next', v_next, 'action', 'updated', 'photoId', v_item->>'photoId');
    else
      v_items := v_items || jsonb_build_object('stage', v_stage, 'prev', v_prev, 'next', v_prev,
        'action', case when v_item->>'action' = 'confirmed' then 'confirmed' else 'no_change' end, 'photoId', null);
    end if;
  end loop;

  update public.farms set stages = v_stages, updated_at = now() where id = p_farm;
  insert into public.reports (id, farm_id, team_id, user_id, date, submitted_at, items, location, connectivity)
  values (p_id, p_farm, v_team, auth.uid(), p_date, v_at, v_items, p_location, p_connectivity);

  v_issues := coalesce(p_issues, case when p_issue is null then '[]'::jsonb else jsonb_build_array(p_issue) end);
  for v_issue in select * from jsonb_array_elements(v_issues) loop
    insert into public.issues (farm_id, stage, category, note, lang, photo_id, reported_by, team_id, at, report_id)
    values (p_farm, nullif(v_issue->>'stage', ''), v_issue->>'category', coalesce(v_issue->>'note', ''),
            coalesce(v_issue->>'lang', 'en'), nullif(v_issue->>'photoId', '')::uuid, auth.uid(), v_team, v_at, p_id)
    returning id into v_issue_id;
    v_first_issue := coalesce(v_first_issue, v_issue_id);
  end loop;
  update public.reports set issue_id = v_first_issue where id = p_id;
  return p_id;
end $$;
revoke all on function public.submit_report from public, anon;
grant execute on function public.submit_report to authenticated;

-- ---------------------------------------------------------------------------
-- Push reminders
-- ---------------------------------------------------------------------------
create table if not exists public.push_subscriptions (
  endpoint text primary key,
  user_id uuid not null references auth.users (id) on delete cascade,
  p256dh text not null,
  auth text not null,
  lang text not null default 'en',
  created_at timestamptz not null default now()
);
alter table public.push_subscriptions enable row level security;
drop policy if exists push_own_read on public.push_subscriptions;
drop policy if exists push_own_delete on public.push_subscriptions;
create policy push_own_read on public.push_subscriptions for select to authenticated using (user_id = auth.uid());
create policy push_own_delete on public.push_subscriptions for delete to authenticated using (user_id = auth.uid());

-- A phone's subscription belongs to whoever signed in on it last.
create or replace function public.save_push_subscription(p_endpoint text, p_p256dh text, p_auth text, p_lang text default 'en')
returns void language plpgsql security definer set search_path = public as $$
begin
  if public.my_role() is null then raise exception 'Not signed in'; end if;
  insert into public.push_subscriptions (endpoint, user_id, p256dh, auth, lang)
  values (p_endpoint, auth.uid(), p_p256dh, p_auth, coalesce(p_lang, 'en'))
  on conflict (endpoint) do update set user_id = excluded.user_id, p256dh = excluded.p256dh,
    auth = excluded.auth, lang = excluded.lang, created_at = now();
end $$;
revoke all on function public.save_push_subscription from public, anon;
grant execute on function public.save_push_subscription to authenticated;

create table if not exists public.reminders_sent (
  user_id uuid not null references auth.users (id) on delete cascade,
  date date not null,
  kind text not null,
  at timestamptz not null default now(),
  primary key (user_id, date, kind)
);
alter table public.reminders_sent enable row level security;
drop policy if exists reminders_mgr_read on public.reminders_sent;
create policy reminders_mgr_read on public.reminders_sent for select to authenticated
  using ((select public.my_role()) = 'manager');

-- ---------------------------------------------------------------------------
-- v0.5 (migration 004)
-- GAZI FIELD v0.5
--   * The project's real 9 stages (as in the PDAC progress tracking table).
--   * Farm details (system, area, crop, client, project no., map outline, stage dates) and cancelled farms.
--   * Urgent problems reported on their own, without a daily report.
-- Supabase → SQL Editor → New query → paste → Run. Safe to run again.

-- The stages, in order. submit_report() and the app use the same list.
create or replace function public.gazi_stages() returns text[]
language sql immutable as $$
  select array['concrete_floor','room_structure','excavation','room_irrigation','drip_sprinklers',
               'main_line','secondary_lines','electricity','commissioning']
$$;
grant execute on function public.gazi_stages to authenticated;

alter table public.farms alter column stages set default
  '{"concrete_floor":0,"room_structure":0,"excavation":0,"room_irrigation":0,"drip_sprinklers":0,"main_line":0,"secondary_lines":0,"electricity":0,"commissioning":0}';
alter table public.farms add column if not exists details jsonb not null default '{}';
alter table public.farms add column if not exists status text not null default 'active';
alter table public.farms drop constraint if exists farms_status_check;
alter table public.farms add constraint farms_status_check check (status in ('active', 'cancelled'));

alter table public.issues add column if not exists urgent boolean not null default false;

-- ---------------------------------------------------------------------------
-- submit_report: same as v0.4, over the 9 stages; cancelled farms refused.
-- ---------------------------------------------------------------------------
drop function if exists public.submit_report(uuid, text, date, jsonb, jsonb, jsonb, timestamptz, jsonb, jsonb, text);
drop function if exists public.submit_report(uuid, text, date, jsonb, jsonb, jsonb, timestamptz, jsonb, jsonb);
create function public.submit_report(
  p_id uuid, p_farm text, p_date date, p_items jsonb,
  p_location jsonb, p_connectivity jsonb, p_submitted_at timestamptz,
  p_issue jsonb default null, p_issues jsonb default null
) returns uuid
language plpgsql security definer set search_path = public as $$
declare
  v_role text := public.my_role();
  v_team text := public.my_team();
  v_farm public.farms;
  v_stage text;
  v_item jsonb;
  v_prev int;
  v_next int;
  v_items jsonb := '[]';
  v_stages jsonb;
  v_issues jsonb;
  v_issue jsonb;
  v_issue_id uuid;
  v_first_issue uuid;
  v_at timestamptz := least(coalesce(p_submitted_at, now()), now());
begin
  if v_role is distinct from 'worker' then raise exception 'Only field workers can submit daily reports'; end if;
  if exists (select 1 from public.reports where id = p_id) then return p_id; end if;   -- retry of a report already received

  select * into v_farm from public.farms where id = p_farm for update;
  if not found then raise exception 'Unknown farm %', p_farm; end if;
  if v_farm.status = 'cancelled' then raise exception 'Unknown farm %: cancelled', p_farm; end if;
  if exists (select 1 from public.reports where farm_id = p_farm and date = p_date) then
    raise exception 'ALREADY_SUBMITTED: % already has a report for %', p_farm, p_date;
  end if;

  v_stages := v_farm.stages;
  foreach v_stage in array public.gazi_stages() loop
    select x into v_item from jsonb_array_elements(p_items) x where x->>'stage' = v_stage limit 1;
    if v_item is null then raise exception 'Stage % was not reviewed', v_stage; end if;
    v_prev := coalesce((v_stages->>v_stage)::int, 0);
    if v_item->>'action' = 'updated' then
      v_next := (v_item->>'next')::int;
      if v_next is null or v_next < 0 or v_next > 100 then raise exception 'Invalid progress for %', v_stage; end if;
      if not exists (select 1 from public.photos where id = (v_item->>'photoId')::uuid and farm_id = p_farm and user_id = auth.uid()) then
        raise exception 'Photo missing for %', v_stage;
      end if;
      v_next := greatest(v_prev, v_next);                                 -- never move progress backwards
      v_stages := jsonb_set(v_stages, array[v_stage], to_jsonb(v_next));
      v_items := v_items || jsonb_build_object('stage', v_stage, 'prev', v_prev, 'next', v_next, 'action', 'updated', 'photoId', v_item->>'photoId');
    else
      v_items := v_items || jsonb_build_object('stage', v_stage, 'prev', v_prev, 'next', v_prev,
        'action', case when v_item->>'action' = 'confirmed' then 'confirmed' else 'no_change' end, 'photoId', null);
    end if;
  end loop;

  update public.farms set stages = v_stages, updated_at = now() where id = p_farm;
  insert into public.reports (id, farm_id, team_id, user_id, date, submitted_at, items, location, connectivity)
  values (p_id, p_farm, v_team, auth.uid(), p_date, v_at, v_items, p_location, p_connectivity);

  v_issues := coalesce(p_issues, case when p_issue is null then '[]'::jsonb else jsonb_build_array(p_issue) end);
  for v_issue in select * from jsonb_array_elements(v_issues) loop
    insert into public.issues (farm_id, stage, category, note, lang, photo_id, reported_by, team_id, at, report_id)
    values (p_farm, nullif(v_issue->>'stage', ''), v_issue->>'category', coalesce(v_issue->>'note', ''),
            coalesce(v_issue->>'lang', 'en'), nullif(v_issue->>'photoId', '')::uuid, auth.uid(), v_team, v_at, p_id)
    returning id into v_issue_id;
    v_first_issue := coalesce(v_first_issue, v_issue_id);
  end loop;
  update public.reports set issue_id = v_first_issue where id = p_id;
  return p_id;
end $$;
revoke all on function public.submit_report from public, anon;
grant execute on function public.submit_report to authenticated;

-- ---------------------------------------------------------------------------
-- report_issue: a problem reported straight away, without a daily report (urgent).
-- The id comes from the phone, so an upload retried after losing signal is not duplicated.
-- ---------------------------------------------------------------------------
drop function if exists public.report_issue(uuid, text, jsonb, timestamptz);
create function public.report_issue(p_id uuid, p_farm text, p_issue jsonb, p_at timestamptz default null)
returns uuid
language plpgsql security definer set search_path = public as $$
declare
  v_role text := public.my_role();
begin
  if v_role is null or v_role = 'client' then raise exception 'Not allowed to report problems'; end if;
  if exists (select 1 from public.issues where id = p_id) then return p_id; end if;
  if not exists (select 1 from public.farms where id = p_farm) then raise exception 'Unknown farm %', p_farm; end if;
  if nullif(p_issue->>'photoId', '') is not null
     and not exists (select 1 from public.photos where id = (p_issue->>'photoId')::uuid and user_id = auth.uid()) then
    raise exception 'Photo missing';
  end if;
  insert into public.issues (id, farm_id, stage, category, note, lang, photo_id, reported_by, team_id, at, urgent)
  values (p_id, p_farm, nullif(p_issue->>'stage', ''), p_issue->>'category', coalesce(p_issue->>'note', ''),
          coalesce(p_issue->>'lang', 'en'), nullif(p_issue->>'photoId', '')::uuid, auth.uid(), public.my_team(),
          least(coalesce(p_at, now()), now()), coalesce((p_issue->>'urgent')::boolean, true));
  return p_id;
end $$;
revoke all on function public.report_issue from public, anon;
grant execute on function public.report_issue to authenticated;

-- ---------------------------------------------------------------------------
-- The phone internet check was removed from the app: delete its data too.
-- ---------------------------------------------------------------------------
drop function if exists public.phone_status(int);
drop table if exists public.phone_connectivity;

-- ---------------------------------------------------------------------------
-- v0.5.3 (migration 005)
-- GAZI FIELD v0.5.3: managers can no longer see the people list or change accounts and teams.
-- Only supervisors manage people. Raid becomes a manager; Alaa becomes a supervisor (keeps control).
-- Supabase → SQL Editor → New query → paste → Run. Safe to run again.

-- The real role (my_role() treats supervisors as managers for everything else).
create or replace function public.my_real_role() returns text
language sql stable security definer set search_path = public as $$
  select role from public.profiles where id = auth.uid() and active
$$;
revoke all on function public.my_real_role from public, anon;
grant execute on function public.my_real_role to authenticated;

-- Accounts: only supervisors may change them.
drop policy if exists profiles_mgr on public.profiles;
create policy profiles_mgr on public.profiles for update to authenticated
  using ((select public.my_real_role()) = 'supervisor') with check ((select public.my_real_role()) = 'supervisor');

-- Teams: everyone who works sees them (reading stays as before); only supervisors create or change them.
drop policy if exists teams_mgr on public.teams;
create policy teams_mgr on public.teams for all to authenticated
  using ((select public.my_real_role()) = 'supervisor') with check ((select public.my_real_role()) = 'supervisor');

-- ---------------------------------------------------------------------------
-- v0.6.0 (migration 006)
-- GAZI FIELD v0.6.0 (migration 006): managers and supervisors can submit daily reports too
-- (same steps and photos as workers). They have no team, so they never show as 'not reported'.
-- Supabase → SQL Editor → New query → paste → Run. Safe to run again.
drop function if exists public.submit_report(uuid, text, date, jsonb, jsonb, jsonb, timestamptz, jsonb, jsonb, text);
drop function if exists public.submit_report(uuid, text, date, jsonb, jsonb, jsonb, timestamptz, jsonb, jsonb);
create function public.submit_report(
  p_id uuid, p_farm text, p_date date, p_items jsonb,
  p_location jsonb, p_connectivity jsonb, p_submitted_at timestamptz,
  p_issue jsonb default null, p_issues jsonb default null
) returns uuid
language plpgsql security definer set search_path = public as $$
declare
  v_role text := public.my_role();
  v_team text := public.my_team();
  v_farm public.farms;
  v_stage text;
  v_item jsonb;
  v_prev int;
  v_next int;
  v_items jsonb := '[]';
  v_stages jsonb;
  v_issues jsonb;
  v_issue jsonb;
  v_issue_id uuid;
  v_first_issue uuid;
  v_at timestamptz := least(coalesce(p_submitted_at, now()), now());
begin
  -- my_role() reports supervisors as 'manager', so this lets workers, managers and supervisors report.
  if v_role is null or v_role not in ('worker', 'manager') then raise exception 'Not allowed to submit daily reports'; end if;
  if exists (select 1 from public.reports where id = p_id) then return p_id; end if;   -- retry of a report already received

  select * into v_farm from public.farms where id = p_farm for update;
  if not found then raise exception 'Unknown farm %', p_farm; end if;
  if v_farm.status = 'cancelled' then raise exception 'Unknown farm %: cancelled', p_farm; end if;
  if exists (select 1 from public.reports where farm_id = p_farm and date = p_date) then
    raise exception 'ALREADY_SUBMITTED: % already has a report for %', p_farm, p_date;
  end if;

  v_stages := v_farm.stages;
  foreach v_stage in array public.gazi_stages() loop
    select x into v_item from jsonb_array_elements(p_items) x where x->>'stage' = v_stage limit 1;
    if v_item is null then raise exception 'Stage % was not reviewed', v_stage; end if;
    v_prev := coalesce((v_stages->>v_stage)::int, 0);
    if v_item->>'action' = 'updated' then
      v_next := (v_item->>'next')::int;
      if v_next is null or v_next < 0 or v_next > 100 then raise exception 'Invalid progress for %', v_stage; end if;
      if not exists (select 1 from public.photos where id = (v_item->>'photoId')::uuid and farm_id = p_farm and user_id = auth.uid()) then
        raise exception 'Photo missing for %', v_stage;
      end if;
      v_next := greatest(v_prev, v_next);                                 -- never move progress backwards
      v_stages := jsonb_set(v_stages, array[v_stage], to_jsonb(v_next));
      v_items := v_items || jsonb_build_object('stage', v_stage, 'prev', v_prev, 'next', v_next, 'action', 'updated', 'photoId', v_item->>'photoId');
    else
      v_items := v_items || jsonb_build_object('stage', v_stage, 'prev', v_prev, 'next', v_prev,
        'action', case when v_item->>'action' = 'confirmed' then 'confirmed' else 'no_change' end, 'photoId', null);
    end if;
  end loop;

  update public.farms set stages = v_stages, updated_at = now() where id = p_farm;
  insert into public.reports (id, farm_id, team_id, user_id, date, submitted_at, items, location, connectivity)
  values (p_id, p_farm, v_team, auth.uid(), p_date, v_at, v_items, p_location, p_connectivity);

  v_issues := coalesce(p_issues, case when p_issue is null then '[]'::jsonb else jsonb_build_array(p_issue) end);
  for v_issue in select * from jsonb_array_elements(v_issues) loop
    insert into public.issues (farm_id, stage, category, note, lang, photo_id, reported_by, team_id, at, report_id)
    values (p_farm, nullif(v_issue->>'stage', ''), v_issue->>'category', coalesce(v_issue->>'note', ''),
            coalesce(v_issue->>'lang', 'en'), nullif(v_issue->>'photoId', '')::uuid, auth.uid(), v_team, v_at, p_id)
    returning id into v_issue_id;
    v_first_issue := coalesce(v_first_issue, v_issue_id);
  end loop;
  update public.reports set issue_id = v_first_issue where id = p_id;
  return p_id;
end $$;
revoke all on function public.submit_report from public, anon;
grant execute on function public.submit_report to authenticated;

-- ---------------------------------------------------------------------------
-- v0.6.1 (migration 007)
-- GAZI FIELD v0.6.1 (migration 007): workers can add videos to a daily report or an urgent problem.
-- Videos live in the same "photos" storage as pictures, marked kind = 'video', linked to their report or problem.
-- Supabase → SQL Editor → New query → paste → Run. Safe to run again.
alter table public.photos drop constraint if exists photos_kind_check;
alter table public.photos add constraint photos_kind_check check (kind in ('progress', 'issue', 'drawing', 'video'));
alter table public.photos add column if not exists report_id uuid;
alter table public.photos add column if not exists issue_id uuid;
create index if not exists photos_report_idx on public.photos (report_id);
create index if not exists photos_issue_idx on public.photos (issue_id);

-- ---------------------------------------------------------------------------
-- v0.6.2 (migration 008)
-- GAZI FIELD v0.6.2 (migration 008): general reports, not about one farm (text + optional photo / videos).
-- Workers, managers and supervisors write them; managers and supervisors see all of them and mark them handled.
-- Supabase → SQL Editor → New query → paste → Run. Safe to run again. Run migration 007 first.
create table if not exists public.general_reports (
  id uuid primary key,                         -- generated on the phone, so a retried upload is not duplicated
  user_id uuid references auth.users (id) on delete set null default auth.uid(),
  team_id text,
  at timestamptz not null default now(),
  note text not null check (length(trim(note)) > 0),
  lang text not null default 'en',
  photo_id uuid references public.photos (id) on delete set null,
  status text not null default 'open' check (status in ('open', 'resolved')),
  resolved_at timestamptz,
  created_at timestamptz not null default now()
);
create index if not exists general_reports_at_idx on public.general_reports (at);
alter table public.general_reports enable row level security;
drop policy if exists general_read on public.general_reports;
create policy general_read on public.general_reports for select to authenticated
  using ((select public.my_role()) = 'manager' or user_id = auth.uid());
drop policy if exists general_insert on public.general_reports;
create policy general_insert on public.general_reports for insert to authenticated
  with check ((select public.my_role()) in ('worker', 'manager') and user_id = auth.uid());
drop policy if exists general_mgr on public.general_reports;
create policy general_mgr on public.general_reports for update to authenticated
  using ((select public.my_role()) = 'manager') with check ((select public.my_role()) = 'manager');
grant select, insert, update on public.general_reports to authenticated;

-- Photos and videos of a general report have no farm.
alter table public.photos alter column farm_id drop not null;
alter table public.photos add column if not exists general_id uuid;

-- ---------------------------------------------------------------------------
-- v0.6.9 (migration 009)
-- GAZI FIELD v0.6.9 (migration 009): team leaders report irrigation materials delivery in the daily report.
-- submit_report gets p_materials ('partial' | 'delivered'); the farm keeps it in details.materials, the report in reports.materials.
-- Supabase → SQL Editor → New query → paste → Run. Safe to run again. Run BEFORE publishing app v0.6.9.
alter table public.reports add column if not exists materials text;
drop function if exists public.submit_report(uuid, text, date, jsonb, jsonb, jsonb, timestamptz, jsonb, jsonb, text);
drop function if exists public.submit_report(uuid, text, date, jsonb, jsonb, jsonb, timestamptz, jsonb, jsonb);
create function public.submit_report(
  p_id uuid, p_farm text, p_date date, p_items jsonb,
  p_location jsonb, p_connectivity jsonb, p_submitted_at timestamptz,
  p_issue jsonb default null, p_issues jsonb default null, p_materials text default null
) returns uuid
language plpgsql security definer set search_path = public as $$
declare
  v_role text := public.my_role();
  v_team text := public.my_team();
  v_farm public.farms;
  v_stage text;
  v_item jsonb;
  v_prev int;
  v_next int;
  v_items jsonb := '[]';
  v_stages jsonb;
  v_issues jsonb;
  v_issue jsonb;
  v_issue_id uuid;
  v_first_issue uuid;
  v_at timestamptz := least(coalesce(p_submitted_at, now()), now());
  v_mat text;
begin
  -- my_role() reports supervisors as 'manager', so this lets workers, managers and supervisors report.
  if v_role is null or v_role not in ('worker', 'manager') then raise exception 'Not allowed to submit daily reports'; end if;
  if exists (select 1 from public.reports where id = p_id) then return p_id; end if;   -- retry of a report already received

  select * into v_farm from public.farms where id = p_farm for update;
  if not found then raise exception 'Unknown farm %', p_farm; end if;
  if v_farm.status = 'cancelled' then raise exception 'Unknown farm %: cancelled', p_farm; end if;
  if exists (select 1 from public.reports where farm_id = p_farm and date = p_date) then
    raise exception 'ALREADY_SUBMITTED: % already has a report for %', p_farm, p_date;
  end if;

  v_stages := v_farm.stages;
  foreach v_stage in array public.gazi_stages() loop
    select x into v_item from jsonb_array_elements(p_items) x where x->>'stage' = v_stage limit 1;
    if v_item is null then raise exception 'Stage % was not reviewed', v_stage; end if;
    v_prev := coalesce((v_stages->>v_stage)::int, 0);
    if v_item->>'action' = 'updated' then
      v_next := (v_item->>'next')::int;
      if v_next is null or v_next < 0 or v_next > 100 then raise exception 'Invalid progress for %', v_stage; end if;
      if not exists (select 1 from public.photos where id = (v_item->>'photoId')::uuid and farm_id = p_farm and user_id = auth.uid()) then
        raise exception 'Photo missing for %', v_stage;
      end if;
      v_next := greatest(v_prev, v_next);                                 -- never move progress backwards
      v_stages := jsonb_set(v_stages, array[v_stage], to_jsonb(v_next));
      v_items := v_items || jsonb_build_object('stage', v_stage, 'prev', v_prev, 'next', v_next, 'action', 'updated', 'photoId', v_item->>'photoId');
    else
      v_items := v_items || jsonb_build_object('stage', v_stage, 'prev', v_prev, 'next', v_prev,
        'action', case when v_item->>'action' = 'confirmed' then 'confirmed' else 'no_change' end, 'photoId', null);
    end if;
  end loop;

  update public.farms set stages = v_stages, updated_at = now() where id = p_farm;
  -- Irrigation materials: only forward (none -> partial -> delivered); remembered on the farm and on the report.
  if p_materials is not null and p_materials not in ('partial', 'delivered') then raise exception 'Invalid materials status %', p_materials; end if;
  v_mat := coalesce(v_farm.details->'materials'->>'status', 'none');
  if p_materials = 'delivered' and v_mat <> 'delivered' or p_materials = 'partial' and v_mat = 'none' then
    update public.farms set details = coalesce(details, '{}'::jsonb) || jsonb_build_object('materials',
      jsonb_build_object('status', p_materials, 'date', p_date, 'by', auth.uid(), 'at', now(), 'report_id', p_id)) where id = p_farm;
  else
    p_materials := null;   -- nothing new: keep the report clean
  end if;

  insert into public.reports (id, farm_id, team_id, user_id, date, submitted_at, items, location, connectivity, materials)
  values (p_id, p_farm, v_team, auth.uid(), p_date, v_at, v_items, p_location, p_connectivity, p_materials);

  v_issues := coalesce(p_issues, case when p_issue is null then '[]'::jsonb else jsonb_build_array(p_issue) end);
  for v_issue in select * from jsonb_array_elements(v_issues) loop
    insert into public.issues (farm_id, stage, category, note, lang, photo_id, reported_by, team_id, at, report_id)
    values (p_farm, nullif(v_issue->>'stage', ''), v_issue->>'category', coalesce(v_issue->>'note', ''),
            coalesce(v_issue->>'lang', 'en'), nullif(v_issue->>'photoId', '')::uuid, auth.uid(), v_team, v_at, p_id)
    returning id into v_issue_id;
    v_first_issue := coalesce(v_first_issue, v_issue_id);
  end loop;
  update public.reports set issue_id = v_first_issue where id = p_id;
  return p_id;
end $$;
revoke all on function public.submit_report from public, anon;
grant execute on function public.submit_report to authenticated;

-- GAZI FIELD v0.8.0 (migration 010): Farm Handover.
-- One shared draft per farm, media per checklist section, read-only once submitted. Only high management may edit the report,
-- approve it and publish it; until then the client sees nothing. What is published is a frozen copy.
-- Clients never read these tables: they go through handover_portal(), which leaves out drafts, internal notes and names.
-- Supabase → SQL Editor → New query → paste → Run. Safe to run again.

-- Rules management can change without touching the app.
create table if not exists public.handover_policy (
  id int primary key default 1 check (id = 1),
  min_photos int not null default 1,          -- per applicable system
  min_videos int not null default 1,
  full_needs_all_yes boolean not null default true,   -- a No / not tested blocks "Fully handed over"
  full_allows_na boolean not null default true,       -- an explained N/A does not block it
  full_needs_date boolean not null default true,      -- an approval date before "Fully handed over"
  project_nos jsonb not null default '{}'              -- {"<region>": "<project number>"}, filled in by the office
);
insert into public.handover_policy (id) values (1) on conflict (id) do nothing;

create table if not exists public.handovers (
  id uuid primary key,
  farm_id text not null references public.farms (id) on delete restrict,
  version int not null default 1,
  status text not null default 'draft' check (status in ('draft', 'submitted', 'full', 'partial', 'reservations', 'blocked')),
  details jsonb not null default '{}',        -- project no, beneficiary, date…
  answers jsonb not null default '{}',        -- {"3.1": {"v": "yes|no|na|nt", "at": ms, "by": uuid}}
  notes jsonb not null default '{}',          -- {"<id>": {"ref", "text", "lang", "audio", "en", "ok", "at", "by"}}
  review jsonb not null default '{}',         -- names, date, English texts written by the office
  created_by uuid references auth.users (id) on delete set null default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  submitted_by uuid references auth.users (id) on delete set null,
  submitted_at timestamptz,
  published jsonb,                            -- the frozen copy the client sees; null = not published
  published_at timestamptz,
  published_by uuid references auth.users (id) on delete set null,
  log jsonb not null default '[]',            -- who edited / published / withdrew, and when
  unique (farm_id, version)
);
create unique index if not exists handovers_one_draft on public.handovers (farm_id) where status = 'draft';

create table if not exists public.handover_media (
  id uuid primary key,
  handover_id uuid not null references public.handovers (id) on delete cascade,
  section text not null,                      -- '3'…'11', or 'general'
  kind text not null check (kind in ('photo', 'video', 'audio')),
  path text not null,
  user_id uuid references auth.users (id) on delete set null default auth.uid(),
  taken_at timestamptz not null default now(),
  created_at timestamptz not null default now()
);
create index if not exists handover_media_idx on public.handover_media (handover_id);

-- Who may edit, approve and publish: high management (supervisor accounts) only. Managers and workers may not.
create or replace function public.handover_can_approve() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(public.my_real_role() = 'supervisor', false)
$$;

alter table public.handover_policy enable row level security;
alter table public.handovers enable row level security;
alter table public.handover_media enable row level security;
drop policy if exists hp_read on public.handover_policy;
create policy hp_read on public.handover_policy for select to authenticated using ((select public.my_role()) in ('manager', 'worker'));
drop policy if exists ho_read on public.handovers;
create policy ho_read on public.handovers for select to authenticated using ((select public.my_role()) in ('manager', 'worker'));
drop policy if exists hm_read on public.handover_media;
create policy hm_read on public.handover_media for select to authenticated using ((select public.my_role()) in ('manager', 'worker'));
-- Media can only be added to, or removed from, a draft. The file must be in that farm's folder.
drop policy if exists hm_insert on public.handover_media;
create policy hm_insert on public.handover_media for insert to authenticated with check (
  (select public.my_role()) in ('manager', 'worker') and user_id = auth.uid()
  and exists (select 1 from public.handovers h where h.id = handover_id and path like h.farm_id || '/ho-%'
    and (h.status = 'draft' or (h.published is null and (select public.handover_can_approve())))));
drop policy if exists hm_delete on public.handover_media;
create policy hm_delete on public.handover_media for delete to authenticated using (
  (user_id = auth.uid() or (select public.my_role()) = 'manager')
  and exists (select 1 from public.handovers h where h.id = handover_id and h.status = 'draft'));
revoke all on public.handovers, public.handover_media, public.handover_policy from anon, authenticated;
grant select on public.handovers, public.handover_policy to authenticated;
grant select, insert, delete on public.handover_media to authenticated;

create or replace function public.handover_items() returns text[] language sql immutable as $$
  select array_agg(s || '.' || i order by s, i) from (values (3,4),(4,9),(5,10),(6,7),(7,7),(8,5),(9,3),(10,4),(11,12)) v(s, n), generate_series(1, n) i
$$;

-- Open the farm's shared draft (or start one). After a submission only an approver may start a corrected version.
create or replace function public.handover_open(p_id uuid, p_farm text) returns public.handovers
language plpgsql security definer set search_path = public as $$
declare v public.handovers; v_last public.handovers; v_role text := public.my_role();
begin
  if v_role is null or v_role not in ('worker', 'manager') then raise exception 'Not allowed'; end if;
  perform 1 from public.farms where id = p_farm and status <> 'cancelled' for update;
  if not found then raise exception 'Unknown farm %', p_farm; end if;
  select * into v from public.handovers where farm_id = p_farm and status = 'draft';
  if found then return v; end if;
  select * into v_last from public.handovers where farm_id = p_farm order by version desc limit 1;
  if found and not public.handover_can_approve() then raise exception 'ALREADY_SUBMITTED: %', p_farm; end if;
  insert into public.handovers (id, farm_id, version, details, answers, notes)
  values (p_id, p_farm, coalesce(v_last.version, 0) + 1, coalesce(v_last.details, (select jsonb_build_object('project_no', p.project_nos->>f.region)
    from public.handover_policy p, public.farms f where p.id = 1 and f.id = p_farm and p.project_nos ? f.region), '{}'), coalesce(v_last.answers, '{}'), coalesce(v_last.notes, '{}'))
  returning * into v;
  -- an amended version starts with the same evidence (new rows pointing at the same files)
  insert into public.handover_media (id, handover_id, section, kind, path, user_id, taken_at)
  select gen_random_uuid(), v.id, section, kind, path, user_id, taken_at from public.handover_media where handover_id = v_last.id and kind <> 'audio';
  return v;
end $$;

-- Merge one phone's changes into the shared draft: per answer and per note, the newest change wins.
create or replace function public.handover_save(p_id uuid, p_details jsonb, p_answers jsonb, p_notes jsonb) returns public.handovers
language plpgsql security definer set search_path = public as $$
declare v public.handovers; k text; x jsonb; now_ms bigint := (extract(epoch from now()) * 1000)::bigint;
begin
  if public.my_role() is null or public.my_role() not in ('worker', 'manager') then raise exception 'Not allowed'; end if;
  select * into v from public.handovers where id = p_id for update;
  if not found then raise exception 'Unknown handover'; end if;
  if v.status <> 'draft' then raise exception 'READ_ONLY: already submitted'; end if;
  for k, x in select * from jsonb_each(coalesce(p_answers, '{}')) loop
    if not k = any (public.handover_items()) then raise exception 'Unknown check %', k; end if;
    if x->>'v' is null or x->>'v' not in ('yes', 'no', 'na', 'nt') then raise exception 'Invalid answer for %', k; end if;
    if coalesce((v.answers->k->>'at')::bigint, 0) < (x->>'at')::bigint then
      v.answers := v.answers || jsonb_build_object(k, jsonb_build_object('v', x->>'v', 'at', least((x->>'at')::bigint, now_ms), 'by', auth.uid()));
    end if;
  end loop;
  for k, x in select * from jsonb_each(coalesce(p_notes, '{}')) loop
    if coalesce((v.notes->k->>'at')::bigint, 0) < (x->>'at')::bigint then
      v.notes := v.notes || jsonb_build_object(k, x || jsonb_build_object('by', coalesce(v.notes->k->'by', to_jsonb(auth.uid()::text)), 'at', least((x->>'at')::bigint, now_ms)));
    end if;
  end loop;
  update public.handovers set answers = v.answers, notes = v.notes, details = details || coalesce(p_details, '{}'), updated_at = now()
  where id = p_id returning * into v;
  return v;
end $$;

-- What still stops submission: {"3.1": "answer", "3.2": "explain", "s3": "photo", "s3v": "video"}. Empty = ready.
create or replace function public.handover_missing(p_id uuid) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare h public.handovers; pol public.handover_policy; k text; a text; s text; m jsonb := '{}';
begin
  if public.my_role() is null or public.my_role() not in ('worker', 'manager') then raise exception 'Not allowed'; end if;
  select * into h from public.handovers where id = p_id;
  select * into pol from public.handover_policy where id = 1;
  foreach k in array public.handover_items() loop
    a := h.answers->k->>'v';
    if a is null then m := m || jsonb_build_object(k, 'answer');
    elsif a <> 'yes' and not exists (select 1 from jsonb_each(h.notes) n where n.value->>'ref' = k and public.handover_note_ok(p_id, n.value))
      then m := m || jsonb_build_object(k, 'explain'); end if;
  end loop;
  for s in select generate_series(3, 11)::text loop
    -- a system where every check is N/A needs no photos or videos
    continue when not exists (select 1 from unnest(public.handover_items()) i where split_part(i, '.', 1) = s and coalesce(h.answers->i->>'v', '') <> 'na');
    if (select count(*) from public.handover_media where handover_id = p_id and section = s and kind = 'photo') < pol.min_photos
       and not exists (select 1 from jsonb_each(h.notes) n where n.value->>'ref' = 'p' || s and public.handover_note_ok(p_id, n.value))
      then m := m || jsonb_build_object('p' || s, 'photo'); end if;
    if (select count(*) from public.handover_media where handover_id = p_id and section = s and kind = 'video') < pol.min_videos
       and not exists (select 1 from jsonb_each(h.notes) n where n.value->>'ref' = 'v' || s and public.handover_note_ok(p_id, n.value))
      then m := m || jsonb_build_object('v' || s, 'video'); end if;
  end loop;
  if coalesce(h.details->>'date', '') = '' then m := m || '{"details": "date"}'; end if;
  return m;
end $$;
create or replace function public.handover_note_ok(p_id uuid, n jsonb) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((n->>'removed')::boolean, false) = false and (length(trim(coalesce(n->>'text', ''))) > 0
      or exists (select 1 from public.handover_media where handover_id = p_id and kind = 'audio' and id::text = n->>'audio'))
$$;

create or replace function public.handover_submit(p_id uuid) returns public.handovers
language plpgsql security definer set search_path = public as $$
declare v public.handovers; m jsonb;
begin
  if public.my_role() is null or public.my_role() not in ('worker', 'manager') then raise exception 'Not allowed'; end if;
  select * into v from public.handovers where id = p_id for update;
  if not found then raise exception 'Unknown handover'; end if;
  if v.status <> 'draft' then return v; end if;            -- a retry of a submission already received
  m := public.handover_missing(p_id);
  if m <> '{}'::jsonb then raise exception 'INCOMPLETE: %', m; end if;
  update public.handovers set status = 'submitted', submitted_at = now(), submitted_by = auth.uid(), updated_at = now(),
    details = details || (select jsonb_build_object('farm_name', name, 'region', region) from public.farms where id = v.farm_id)
  where id = p_id returning * into v;
  return v;
end $$;

-- The answers as the approver corrected them. The worker's own answers stay untouched in "answers".
create or replace function public.handover_effective(h public.handovers) returns jsonb language sql immutable as $$
  select h.answers || coalesce((select jsonb_object_agg(e.key, jsonb_build_object('v', e.value->>'v')) from jsonb_each(coalesce(h.review->'answers', '{}')) e), '{}')
$$;

-- The English texts of the report: the approver's wording, or the worker's own approved English, plus reasons added by the approver.
-- An English text emptied by the approver is left out.
create or replace function public.handover_english(h public.handovers) returns jsonb language sql immutable as $$
  select coalesce(jsonb_object_agg(x.k, jsonb_build_object('ref', x.ref, 'ok', true, 'en', x.en)), '{}') from (
    select n.key k, n.value->>'ref' ref, trim(case when coalesce(h.review->'en', '{}') ? n.key then h.review->'en'->>n.key
        when coalesce((n.value->>'ok')::boolean, false) then n.value->>'en' end) en
      from jsonb_each(h.notes) n where not coalesce((n.value->>'removed')::boolean, false)
    union all select 'reason-' || r.key, r.key, trim(r.value) from jsonb_each_text(coalesce(h.review->'reasons', '{}')) r) x
  where coalesce(x.en, '') <> ''
$$;
-- What is unfinished in the report as it stands: checks No / not tested, and systems without a photo or a video.
create or replace function public.handover_unfinished(h public.handovers) returns setof text language sql stable set search_path = public as $$
  select a.key from jsonb_each(public.handover_effective(h)) a where a.value->>'v' in ('no', 'nt')
  union all
  select left(k.kind, 1) || s from generate_series(3, 11) s, (values ('photo'), ('video')) k(kind), public.handover_policy p
  where p.id = 1 and exists (select 1 from unnest(public.handover_items()) i where split_part(i, '.', 1) = s::text and coalesce(public.handover_effective(h)->i->>'v', '') <> 'na')
    and (select count(*) from public.handover_media m where m.handover_id = h.id and m.section = s::text and m.kind = k.kind and not coalesce(h.review->'hide', '[]') ? m.id::text)
      < case k.kind when 'photo' then p.min_photos else p.min_videos end
$$;

-- Edit the report before approval: texts, details, corrected answers (each with a reason), hidden photos, outcome.
create or replace function public.handover_edit(p_id uuid, p_outcome text, p_review jsonb) returns public.handovers
language plpgsql security definer set search_path = public as $$
declare v public.handovers; pol public.handover_policy; bad int; k text; x jsonb;
begin
  if not public.handover_can_approve() then raise exception 'Not allowed'; end if;
  select * into v from public.handovers where id = p_id for update;
  if not found or v.status = 'draft' then raise exception 'Not submitted yet'; end if;
  if v.published is not null then raise exception 'PUBLISHED: withdraw it first'; end if;
  if p_outcome not in ('submitted', 'full', 'partial', 'reservations', 'blocked') then raise exception 'Invalid outcome'; end if;
  for k, x in select * from jsonb_each(coalesce(p_review->'answers', '{}')) loop
    if not k = any (public.handover_items()) or coalesce(x->>'v', '') not in ('yes', 'no', 'na', 'nt') then raise exception 'Invalid answer for %', k; end if;
    if coalesce(trim(x->>'why'), '') = '' then raise exception 'WHY: a reason is needed to change %', k; end if;
  end loop;
  v.review := p_review;
  if p_outcome = 'full' then
    select * into pol from public.handover_policy where id = 1;
    select count(*) into bad from jsonb_each(public.handover_effective(v)) a
      where (pol.full_needs_all_yes and a.value->>'v' in ('no', 'nt')) or (not pol.full_allows_na and a.value->>'v' = 'na');
    if bad > 0 then raise exception 'UNRESOLVED: % checks', bad; end if;
    if pol.full_needs_all_yes and exists (select 1 from public.handover_unfinished(v)) then raise exception 'UNRESOLVED: missing photos or videos'; end if;
    if pol.full_needs_date and coalesce(p_review->>'date', '') = '' then raise exception 'DATE: the approval date is needed'; end if;
  end if;
  update public.handovers set status = p_outcome, review = p_review, updated_at = now(),
    log = log || jsonb_build_object('what', 'edit', 'by', auth.uid(), 'at', now(), 'outcome', p_outcome, 'before', review)
  where id = p_id returning * into v;
  return v;
end $$;

-- Approve and publish to the client (or withdraw). Publishing freezes a copy with nothing internal in it.
create or replace function public.handover_publish(p_id uuid, p_on boolean) returns public.handovers
language plpgsql security definer set search_path = public as $$
declare v public.handovers; bad int; snap jsonb;
begin
  if not public.handover_can_approve() then raise exception 'Not allowed'; end if;
  select * into v from public.handovers where id = p_id for update;
  if not found or v.status = 'draft' then raise exception 'Not submitted yet'; end if;
  if p_on then
    if v.published is not null then return v; end if;
    if v.status = 'submitted' then raise exception 'OUTCOME: choose the outcome first'; end if;
    -- every unfinished item must have its reason in English, because the report opens with them
    select count(*) into bad from (select public.handover_unfinished(v) ref
        union select a.key from jsonb_each(public.handover_effective(v)) a where a.value->>'v' = 'na') u
      where not exists (select 1 from jsonb_each(public.handover_english(v)) e where e.value->>'ref' = u.ref);
    if bad > 0 then raise exception 'ENGLISH: % reasons have no English text', bad; end if;
    snap := jsonb_build_object('details', v.details || coalesce(v.review->'details', '{}'),
      'answers', (select coalesce(jsonb_object_agg(a.key, jsonb_build_object('v', a.value->>'v')), '{}') from jsonb_each(public.handover_effective(v)) a),
      'notes', public.handover_english(v),
      'review', jsonb_strip_nulls(jsonb_build_object('comments', v.review->>'comments', 'date', v.review->>'date')),
      'media', (select coalesce(jsonb_agg(jsonb_build_object('id', m.id, 'section', m.section, 'kind', m.kind, 'path', m.path) order by m.taken_at), '[]')
        from public.handover_media m where m.handover_id = v.id and m.kind <> 'audio' and not coalesce(v.review->'hide', '[]') ? m.id::text));
    update public.handovers set published = snap, published_at = now(), published_by = auth.uid(), log = log || jsonb_build_object('what', 'publish', 'by', auth.uid(), 'at', now())
    where id = p_id returning * into v;
  else
    update public.handovers set published = null, published_at = null, published_by = null, log = log || jsonb_build_object('what', 'withdraw', 'by', auth.uid(), 'at', now())
    where id = p_id returning * into v;
  end if;
  return v;
end $$;

-- The client's view: published copies only, never drafts or submitted reports still being checked.
create or replace function public.handover_portal() returns table (
  id uuid, farm_id text, version int, status text, details jsonb, answers jsonb, notes jsonb, review jsonb, submitted_at timestamptz, media jsonb, published_at timestamptz)
language sql stable security definer set search_path = public as $$
  select h.id, h.farm_id, h.version, h.status, h.published->'details', h.published->'answers', h.published->'notes', h.published->'review',
    h.submitted_at, h.published->'media', h.published_at
  from public.handovers h
  where public.my_role() is not null and h.published is not null
$$;

-- File access follows the same rule: a client opens only the photos and videos of a published report.
create or replace function public.handover_file_visible(p_path text) returns boolean
language sql stable security definer set search_path = public as $$
  select public.my_role() = 'client' and exists (select 1 from public.handovers h, jsonb_array_elements(h.published->'media') m where m->>'path' = p_path)
$$;
drop policy if exists "gazi handover read" on storage.objects;
create policy "gazi handover read" on storage.objects for select to authenticated
  using (bucket_id = 'photos' and public.handover_file_visible(name));

revoke all on function public.handover_english(public.handovers), public.handover_unfinished(public.handovers), public.handover_effective(public.handovers), public.handover_can_approve(), public.handover_publish(uuid, boolean) from public, anon;
revoke all on function public.handover_english(public.handovers), public.handover_unfinished(public.handovers), public.handover_effective(public.handovers) from authenticated;
grant execute on function public.handover_can_approve(), public.handover_publish(uuid, boolean) to authenticated;
revoke all on function public.handover_open(uuid, text), public.handover_save(uuid, jsonb, jsonb, jsonb), public.handover_missing(uuid), public.handover_note_ok(uuid, jsonb),
  public.handover_submit(uuid), public.handover_edit(uuid, text, jsonb), public.handover_portal(), public.handover_file_visible(text) from public, anon;
revoke all on function public.handover_note_ok(uuid, jsonb) from authenticated;
grant execute on function public.handover_open(uuid, text), public.handover_save(uuid, jsonb, jsonb, jsonb), public.handover_missing(uuid),
  public.handover_submit(uuid), public.handover_edit(uuid, text, jsonb), public.handover_portal(), public.handover_file_visible(text) to authenticated;

-- GAZI FIELD v0.8.2 (migration 011): photos and videos per check, from the updated handover checklist (2 Dec 2026).
-- The 61 checks and their numbers do not change, so handovers already started keep their answers.
-- Photos and videos taken by the previous version for a whole system still count, in order, for that system's checks.
-- Supabase → SQL Editor → New query → paste → Run. Safe to run again.

-- What the checklist asks for (stored ids: 3.1 is shown as 1.1). Checks not listed need no photo or video.
create or replace function public.handover_evidence() returns table (item text, kind text, n int) language sql immutable as $$
  values
    ('3.1', 'photo', 1),
    ('3.2', 'video', 1),
    ('3.3', 'photo', 1),
    ('3.4', 'photo', 1),
    ('4.3', 'photo', 1),
    ('4.8', 'photo', 1),
    ('4.9', 'photo', 1),
    ('4.9', 'video', 1),
    ('5.1', 'photo', 1),
    ('5.2', 'photo', 1),
    ('5.7', 'photo', 1),
    ('5.10', 'video', 1),
    ('6.1', 'photo', 1),
    ('6.6', 'photo', 1),
    ('6.7', 'video', 1),
    ('7.1', 'photo', 1),
    ('7.2', 'photo', 1),
    ('7.2', 'video', 1),
    ('8.1', 'photo', 3),
    ('8.2', 'video', 1),
    ('9.3', 'photo', 3),
    ('10.1', 'photo', 2),
    ('10.3', 'photo', 1),
    ('10.4', 'video', 1),
    ('11.1', 'photo', 4),
    ('11.11', 'video', 2)
$$;

-- Photos/videos still missing, per check: refs 'p3.1' / 'v3.2' (old = the whole-system ref 'p3', for older notes).
-- p_effective: the report as the approver corrected it (answers, hidden photos); otherwise the field team's draft.
create or replace function public.handover_short(h public.handovers, p_effective boolean) returns table (ref text, old text)
language sql stable security definer set search_path = public as $$
  with ans as (select case when p_effective then public.handover_effective(h) else h.answers end a,
                      case when p_effective then coalesce(h.review->'hide', '[]') else '[]' end hide),
  med as (select m.section, m.kind from public.handover_media m, ans where m.handover_id = h.id and not ans.hide ? m.id::text),
  req as (select e.item, e.kind, e.n, split_part(e.item, '.', 1) sec, array_position(public.handover_items(), e.item) ord
          from public.handover_evidence() e, ans where coalesce(ans.a->e.item->>'v', '') <> 'na'),
  gap as (select r.*, greatest(0, r.n - (select count(*) from med where med.section = r.item and med.kind = r.kind)) d,
                 (select count(*) from med where med.section = r.sec and med.kind = r.kind) pool from req r),
  cum as (select *, sum(d) over (partition by sec, kind order by ord) c from gap)
  select left(kind, 1) || item, left(kind, 1) || sec from cum where d > 0 and c > pool
$$;

create or replace function public.handover_missing(p_id uuid) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare h public.handovers; k text; a text; s text; m jsonb := '{}';
begin
  if public.my_role() is null or public.my_role() not in ('worker', 'manager') then raise exception 'Not allowed'; end if;
  select * into h from public.handovers where id = p_id;
  foreach k in array public.handover_items() loop
    a := h.answers->k->>'v';
    if a is null then m := m || jsonb_build_object(k, 'answer');
    elsif a <> 'yes' and not exists (select 1 from jsonb_each(h.notes) n where n.value->>'ref' = k and public.handover_note_ok(p_id, n.value))
      then m := m || jsonb_build_object(k, 'explain'); end if;
  end loop;
  -- photos and videos the checklist asks for, per check; a reason note (for the check, or for the whole system) explains a gap
  for s in select ref from public.handover_short(h, false) x
    where not exists (select 1 from jsonb_each(h.notes) n where n.value->>'ref' in (x.ref, x.old) and public.handover_note_ok(p_id, n.value)) loop
    m := m || jsonb_build_object(s, case left(s, 1) when 'p' then 'photo' else 'video' end);
  end loop;
  if coalesce(h.details->>'date', '') = '' then m := m || '{"details": "date"}'; end if;
  return m;
end $$;

create or replace function public.handover_unfinished(h public.handovers) returns setof text language sql stable set search_path = public as $$
  select a.key from jsonb_each(public.handover_effective(h)) a where a.value->>'v' in ('no', 'nt')
  union all
  select ref from public.handover_short(h, true)
$$;

create or replace function public.handover_publish(p_id uuid, p_on boolean) returns public.handovers
language plpgsql security definer set search_path = public as $$
declare v public.handovers; bad int; snap jsonb;
begin
  if not public.handover_can_approve() then raise exception 'Not allowed'; end if;
  select * into v from public.handovers where id = p_id for update;
  if not found or v.status = 'draft' then raise exception 'Not submitted yet'; end if;
  if p_on then
    if v.published is not null then return v; end if;
    if v.status = 'submitted' then raise exception 'OUTCOME: choose the outcome first'; end if;
    -- every unfinished item must have its reason in English, because the report opens with them
    select count(*) into bad from (select public.handover_unfinished(v) ref
        union select a.key from jsonb_each(public.handover_effective(v)) a where a.value->>'v' = 'na') u
      where not exists (select 1 from jsonb_each(public.handover_english(v)) e where e.value->>'ref' in (u.ref, regexp_replace(u.ref, '\.[0-9]+$', '')));
    if bad > 0 then raise exception 'ENGLISH: % reasons have no English text', bad; end if;
    snap := jsonb_build_object('details', v.details || coalesce(v.review->'details', '{}'),
      'answers', (select coalesce(jsonb_object_agg(a.key, jsonb_build_object('v', a.value->>'v')), '{}') from jsonb_each(public.handover_effective(v)) a),
      'notes', public.handover_english(v),
      'review', jsonb_strip_nulls(jsonb_build_object('comments', v.review->>'comments', 'date', v.review->>'date')),
      'media', (select coalesce(jsonb_agg(jsonb_build_object('id', m.id, 'section', m.section, 'kind', m.kind, 'path', m.path) order by m.taken_at), '[]')
        from public.handover_media m where m.handover_id = v.id and m.kind <> 'audio' and not coalesce(v.review->'hide', '[]') ? m.id::text));
    update public.handovers set published = snap, published_at = now(), published_by = auth.uid(), log = log || jsonb_build_object('what', 'publish', 'by', auth.uid(), 'at', now())
    where id = p_id returning * into v;
  else
    update public.handovers set published = null, published_at = null, published_by = null, log = log || jsonb_build_object('what', 'withdraw', 'by', auth.uid(), 'at', now())
    where id = p_id returning * into v;
  end if;
  return v;
end $$;

revoke all on function public.handover_evidence(), public.handover_short(public.handovers, boolean) from public, anon;
revoke all on function public.handover_short(public.handovers, boolean) from authenticated;
grant execute on function public.handover_evidence() to authenticated;


-- GAZI FIELD demo starter data: 5 teams, 60 made-up farms (for testing). Run after schema.sql.
-- The real project data is NOT in this public repository.
insert into public.teams (id, name) values
  ('A', 'Team A'),
  ('B', 'Team B'),
  ('C', 'Team C'),
  ('D', 'Team D'),
  ('E', 'Team E')
on conflict (id) do nothing;

insert into public.farms (id, region, lat, lng, team_id, stages, boq) values
  ('HM01', 'Huambo', -12.89132, 15.78577, 'A', '{"concrete_floor": 100, "room_structure": 100, "excavation": 100, "room_irrigation": 100, "drip_sprinklers": 100, "main_line": 100, "secondary_lines": 100, "electricity": 100, "commissioning": 100}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('HM02', 'Huambo', -12.91663, 15.92374, 'B', '{"concrete_floor": 0, "room_structure": 0, "excavation": 0, "room_irrigation": 0, "drip_sprinklers": 0, "main_line": 0, "secondary_lines": 0, "electricity": 0, "commissioning": 0}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('HM03', 'Huambo', -12.79567, 15.63851, 'C', '{"concrete_floor": 100, "room_structure": 100, "excavation": 100, "room_irrigation": 100, "drip_sprinklers": 100, "main_line": 100, "secondary_lines": 100, "electricity": 100, "commissioning": 100}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('HM04', 'Huambo', -12.53795, 15.91445, 'D', '{"concrete_floor": 85, "room_structure": 70, "excavation": 45, "room_irrigation": 30, "drip_sprinklers": 10, "main_line": 10, "secondary_lines": 0, "electricity": 0, "commissioning": 0}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('HM05', 'Huambo', -12.56023, 15.83849, 'E', '{"concrete_floor": 100, "room_structure": 100, "excavation": 100, "room_irrigation": 100, "drip_sprinklers": 100, "main_line": 100, "secondary_lines": 100, "electricity": 100, "commissioning": 100}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('HM06', 'Huambo', -12.96472, 15.67296, 'A', '{"concrete_floor": 45, "room_structure": 35, "excavation": 20, "room_irrigation": 15, "drip_sprinklers": 0, "main_line": 0, "secondary_lines": 0, "electricity": 0, "commissioning": 0}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('HM07', 'Huambo', -12.93234, 15.91488, 'B', '{"concrete_floor": 100, "room_structure": 100, "excavation": 100, "room_irrigation": 100, "drip_sprinklers": 100, "main_line": 100, "secondary_lines": 100, "electricity": 100, "commissioning": 100}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('HM08', 'Huambo', -13.07049, 15.91333, 'C', '{"concrete_floor": 50, "room_structure": 40, "excavation": 15, "room_irrigation": 5, "drip_sprinklers": 5, "main_line": 0, "secondary_lines": 0, "electricity": 0, "commissioning": 0}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('HM09', 'Huambo', -12.97593, 15.62269, 'D', '{"concrete_floor": 100, "room_structure": 100, "excavation": 100, "room_irrigation": 100, "drip_sprinklers": 100, "main_line": 100, "secondary_lines": 100, "electricity": 100, "commissioning": 100}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('HM10', 'Huambo', -12.69879, 15.84395, 'E', '{"concrete_floor": 100, "room_structure": 100, "excavation": 100, "room_irrigation": 85, "drip_sprinklers": 60, "main_line": 50, "secondary_lines": 35, "electricity": 15, "commissioning": 0}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('HM11', 'Huambo', -12.76856, 15.77273, 'A', '{"concrete_floor": 65, "room_structure": 50, "excavation": 35, "room_irrigation": 15, "drip_sprinklers": 0, "main_line": 0, "secondary_lines": 0, "electricity": 0, "commissioning": 0}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('HM12', 'Huambo', -12.72267, 15.79918, 'B', '{"concrete_floor": 0, "room_structure": 0, "excavation": 0, "room_irrigation": 0, "drip_sprinklers": 0, "main_line": 0, "secondary_lines": 0, "electricity": 0, "commissioning": 0}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('HM13', 'Huambo', -13.01102, 15.62012, 'C', '{"concrete_floor": 0, "room_structure": 0, "excavation": 0, "room_irrigation": 0, "drip_sprinklers": 0, "main_line": 0, "secondary_lines": 0, "electricity": 0, "commissioning": 0}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('HM14', 'Huambo', -13.0637, 15.77908, 'D', '{"concrete_floor": 100, "room_structure": 100, "excavation": 100, "room_irrigation": 100, "drip_sprinklers": 100, "main_line": 100, "secondary_lines": 100, "electricity": 100, "commissioning": 100}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('HM15', 'Huambo', -12.8993, 15.58429, 'E', '{"concrete_floor": 55, "room_structure": 45, "excavation": 25, "room_irrigation": 10, "drip_sprinklers": 0, "main_line": 0, "secondary_lines": 0, "electricity": 0, "commissioning": 0}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('HM16', 'Huambo', -12.91133, 16.00376, 'A', '{"concrete_floor": 100, "room_structure": 70, "excavation": 100, "room_irrigation": 40, "drip_sprinklers": 0, "main_line": 35, "secondary_lines": 20, "electricity": 0, "commissioning": 0}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('HM17', 'Huambo', -12.99906, 15.98017, 'B', '{"concrete_floor": 100, "room_structure": 80, "excavation": 80, "room_irrigation": 65, "drip_sprinklers": 55, "main_line": 40, "secondary_lines": 15, "electricity": 10, "commissioning": 0}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('HM18', 'Huambo', -12.5341, 15.56128, 'C', '{"concrete_floor": 60, "room_structure": 45, "excavation": 35, "room_irrigation": 10, "drip_sprinklers": 0, "main_line": 0, "secondary_lines": 0, "electricity": 0, "commissioning": 0}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('HM19', 'Huambo', -12.57812, 15.55646, 'E', '{"concrete_floor": 70, "room_structure": 45, "excavation": 40, "room_irrigation": 30, "drip_sprinklers": 5, "main_line": 0, "secondary_lines": 0, "electricity": 0, "commissioning": 0}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('HM20', 'Huambo', -12.68848, 15.51222, 'E', '{"concrete_floor": 100, "room_structure": 100, "excavation": 100, "room_irrigation": 100, "drip_sprinklers": 100, "main_line": 100, "secondary_lines": 100, "electricity": 100, "commissioning": 100}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('HM21', 'Huambo', -12.88496, 15.73528, 'A', '{"concrete_floor": 0, "room_structure": 0, "excavation": 0, "room_irrigation": 0, "drip_sprinklers": 0, "main_line": 0, "secondary_lines": 0, "electricity": 0, "commissioning": 0}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('HM22', 'Huambo', -12.85015, 15.93438, 'B', '{"concrete_floor": 0, "room_structure": 0, "excavation": 0, "room_irrigation": 0, "drip_sprinklers": 0, "main_line": 0, "secondary_lines": 0, "electricity": 0, "commissioning": 0}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('HM23', 'Huambo', -12.68807, 15.45911, 'C', '{"concrete_floor": 100, "room_structure": 100, "excavation": 100, "room_irrigation": 100, "drip_sprinklers": 100, "main_line": 100, "secondary_lines": 100, "electricity": 100, "commissioning": 100}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('HM24', 'Huambo', -12.74112, 15.49378, 'D', '{"concrete_floor": 100, "room_structure": 100, "excavation": 100, "room_irrigation": 100, "drip_sprinklers": 100, "main_line": 100, "secondary_lines": 100, "electricity": 100, "commissioning": 100}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('BI01', 'Bié', -12.57801, 16.86681, 'E', '{"concrete_floor": 100, "room_structure": 95, "excavation": 95, "room_irrigation": 65, "drip_sprinklers": 65, "main_line": 55, "secondary_lines": 30, "electricity": 20, "commissioning": 10}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('BI02', 'Bié', -12.49383, 16.96668, 'A', '{"concrete_floor": 0, "room_structure": 0, "excavation": 0, "room_irrigation": 0, "drip_sprinklers": 0, "main_line": 0, "secondary_lines": 0, "electricity": 0, "commissioning": 0}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('BI03', 'Bié', -12.09311, 17.10059, 'B', '{"concrete_floor": 100, "room_structure": 100, "excavation": 100, "room_irrigation": 100, "drip_sprinklers": 100, "main_line": 100, "secondary_lines": 100, "electricity": 100, "commissioning": 100}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('BI04', 'Bié', -12.35573, 17.13668, 'C', '{"concrete_floor": 0, "room_structure": 0, "excavation": 0, "room_irrigation": 0, "drip_sprinklers": 0, "main_line": 0, "secondary_lines": 0, "electricity": 0, "commissioning": 0}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('BI05', 'Bié', -12.58177, 17.06254, 'D', '{"concrete_floor": 100, "room_structure": 100, "excavation": 100, "room_irrigation": 100, "drip_sprinklers": 100, "main_line": 100, "secondary_lines": 100, "electricity": 100, "commissioning": 100}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('BI06', 'Bié', -12.10003, 17.19818, 'E', '{"concrete_floor": 0, "room_structure": 0, "excavation": 0, "room_irrigation": 0, "drip_sprinklers": 0, "main_line": 0, "secondary_lines": 0, "electricity": 0, "commissioning": 0}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('BI07', 'Bié', -12.37675, 16.98866, 'B', '{"concrete_floor": 70, "room_structure": 70, "excavation": 55, "room_irrigation": 40, "drip_sprinklers": 25, "main_line": 10, "secondary_lines": 0, "electricity": 0, "commissioning": 0}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('BI08', 'Bié', -12.45277, 16.89672, 'B', '{"concrete_floor": 0, "room_structure": 0, "excavation": 0, "room_irrigation": 0, "drip_sprinklers": 0, "main_line": 0, "secondary_lines": 0, "electricity": 0, "commissioning": 0}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('BI09', 'Bié', -12.08942, 16.71281, 'C', '{"concrete_floor": 100, "room_structure": 100, "excavation": 100, "room_irrigation": 100, "drip_sprinklers": 100, "main_line": 100, "secondary_lines": 100, "electricity": 100, "commissioning": 100}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('BI10', 'Bié', -12.16939, 16.76786, 'D', '{"concrete_floor": 100, "room_structure": 100, "excavation": 100, "room_irrigation": 100, "drip_sprinklers": 100, "main_line": 100, "secondary_lines": 100, "electricity": 100, "commissioning": 100}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('BI11', 'Bié', -12.34958, 16.96212, 'E', '{"concrete_floor": 100, "room_structure": 95, "excavation": 80, "room_irrigation": 70, "drip_sprinklers": 65, "main_line": 45, "secondary_lines": 30, "electricity": 30, "commissioning": 5}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('BI12', 'Bié', -12.65537, 16.9218, 'C', '{"concrete_floor": 100, "room_structure": 95, "excavation": 75, "room_irrigation": 60, "drip_sprinklers": 45, "main_line": 35, "secondary_lines": 20, "electricity": 0, "commissioning": 0}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('BI13', 'Bié', -12.67338, 17.19827, 'B', '{"concrete_floor": 100, "room_structure": 100, "excavation": 100, "room_irrigation": 100, "drip_sprinklers": 95, "main_line": 75, "secondary_lines": 65, "electricity": 50, "commissioning": 45}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('BI14', 'Bié', -12.11989, 16.98056, 'C', '{"concrete_floor": 100, "room_structure": 100, "excavation": 100, "room_irrigation": 85, "drip_sprinklers": 70, "main_line": 70, "secondary_lines": 50, "electricity": 25, "commissioning": 10}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('BI15', 'Bié', -12.22142, 17.07107, 'D', '{"concrete_floor": 100, "room_structure": 100, "excavation": 100, "room_irrigation": 100, "drip_sprinklers": 85, "main_line": 85, "secondary_lines": 55, "electricity": 55, "commissioning": 35}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('BI16', 'Bié', -12.55894, 16.67398, 'E', '{"concrete_floor": 0, "room_structure": 0, "excavation": 0, "room_irrigation": 0, "drip_sprinklers": 0, "main_line": 0, "secondary_lines": 0, "electricity": 0, "commissioning": 0}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('BI17', 'Bié', -12.45815, 16.88538, 'A', '{"concrete_floor": 0, "room_structure": 0, "excavation": 0, "room_irrigation": 0, "drip_sprinklers": 0, "main_line": 0, "secondary_lines": 0, "electricity": 0, "commissioning": 0}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('BI18', 'Bié', -12.38734, 17.03682, 'B', '{"concrete_floor": 0, "room_structure": 0, "excavation": 0, "room_irrigation": 0, "drip_sprinklers": 0, "main_line": 0, "secondary_lines": 0, "electricity": 0, "commissioning": 0}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('ML01', 'Malanje', -9.38823, 16.379, 'C', '{"concrete_floor": 100, "room_structure": 100, "excavation": 100, "room_irrigation": 100, "drip_sprinklers": 100, "main_line": 100, "secondary_lines": 100, "electricity": 100, "commissioning": 100}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('ML02', 'Malanje', -9.84373, 16.24217, 'D', '{"concrete_floor": 100, "room_structure": 100, "excavation": 100, "room_irrigation": 100, "drip_sprinklers": 100, "main_line": 100, "secondary_lines": 100, "electricity": 100, "commissioning": 100}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('ML03', 'Malanje', -9.46827, 16.57477, 'E', '{"concrete_floor": 0, "room_structure": 0, "excavation": 0, "room_irrigation": 0, "drip_sprinklers": 0, "main_line": 0, "secondary_lines": 0, "electricity": 0, "commissioning": 0}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('ML04', 'Malanje', -9.83584, 16.4751, 'D', '{"concrete_floor": 100, "room_structure": 100, "excavation": 100, "room_irrigation": 100, "drip_sprinklers": 90, "main_line": 80, "secondary_lines": 50, "electricity": 45, "commissioning": 35}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('ML05', 'Malanje', -9.55938, 16.24452, 'B', '{"concrete_floor": 60, "room_structure": 45, "excavation": 35, "room_irrigation": 10, "drip_sprinklers": 0, "main_line": 0, "secondary_lines": 0, "electricity": 0, "commissioning": 0}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('ML06', 'Malanje', -9.32385, 16.21469, 'C', '{"concrete_floor": 100, "room_structure": 100, "excavation": 100, "room_irrigation": 100, "drip_sprinklers": 100, "main_line": 100, "secondary_lines": 100, "electricity": 100, "commissioning": 100}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('ML07', 'Malanje', -9.70608, 16.37209, 'D', '{"concrete_floor": 100, "room_structure": 100, "excavation": 75, "room_irrigation": 75, "drip_sprinklers": 55, "main_line": 40, "secondary_lines": 25, "electricity": 5, "commissioning": 5}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('ML08', 'Malanje', -9.45654, 16.14146, 'E', '{"concrete_floor": 100, "room_structure": 100, "excavation": 90, "room_irrigation": 90, "drip_sprinklers": 70, "main_line": 60, "secondary_lines": 45, "electricity": 30, "commissioning": 25}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('ML09', 'Malanje', -9.53332, 16.20185, 'A', '{"concrete_floor": 100, "room_structure": 90, "excavation": 85, "room_irrigation": 75, "drip_sprinklers": 50, "main_line": 30, "secondary_lines": 25, "electricity": 15, "commissioning": 0}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('ML10', 'Malanje', -9.38306, 16.07565, 'B', '{"concrete_floor": 100, "room_structure": 100, "excavation": 100, "room_irrigation": 100, "drip_sprinklers": 100, "main_line": 100, "secondary_lines": 100, "electricity": 100, "commissioning": 100}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('ML11', 'Malanje', -9.3372, 16.33315, 'C', '{"concrete_floor": 0, "room_structure": 0, "excavation": 0, "room_irrigation": 0, "drip_sprinklers": 0, "main_line": 0, "secondary_lines": 0, "electricity": 0, "commissioning": 0}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('ML12', 'Malanje', -9.72208, 16.23182, 'D', '{"concrete_floor": 0, "room_structure": 0, "excavation": 0, "room_irrigation": 0, "drip_sprinklers": 0, "main_line": 0, "secondary_lines": 0, "electricity": 0, "commissioning": 0}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('ML13', 'Malanje', -9.41072, 16.3553, 'E', '{"concrete_floor": 0, "room_structure": 0, "excavation": 0, "room_irrigation": 0, "drip_sprinklers": 0, "main_line": 0, "secondary_lines": 0, "electricity": 0, "commissioning": 0}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('ML14', 'Malanje', -9.77532, 16.12869, 'A', '{"concrete_floor": 0, "room_structure": 0, "excavation": 0, "room_irrigation": 0, "drip_sprinklers": 0, "main_line": 0, "secondary_lines": 0, "electricity": 0, "commissioning": 0}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('ML15', 'Malanje', -9.80221, 16.36115, 'B', '{"concrete_floor": 0, "room_structure": 0, "excavation": 0, "room_irrigation": 0, "drip_sprinklers": 0, "main_line": 0, "secondary_lines": 0, "electricity": 0, "commissioning": 0}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('ML16', 'Malanje', -9.43065, 16.10278, 'C', '{"concrete_floor": 0, "room_structure": 0, "excavation": 0, "room_irrigation": 0, "drip_sprinklers": 0, "main_line": 0, "secondary_lines": 0, "electricity": 0, "commissioning": 0}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('ML17', 'Malanje', -9.34171, 16.37463, 'D', '{"concrete_floor": 100, "room_structure": 100, "excavation": 100, "room_irrigation": 80, "drip_sprinklers": 65, "main_line": 50, "secondary_lines": 50, "electricity": 30, "commissioning": 15}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]'),
  ('ML18', 'Malanje', -9.34317, 16.18605, 'E', '{"concrete_floor": 100, "room_structure": 100, "excavation": 100, "room_irrigation": 100, "drip_sprinklers": 100, "main_line": 100, "secondary_lines": 100, "electricity": 100, "commissioning": 100}', '[{"section": "Main Network", "code": "", "item": "Main line HDPE Ø110", "unit": "m", "qty": 1850}, {"section": "Drip Network", "code": "", "item": "Drip line 16 mm", "unit": "m", "qty": 38000}]')
on conflict (id) do nothing;

update public.teams set today_farm_id = 'HM16' where id = 'A' and today_farm_id is null;
update public.teams set today_farm_id = 'BI07' where id = 'B' and today_farm_id is null;
update public.teams set today_farm_id = 'BI12' where id = 'C' and today_farm_id is null;
update public.teams set today_farm_id = 'ML04' where id = 'D' and today_farm_id is null;
update public.teams set today_farm_id = 'HM19' where id = 'E' and today_farm_id is null;
