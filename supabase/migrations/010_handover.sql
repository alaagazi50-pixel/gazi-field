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
