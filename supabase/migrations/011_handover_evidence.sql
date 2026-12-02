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
