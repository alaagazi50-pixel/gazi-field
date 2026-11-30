// Field worker screens: choose a farm, the farm screen, and the daily update flow.
import { t, getLang } from './i18n.js';
import { h } from './handover.js';
import { STAGES, CATEGORIES, STEP, LOCATION_RADIUS_KM, dateKey, hhmm, farmProgress, distanceKm, MATERIALS_AFTER, MAT_ORDER, materialsOf } from './data.js';
import { state, save, me, farm, team, reportFor, reportIssues, savePhoto, saveVideo, discardVideo, VIDEO_MAX_MB, photoMeta, queueReport, queueIssue, newId, dismissFailed,
  rememberFarm, activeFarms, queueGeneral, isMgr } from './store.js';
import { esc, stageName, ICONS, topbar, photoImg, hydratePhotos, pct, getPosition, pickPhoto, progressBar, farmTitle, toast, fail, pickVideo, videoEl, materialsTag, pickPhotos } from './ui.js';

const go = h => { location.hash = h; };
let nearPos = null;        // set by "Near me": farms are then sorted by distance (GPS works without signal)
let searchText = '';

const greeting = () => {
  const h = new Date().getHours();
  return h < 12 ? t('good_morning') : h < 18 ? t('good_afternoon') : t('good_evening');
};

// Reports the server refused (e.g. someone already sent this farm's report today).
function failedCards() {
  const failed = [...state.outbox.filter(o => o.error).map(o => ({ id: o.id, title: `${o.report.farmId} · ${o.report.date}`, error: o.error })),
    ...(state.issueOutbox || []).filter(o => o.error).map(o => ({ id: o.id, title: `${o.farmId} · ${t('urgent_tag')}`, error: o.error })),
    ...(state.generalOutbox || []).filter(o => o.error).map(o => ({ id: o.id, title: `📝 ${t('general_report')} · ${o.note.slice(0, 40)}`, error: o.error }))];
  return failed.map(o => `<div class="card alert flat stack">
    <strong>${esc(o.title)}</strong><div class="small">${esc(t('report_failed', { e: o.error }))}</div>
    <button class="btn ghost xs" data-dismiss="${esc(o.id)}" style="align-self:flex-start">${esc(t('dismiss'))}</button></div>`).join('');
}

const farmStatusTag = f => {
  const today = dateKey();
  const rep = reportFor(f.id, today);
  if (rep) return `<span class="tag ok">✓ ${hhmm(rep.submittedAt)}</span>`;
  if (state.drafts[`${f.id}|${today}`]) return `<span class="tag amber">${esc(t('in_progress_short'))}</span>`;
  return '';
};
const farmRow = (f, extra = '') => `<li data-row="${esc((f.id + ' ' + f.name + ' ' + f.region).toLowerCase())}">
  <a class="rowlink" href="#/work/${esc(f.id)}"><div style="flex:1;min-width:0"><div class="strong">${esc(farmTitle(f))}</div>
    <div class="small muted">${esc(f.region)} · ${farmProgress(f)}%${extra}</div></div><span class="r">${farmStatusTag(f)}</span></a></li>`;

// ---------------- Home: two big buttons, the last farms, what was sent today ----------------
export async function homeView() {
  const u = me();
  const today = dateKey();
  const mine = state.reports.filter(r => r.date === today && r.userId === u.id && !r.error);
  const myGenerals = state.generals.filter(g => g.userId === u.id && dateKey(new Date(g.at)) === today && !g.error);
  const recent = (state.recentFarms || []).map(farm).filter(f => f && f.status !== 'cancelled').slice(0, 3);
  return {
    html: `<div class="screen">${topbar()}
    <main class="content">
      <div><p class="greet">${esc(greeting())}<br>${esc(u.name)}.</p>${u.teamId ? `<div class="small upper muted" style="margin-top:6px">${esc(team(u.teamId).name)}</div>` : ''}</div>
      ${failedCards()}
      <nav class="stack" style="gap:12px">
        <a class="action primary" href="#/choose">${ICONS.info}<span><strong>${esc(t('daily_report'))}</strong><small>${esc(t('daily_report_hint'))}</small></span></a>
        <a class="action warn" href="#/problem"><b aria-hidden="true">⚠</b><span><strong>${esc(t('urgent_btn'))}</strong><small>${esc(t('urgent_hint'))}</small></span></a>
        <a class="action plain" href="#/general"><b aria-hidden="true">📝</b><span><strong>${esc(t('general_report'))}</strong><small>${esc(t('general_hint'))}</small></span></a>
        <a class="action plain" href="#/handover"><b aria-hidden="true">🤝</b><span><strong>${esc(h('handover'))}</strong><small>${esc(h('handover_hint'))}</small></span></a>
      </nav>
      ${recent.length ? `<div class="stack" style="gap:6px"><div class="eyebrow muted">${esc(t('recent_farms'))}</div><ul class="list">${recent.map(f => farmRow(f)).join('')}</ul></div>` : ''}
      ${mine.length ? `<div class="stack" style="gap:6px"><div class="eyebrow muted">${esc(t('sent_today'))}</div><ul class="list">
        ${mine.map(r => `<li><a class="rowlink" href="#/report/${r.id}"><span style="flex:1">✓ ${esc(farmTitle(farm(r.farmId) || { id: r.farmId }))}</span>
          <span class="r small muted">${hhmm(r.submittedAt)}${r.pending ? ' · ' + esc(t('pending_upload')) : ''}</span></a></li>`).join('')}</ul></div>` : ''}
      ${myGenerals.length ? `<div class="stack" style="gap:6px"><div class="eyebrow muted">📝 ${esc(t('general_reports'))}</div><ul class="list">
        ${myGenerals.map(g => `<li><span style="flex:1" dir="auto">${esc(g.note.slice(0, 60))}${g.note.length > 60 ? '…' : ''}</span>
          <span class="r small muted">${hhmm(g.at)}${g.pending ? ' · ' + esc(t('pending_upload')) : ''}</span></li>`).join('')}</ul></div>` : ''}
    </main></div>`,
    mount(root) {
      root.querySelectorAll('[data-dismiss]').forEach(b => b.onclick = () => dismissFailed(b.dataset.dismiss));
    },
  };
}

// ---------------- Choose the farm for the daily report ----------------
export function chooseView() {
  const u = me();
  const planned = u.teamId ? team(u.teamId).todayFarm : null;
  const plannedFarm = planned && farm(planned);
  const dist = f => (nearPos && (f.gps.lat || f.gps.lng) ? distanceKm(nearPos, f.gps) : null);
  const farms = activeFarms();
  let list;
  if (nearPos) {
    list = `<ul class="list" data-all>${[...farms].sort((a, b) => (dist(a) ?? 1e9) - (dist(b) ?? 1e9)).map(f => farmRow(f, dist(f) != null ? ` · ${dist(f).toFixed(1)} km` : '')).join('')}</ul>`;
  } else {
    const regions = [...new Set(farms.map(f => f.region))].sort();
    list = `<div data-all class="stack">${regions.map(r => `<div class="stack" style="gap:6px" data-region><div class="eyebrow muted">${esc(r)}</div>
      <ul class="list">${farms.filter(f => f.region === r).sort((a, b) => a.id.localeCompare(b.id, undefined, { numeric: true })).map(f => farmRow(f)).join('')}</ul></div>`).join('')}</div>`;
  }
  return {
    html: `<div class="screen">${topbar({ back: '#/' })}
    <main class="content">
      <h1 class="h1" style="font-size:26px">${esc(t('which_farm'))}</h1>
      <div class="row" style="flex-wrap:nowrap">
        <input class="input" id="farm-search" data-search placeholder="${esc(t('search'))}" value="${esc(searchText)}" autocomplete="off" style="flex:1">
        <button class="btn ghost sm" data-act="near" style="white-space:nowrap">${esc(nearPos ? t('near_on') : t('near_me'))}</button>
      </div>
      ${plannedFarm && !nearPos && plannedFarm.status !== 'cancelled' ? `<div class="stack" style="gap:6px" data-planned><div class="eyebrow muted">${esc(t('planned_for_team'))}</div><ul class="list">${farmRow(plannedFarm)}</ul></div>` : ''}
      ${list}
    </main></div>`,
    mount(root) {
      const input = root.querySelector('[data-search]');
      const filter = () => {
        searchText = input.value;
        const q = searchText.trim().toLowerCase();
        root.querySelectorAll('[data-all] [data-row]').forEach(li => { li.hidden = !!q && !li.dataset.row.includes(q); });
        root.querySelectorAll('[data-region]').forEach(g => { g.hidden = !!q && !g.querySelector('[data-row]:not([hidden])'); });
        const pl = root.querySelector('[data-planned]');
        if (pl) pl.hidden = !!q;
      };
      input.oninput = filter;
      filter();
      root.querySelector('[data-act=near]').onclick = async () => {
        if (nearPos) { nearPos = null; window.dispatchEvent(new Event('rerender')); return; }
        toast(t('checking_location'));
        const p = await getPosition(15000);
        if (!p) { toast(t('location_unavailable')); return; }
        nearPos = p;
        window.dispatchEvent(new Event('rerender'));
      };
    },
  };
}

// Older links / bookmarks to the farm picker land on the chooser.
export function pickFarmView() { go('#/'); return { html: '' }; }

// ---------------- One farm: start the update, or open the farm's information ----------------
export async function workView({ farmId }) {
  const f = farm(farmId);
  if (!f) { go('#/'); return { html: '' }; }
  if ((state.recentFarms || [])[0] !== f.id) rememberFarm(f.id);
  const today = dateKey();
  const rep = reportFor(f.id, today);
  const draft = state.drafts[`${f.id}|${today}`];
  const openIssues = state.issues.filter(i => i.farmId === f.id && i.status === 'open').length;
  const byMe = rep && rep.userId === me().id;

  let cta;
  if (rep) cta = `<div class="card dark flat"><div class="check" style="color:#fff;font-size:44px">✓</div>
      <div class="h3 upper" style="margin-top:6px">${esc(t('day_submitted'))} · ${hhmm(rep.submittedAt)}</div>
      ${!byMe ? `<div class="small" style="margin-top:6px;color:#9fd3a6">${esc(t('sent_by', { n: state.users.find(x => x.id === rep.userId)?.name || '—' }))}</div>` : ''}
      ${rep.pending ? `<div class="small" style="margin-top:6px;color:#9fd3a6">${esc(t('pending_upload'))}</div>` : ''}</div>
      <a class="btn ghost" href="#/report/${rep.id}">${esc(t('view_today'))}</a>`;
  else cta = `<a class="btn" href="#/update/${f.id}">${esc(draft ? t('continue_update') : t('start_daily_update'))}</a>`;

  return {
    html: `<div class="screen">${topbar({ back: '#/' })}
    <main class="content">
      <div class="stack" style="gap:6px">
        <div class="eyebrow">${esc(t('today'))}</div>
        <div class="h2">${esc(f.id)}${f.name ? `<br><span style="font-size:20px">${esc(f.name)}</span>` : ''}</div>
        <div class="small upper muted">${esc(f.region)}</div>
        <div class="strong upper" style="font-size:20px">${farmProgress(f)}% ${esc(t('in_progress'))}</div>
        ${progressBar(farmProgress(f))}
      </div>
      ${cta}
      <a class="btn ghost" href="#/farm/${f.id}">${ICONS.info} ${esc(t('farm_info'))}</a>
      <a class="btn warn" href="#/problem/${f.id}">⚠ ${esc(t('urgent_btn'))}</a>
      <div class="small muted center">${esc(t('farm_info_hint'))}</div>
      ${openIssues ? `<a class="card alert flat" href="#/farm/${f.id}/issues" style="text-decoration:none">${esc(t('issues'))}: ${openIssues} ${esc(t('open'))}</a>` : ''}
    </main></div>`,
  };
}

// ---------------- Daily update flow ----------------
const emptyIssue = () => ({ category: null, stage: null, note: '', photos: [], videos: [] });
function getDraft(f) {
  const key = `${f.id}|${dateKey()}`;
  if (!state.drafts[key]) {
    state.drafts[key] = {
      key, farmId: f.id, date: dateKey(), step: 'intro', idx: 0, trail: [], pending: null, returnToSummary: false,
      items: STAGES.map(s => ({ stage: s.id, prev: f.stages[s.id] || 0, next: null, action: null, photoId: null })),
      issues: [], issueForm: null, issuesDone: false, location: null, startedAt: Date.now(),
    };
  }
  let d = state.drafts[key];
  if (d.items.map(i => i.stage).join() !== STAGES.map(s => s.id).join()) {   // started with the old stage list
    delete state.drafts[key];
    return getDraft(f);
  }
  if (!d.issues) {   // draft started with v0.3 (single problem)
    d.issues = d.issue?.mode === 'report' && d.issue.category ? [{ category: d.issue.category, stage: d.issue.stage, note: d.issue.note, photoId: d.issue.photoId }] : [];
    d.issuesDone = d.issue?.mode != null;
    d.issueForm = null;
    delete d.issue;
  }
  return d;
}

export function updateView({ farmId }) {
  const f = farm(farmId), u = me();
  if (!f || reportFor(f.id, dateKey())) { go(f ? `#/work/${f.id}` : '#/'); return { html: '' }; }
  const d = getDraft(f);
  const n = STAGES.length + 1;   // 9 stages + irrigation materials
  const matIdx = STAGES.findIndex(s => s.id === MATERIALS_AFTER);
  const stepNo = idx => idx + 1 + (idx > matIdx ? 1 : 0);
  const matNow = materialsOf(f).status;
  d.matPhotos ||= [];
  const cur = d.items[d.idx];
  d.reportMedia = upgradeMedia(d.reportMedia || { photos: [], videos: d.videoIds || [] });
  d.issues.forEach(upgradeMedia);
  const photoCount = d.items.reduce((n, i) => n + (i.photoId ? 1 : 0) + (i.extra || []).length, 0)
    + d.issues.reduce((n, i) => n + i.photos.length, 0) + (d.matPhotos || []).length + d.reportMedia.photos.length;

  const to = (step, patch = {}) => { d.trail.push({ step: d.step, idx: d.idx }); Object.assign(d, { step }, patch); commit(); };
  const commit = () => save().then(() => window.dispatchEvent(new Event('rerender')));
  const nextStage = () => {
    if (d.returnToSummary) return to('summary', { returnToSummary: false });
    if (d.idx === matIdx) return to('materials');
    if (d.idx < STAGES.length - 1) to('stage', { idx: d.idx + 1, pending: null });
    else to('issue');
  };
  const issueCardHtml = (i, k, removable) => { const ph = (i.photos || [])[0] || i.photoId, nm = (i.photos || []).length + (i.videos || []).length;
    return `<div class="card flat row between" style="gap:10px;align-items:flex-start">
    ${ph ? `<button class="imgbtn" data-zoom="${ph}" style="border:0;padding:0;background:none;width:64px">${photoImg(ph).replace('<img', '<img style="width:64px;height:64px;object-fit:cover;border-radius:8px"')}</button>` : ''}
    <div style="flex:1;min-width:0"><strong>${k + 1}. ${esc(t('cat_' + i.category))}</strong> <span class="muted small">· ${esc(stageName(i.stage))}${nm > 1 ? ` · 📷 ${nm}` : ''}</span>
      ${i.note ? `<div class="small" dir="auto">${esc(i.note)}</div>` : ''}</div>
    ${removable ? `<button class="linkbtn" data-remove="${k}" style="color:var(--red)">${esc(t('remove'))}</button>` : ''}</div>`; };

  let body = '', progressW = 0;
  switch (d.step) {
    case 'intro':
      body = `<div class="h2">${esc(farmTitle(f))}</div>
        <div class="eyebrow">${esc(t('todays_update'))}</div>
        <div class="h2 upper" style="font-size:22px">${n} ${esc(t('items_to_review'))}</div>
        <ul class="list">${STAGES.map(s => `<li>${esc(stageName(s.id))}<span class="r muted small">${pct(f.stages[s.id] || 0)}</span></li>`
          + (s.id === MATERIALS_AFTER ? `<li>🚚 ${esc(t('irrigation_materials_delivered'))}<span class="r small">${materialsTag(f)}</span></li>` : '')).join('')}</ul>
        <span class="spacer"></span>
        <button class="btn" data-act="start">${esc(t('start'))}</button>
        <div class="row"><span class="pill outline">${esc(t('works_offline'))}</span><span class="pill outline">${esc(t('syncs_auto'))}</span></div>`;
      break;

    case 'stage': {
      progressW = (stepNo(d.idx) - 1) / n * 100;
      const head = `<div class="stepcount">${stepNo(d.idx)} / ${n} · ${esc(stageName(cur.stage).toUpperCase())}</div>`;
      if (cur.prev >= 100) {
        body = `${head}<div class="small upper">${esc(t('current_progress'))}</div><p class="big">100%</p><span class="spacer"></span>
          <button class="btn" data-act="confirm">${esc(t('confirm'))}</button>`;
      } else if (cur.prev === 0) {
        body = `${head}<div class="small upper">${esc(t('current_progress'))}</div><p class="big sm upper">${esc(t('not_started'))}</p><span class="spacer"></span>
          <button class="btn" data-act="nochange">${esc(t('confirm'))}</button>
          <button class="btn ghost" data-act="update">${esc(t('started_today'))}</button>`;
      } else {
        body = `${head}<div class="small upper">${esc(t('current_progress'))}</div><p class="big">${cur.prev}%</p><hr>
          <span class="spacer"></span><p class="question">${esc(t('did_this_change'))}</p>
          <button class="btn ghost" data-act="nochange">${esc(t('no_change'))}</button>
          <button class="btn" data-act="update">${esc(t('update_progress'))}</button>`;
      }
      break;
    }

    case 'materials': {
      progressW = (matIdx + 1) / n * 100;
      const pick = d.materials || matNow;
      const opt = v => `<button class="btn ${pick === v ? '' : 'ghost'}" data-mat="${v}" ${MAT_ORDER.indexOf(v) < MAT_ORDER.indexOf(matNow) ? 'disabled' : ''}>${v === pick ? '✓ ' : ''}${esc(t('mat_' + v))}</button>`;
      body = `<div class="stepcount">${matIdx + 2} / ${n} · 🚚 ${esc(t('irrigation_materials').toUpperCase())}</div>
        <div class="small upper">${esc(t('current_status'))}</div><div>${materialsTag(f)}</div><hr>
        <p class="question">${esc(t('mat_question'))}</p>
        ${matNow === 'delivered' ? '' : MAT_ORDER.map(opt).join('')}
        ${pick !== 'none' ? `<div class="eyebrow">📷 ${esc(t('mat_photos'))} <span class="muted">(${esc(t('optional'))})</span></div>
          <div class="matphotos">${d.matPhotos.map(id => `<div class="vidrow"><button class="imgbtn" data-zoom="${id}" style="border:0;padding:0;background:none">${photoImg(id).replace('<img', '<img class="photo-preview"')}</button>
            <button class="linkbtn" data-rmmat="${esc(id)}">${esc(t('remove'))}</button></div>`).join('')}</div>
          <div class="btn-row"><button class="btn ghost sm" data-act="mcamera" style="width:100%">${ICONS.camera} ${esc(t('take_photo'))}</button>
            <button class="btn ghost sm" data-act="mgallery" style="width:100%">${esc(t('choose_from_phone'))}</button></div>` : ''}
        <span class="spacer"></span>
        <button class="btn" data-act="matdone">${esc(matNow === 'delivered' ? t('confirm') : t('continue'))}</button>`;
      break;
    }

    case 'pick': {
      progressW = (d.idx / n) * 100;
      const opts = [];
      for (let v = cur.prev + STEP; v <= 100; v += STEP) opts.push(v);
      body = `<div class="eyebrow">${esc(stageName(cur.stage))}</div><div class="h2 upper" style="font-size:22px">${esc(t('previous'))} ${cur.prev}%</div>
        <span style="height:24px"></span><div class="eyebrow">${esc(t('today'))}</div>
        <div class="chips" dir="ltr">${opts.map(v => `<button class="chip ${d.pending === v ? 'on' : ''}" data-v="${v}">${v}</button>`).join('')}</div>
        <div class="change">${d.pending ? `${cur.prev}% → ${d.pending}%` : '&nbsp;'}</div>
        <span class="spacer"></span><button class="btn" data-act="continue" ${d.pending ? '' : 'disabled'}>${esc(t('continue'))}</button>`;
      break;
    }

    case 'photo': {
      progressW = (d.idx / n) * 100;
      const ph = d.pendingPhoto;
      body = `<div class="eyebrow">${esc(stageName(cur.stage))}</div><div class="change sm">${cur.prev}% → ${d.pending}%</div>
        ${ph ? `<button class="imgbtn" data-zoom="${ph}" style="border:0;padding:0;background:none">${photoImg(ph).replace('<img', '<img class="photo-preview"')}</button>
          <div class="center h3 upper">${esc(t('photo_attached'))}</div>
          ${mediaSection(media(d.pendingExtra ||= {}), { videos: false })}
          <span class="spacer"></span>
          <button class="btn" data-act="confirmphoto">${esc(t('confirm_pct', { p: d.pending }))}</button>
          <button class="linkbtn" data-act="camera">${esc(t('retake'))}</button>`
        : `<div class="banner warn">${esc(t('photo_required'))}</div><span class="spacer"></span>
          <button class="btn" data-act="camera">${ICONS.camera} ${esc(t('take_photo'))}</button>
          <button class="btn ghost" data-act="gallery">${esc(t('choose_from_phone'))}</button>`}`;
      break;
    }

    case 'issue': {
      progressW = 100;
      const is = d.issueForm;
      const list = d.issues.map((i, k) => issueCardHtml(i, k, true)).join('');
      if (is) {
        body = `<p class="question" style="font-size:22px">${esc(d.issues.length ? t('another_problem') : t('report_issue'))}</p>
          ${list}
          <div class="eyebrow">${esc(t('category'))}</div>
          <div class="catgrid">${CATEGORIES.map(c => `<button class="cat ${is.category === c ? 'on' : ''}" data-cat="${c}">${esc(t('cat_' + c))}</button>`).join('')}</div>
          <div class="eyebrow">${esc(t('which_stage'))}</div>
          <div class="chips">${[null, ...STAGES.map(s => s.id)].map(s => `<button class="cat ${is.stage === s ? 'on' : ''}" data-st="${s ?? ''}" style="padding:0 14px;flex:0 0 auto">${esc(stageName(s))}</button>`).join('')}</div>
          ${mediaSection(upgradeMedia(is))}
          <textarea class="input" id="issue-note" data-note placeholder="${esc(t('describe'))}">${esc(is.note)}</textarea>
          <button class="btn" data-act="addissue" ${is.category && (is.note.trim() || is.photos.length || is.videos.length) ? '' : 'disabled'}>${esc(t('add_problem'))}</button>
          <button class="linkbtn" data-act="cancelissue">${esc(t('cancel'))}</button>`;
      } else {
        body = `<p class="question" style="font-size:22px">${esc(t('anything_blocking'))}</p>
          ${list}
          ${d.issues.length
            ? `<button class="btn ghost" data-act="newissue">+ ${esc(t('another_problem'))}</button>
               <span class="spacer"></span><button class="btn" data-act="issuesdone">${esc(t('continue'))}</button>`
            : `<div class="btn-row"><button class="btn ghost" data-act="noissue">${esc(t('no'))}</button>
               <button class="btn" data-act="newissue">${esc(t('report_issue'))}</button></div>`}`;
      }
      break;
    }

    case 'summary': {
      progressW = 100;
      const blocked = new Set(d.issues.map(i => i.stage).filter(Boolean));
      const rows = d.items.map((it, i) => {
        let val, note = '';
        if (it.action === 'updated') { val = `${it.prev} → ${it.next}%`; note = t('photo_ok'); }
        else if (it.prev >= 100) { val = '100%'; note = '✓'; }
        else if (it.prev === 0) { val = `<span style="font-weight:400">${esc(t('not_started'))}</span>`; }
        else { val = `${it.prev}%`; note = t('no_change'); }
        if (blocked.has(it.stage) && it.action !== 'updated') note = t('waiting');
        const row = `<tr data-edit="${i}" style="cursor:pointer"><td>${esc(stageName(it.stage))}</td><td class="num">${val}</td><td>${esc(note)}</td></tr>`;
        if (it.stage !== MATERIALS_AFTER) return row;
        const m = d.materials || matNow;
        return row + `<tr data-editmat style="cursor:pointer"><td>🚚 ${esc(t('irrigation_materials'))}</td><td class="num">${esc(t('mat_' + m))}</td>
          <td>${m !== matNow ? '✓' : ''}${d.matPhotos.length ? ` 📷 ${d.matPhotos.length}` : ''}</td></tr>`;
      }).join('');
      const loc = d.location;
      const locLine = !loc ? t('checking_location')
        : loc.error ? t('location_unavailable')
        : loc.verified ? t('location_verified') : t('location_far', { km: loc.distKm.toFixed(1) });
      body = `<div class="h2">${esc(f.id)} · ${esc(t('today').toUpperCase())}</div>
        <div class="tbl-wrap"><table class="tbl"><tbody>${rows}
          ${d.issues.map(i => `<tr data-issues style="cursor:pointer"><td>${esc(t('issue_reported'))}</td><td>${esc(t('cat_' + i.category))}</td><td>${i.photos.length + i.videos.length ? `📷 ${i.photos.length + i.videos.length}` : ''}</td></tr>`).join('')}
        </tbody></table></div>
        <button class="linkbtn" data-act="editissues" style="align-self:flex-start">${esc(d.issues.length ? t('edit_problems') : t('report_issue'))}</button>
        <div><div class="strong">${d.items.filter(i => i.action).length + (d.matDone ? 1 : 0)} / ${n} ${esc(t('reviewed'))} · ${photoCount} ${esc(photoCount === 1 ? t('photo_1') : t('photos_n'))}</div>
          <div style="${loc && !loc.verified ? 'color:var(--red)' : ''}">${esc(locLine)}</div></div>
        ${mediaSection(d.reportMedia, { title: t('report_media') })}
        <span class="spacer"></span>
        <button class="btn" data-act="submit">${esc(t('submit_day'))}</button>`;
      break;
    }
  }

  const backBtn = d.trail.length ? `<button class="iconbtn flip" data-act="back" aria-label="${esc(t('back'))}">${ICONS.back}</button>` : `<a class="iconbtn flip" href="#/work/${esc(f.id)}" aria-label="${esc(t('back'))}">${ICONS.back}</a>`;
  return {
    html: `<div class="screen">
      <header class="topbar">${backBtn}<span class="brand">GAZI <span>FIELD</span></span><span class="muted small">· ${esc(f.id)}</span><span class="grow"></span></header>
      <div class="flowbar"><i style="width:${progressW}%"></i></div>
      <main class="content">${body}</main></div>`,

    async mount(root) {
      const on = (act, fn) => root.querySelectorAll(`[data-act=${act}]`).forEach(b => { b.onclick = fn; });
      on('back', () => { const p = d.trail.pop(); if (p) { d.step = p.step; d.idx = p.idx; commit(); } });
      on('start', () => to('stage', { idx: 0 }));
      on('confirm', () => { cur.action = 'confirmed'; cur.next = cur.prev; cur.photoId = null; nextStage(); });
      on('nochange', () => { cur.action = 'no_change'; cur.next = cur.prev; cur.photoId = null; nextStage(); });
      on('update', () => to('pick', { pending: cur.action === 'updated' ? cur.next : null }));
      root.querySelectorAll('[data-v]').forEach(b => b.onclick = () => { d.pending = +b.dataset.v; commit(); });
      on('continue', () => to('photo', { pendingPhoto: null, pendingExtra: { photos: (cur.extra || []).slice(), videos: [] } }));

      const capture = async (useCamera, meta, done) => {
        const file = await pickPhoto(useCamera);
        if (!file) return;
        const loc = await Promise.race([getPosition(4000), new Promise(r => setTimeout(() => r(null), 4500))]);
        const rec = await savePhoto(file, { ...meta, farmId: f.id, loc });
        done(rec.id);
        commit();
      };
      const stageMeta = () => ({ stage: cur.stage, progress: d.pending, kind: 'progress' });
      on('camera', () => capture(true, stageMeta(), id => { d.pendingPhoto = id; }));
      if (d.step === 'photo' && d.pendingExtra) bindMedia(root, media(d.pendingExtra), () => ({ ...stageMeta(), farmId: f.id }), commit);
      on('gallery', () => capture(false, stageMeta(), id => { d.pendingPhoto = id; }));
      on('confirmphoto', () => {
        Object.assign(cur, { action: 'updated', next: d.pending, photoId: d.pendingPhoto, extra: (d.pendingExtra?.photos || []).slice() });
        photoMeta(d.pendingPhoto).progress = d.pending;
        nextStage();
      });

      // irrigation materials
      root.querySelectorAll('[data-mat]').forEach(b => b.onclick = () => { d.materials = b.dataset.mat; commit(); });
      const matMeta = () => ({ stage: 'materials', progress: null, kind: 'progress' });
      on('mcamera', () => capture(true, matMeta(), id => { d.matPhotos.push(id); }));
      on('mgallery', () => capture(false, matMeta(), id => { d.matPhotos.push(id); }));
      root.querySelectorAll('[data-rmmat]').forEach(b => b.onclick = () => { d.matPhotos = d.matPhotos.filter(x => x !== b.dataset.rmmat); commit(); });
      on('matdone', () => {
        d.matDone = true;
        if (d.returnToSummary) return to('summary', { returnToSummary: false });
        to('stage', { idx: matIdx + 1, pending: null });
      });
      root.querySelectorAll('[data-editmat]').forEach(r => r.onclick = () => to('materials', { returnToSummary: true }));

      // problems: as many as needed
      on('noissue', () => { d.issues = []; d.issuesDone = true; to('summary'); });
      on('newissue', () => { d.issueForm = emptyIssue(); commit(); });
      on('cancelissue', () => { d.issueForm = null; commit(); });
      on('issuesdone', () => { d.issuesDone = true; to('summary'); });
      on('editissues', () => to('issue', { issueForm: d.issues.length ? null : emptyIssue() }));
      root.querySelectorAll('[data-issues]').forEach(r => r.onclick = () => to('issue', { issueForm: null }));
      root.querySelectorAll('[data-remove]').forEach(b => b.onclick = () => { d.issues.splice(+b.dataset.remove, 1); commit(); });
      const is = d.issueForm;
      if (is) {
        root.querySelectorAll('[data-cat]').forEach(b => b.onclick = () => { is.category = b.dataset.cat; commit(); });
        root.querySelectorAll('[data-st]').forEach(b => b.onclick = () => { is.stage = b.dataset.st || null; commit(); });
        const note = root.querySelector('[data-note]');
        note.oninput = () => {
          is.note = note.value;
          root.querySelector('[data-act=addissue]').disabled = !(is.category && (is.note.trim() || is.photos.length || is.videos.length));
          save();
        };
        bindMedia(root, upgradeMedia(is), () => ({ farmId: f.id, stage: is.stage, progress: null, kind: 'issue' }), commit);
        on('addissue', () => { d.issues.push({ ...is, note: is.note.trim() }); d.issueForm = null; commit(); });
      }

      root.querySelectorAll('[data-edit]').forEach(r => r.onclick = () => to('stage', { idx: +r.dataset.edit, returnToSummary: true }));
      on('submit', () => submit(f, u, d));

      if (d.step === 'summary') {
        bindMedia(root, d.reportMedia, () => ({ farmId: f.id, stage: null, progress: null, kind: 'progress', code: 'REPORT' }), commit);
        if (!d.location) {
          getPosition().then(p => {
            d.location = p
              ? { ...p, distKm: distanceKm(p, f.gps), verified: (f.gps.lat || f.gps.lng) ? distanceKm(p, f.gps) <= LOCATION_RADIUS_KM : false, at: Date.now() }
              : { error: true, verified: false, at: Date.now() };
            commit();
          });
        }
      }
      await hydratePhotos(root);
    },
  };
}

// Photos and videos, as many as needed, on any report: thumbnails with Remove, and the add buttons.
const media = o => { o.photos ||= []; o.videos ||= []; return o; };
// Drafts saved by older versions had one photoId / videoIds: fold them into the lists.
const upgradeMedia = o => {
  media(o);
  if (o.photoId && !o.photos.includes(o.photoId)) o.photos.unshift(o.photoId);
  o.photoId = null;
  if (o.videoIds?.length) { o.videos.push(...o.videoIds.filter(v => !o.videos.includes(v))); o.videoIds = []; }
  return o;
};
const mediaSection = (m, { videos = true, title } = {}) => `<div class="eyebrow">📷${videos ? ' 🎬' : ''} ${esc(title || t(videos ? 'photos_videos' : 'more_photos'))}
    <span class="muted">(${esc(t('optional'))}${videos ? ` · ${esc(t('video_limit', { mb: VIDEO_MAX_MB }))}` : ''})</span></div>
  ${m.photos.length ? `<div class="matphotos">${m.photos.map(id => `<div class="vidrow"><button class="imgbtn" data-zoom="${esc(id)}" style="border:0;padding:0;background:none">${photoImg(id).replace('<img', '<img class="photo-preview"')}</button>
    <button class="linkbtn" data-rmphoto="${esc(id)}">${esc(t('remove'))}</button></div>`).join('')}</div>` : ''}
  ${videos ? m.videos.map(id => `<div class="vidrow">${videoEl(id)}<button class="linkbtn" data-rmvideo="${esc(id)}">${esc(t('remove'))}</button></div>`).join('') : ''}
  <div class="btn-row"><button class="btn ghost sm" data-act="xcamera" style="width:100%">${ICONS.camera} ${esc(t('take_photo'))}</button>
    <button class="btn ghost sm" data-act="xgallery" style="width:100%">${esc(t('choose_photos'))}</button></div>
  ${videos ? `<div class="btn-row"><button class="btn ghost sm" data-act="vcamera" style="width:100%">🎬 ${esc(t('record_video'))}</button>
    <button class="btn ghost sm" data-act="vgallery" style="width:100%">${esc(t('choose_video'))}</button></div>` : ''}`;
function bindMedia(root, m, meta, commit) {
  const on = (act, fn) => root.querySelectorAll(`[data-act=${act}]`).forEach(b => { b.onclick = fn; });
  const addPhotos = async useCamera => {
    const files = await pickPhotos(useCamera);
    if (!files.length) return;
    const where = meta();
    const loc = where.farmId ? await Promise.race([getPosition(4000), new Promise(r => setTimeout(() => r(null), 4500))]) : null;
    for (const file of files) {
      try { const rec = await savePhoto(file, { ...where, loc }); m.photos.push(rec.id); } catch (err) { fail(err); }
    }
    commit();
  };
  const addVideo = async useCamera => {
    const file = await pickVideo(useCamera);
    if (!file) return;
    try {
      const rec = await saveVideo(file, meta());
      m.videos.push(rec.id);
      commit();
    } catch (err) {
      if (err.message === 'video_too_big') toast(t('video_too_big', { mb: VIDEO_MAX_MB }));
      else fail(err);
    }
  };
  on('xcamera', () => addPhotos(true));
  on('xgallery', () => addPhotos(false));
  on('vcamera', () => addVideo(true));
  on('vgallery', () => addVideo(false));
  root.querySelectorAll('[data-rmphoto]').forEach(b => b.onclick = async () => {
    m.photos = m.photos.filter(x => x !== b.dataset.rmphoto); await discardVideo(b.dataset.rmphoto); commit();
  });
  root.querySelectorAll('[data-rmvideo]').forEach(b => b.onclick = async () => {
    m.videos = m.videos.filter(x => x !== b.dataset.rmvideo); await discardVideo(b.dataset.rmvideo); commit();
  });
}

async function submit(f, u, d) {
  if (d.items.some(i => !i.action)) { d.step = 'stage'; d.idx = d.items.findIndex(i => !i.action); await save(); window.dispatchEvent(new Event('rerender')); return; }
  const now = Date.now();
  const report = {
    id: newId(), farmId: f.id, teamId: u.teamId, userId: u.id, date: d.date, submittedAt: now, issueId: null,
    items: d.items.map(({ stage, prev, next, action, photoId }) => ({ stage, prev, next, action, photoId })),
    location: d.location && { lat: d.location.lat, lng: d.location.lng, acc: d.location.acc, distKm: d.location.distKm, verified: !!d.location.verified },
    connectivity: null,
  };
  const now_ = materialsOf(f).status;
  if (d.materials && MAT_ORDER.indexOf(d.materials) > MAT_ORDER.indexOf(now_)) report.materials = d.materials;
  report.materialsPhotos = (d.matPhotos || []).slice();
  const lang = getLang();
  d.issues.forEach(upgradeMedia);
  const issues = d.issues.map(i => ({ stage: i.stage, category: i.category, note: i.note, photoId: i.photos[0] || null, lang }));
  // everything beyond the one photo each stage update / problem needs goes up after the report
  const rm = upgradeMedia(d.reportMedia || {});
  const extras = [...d.items.flatMap(i => i.extra || []), ...d.issues.flatMap(i => [...i.photos.slice(1), ...i.videos]), ...rm.photos, ...rm.videos];
  delete state.drafts[d.key];
  await queueReport(report, issues, extras);
  location.hash = `#/done/${report.id}`;
}

export function doneView({ reportId }) {
  const r = state.reports.find(x => x.id === reportId);
  if (!r) { go('#/'); return { html: '' }; }
  const queued = state.outbox.find(o => o.id === r.id);
  const photos = queued ? queued.photoIds.length
    : r.items.filter(i => i.photoId).length + reportIssues(r).filter(i => i.photoId).length;
  const f = farm(r.farmId) || { id: r.farmId };
  return {
    html: `<div class="screen">${topbar()}<main class="content">
      <div class="eyebrow">${esc(farmTitle(f))}</div>
      <div class="check">✓</div>
      <div class="h2 upper">${esc(t('day_submitted'))}</div>
      <div class="h2" style="font-size:22px">${hhmm(r.submittedAt)}</div>
      <hr>
      <div>${r.items.length} / ${r.items.length} ${esc(t('reviewed'))}<br>${photos} ${esc(photos === 1 ? t('photo_1') : t('photos_n'))}<br>
        ${esc(r.location?.verified ? t('location_verified') : r.location?.distKm != null ? t('location_far', { km: (r.location.distKm ?? 0).toFixed(1) }) : t('location_unavailable'))}</div>
      <p class="muted">${esc(t('you_are_finished'))}${r.pending ? '<br>' + esc(t('saved_offline')) : ''}</p>
      <span class="spacer"></span>
      <div class="btn" style="cursor:default">${esc(r.farmId)} ${esc(t('updated'))}</div>
      <a class="btn ghost" href="#/">${esc(t('home'))}</a>
    </main></div>`,
  };
}

// ---------------- Report a problem now (urgent, without the daily report) ----------------
export function problemView({ farmId }) {
  const u = me();
  const d = upgradeMedia(state.drafts.__problem ||= { farmId: null, category: null, stage: null, note: '', photos: [], videos: [] });
  if (farmId && farm(farmId)) d.farmId = farmId;
  const f = d.farmId && farm(d.farmId);
  const commit = () => save().then(() => window.dispatchEvent(new Event('rerender')));

  let body;
  if (!f) {
    const recent = (state.recentFarms || []).map(farm).filter(x => x && x.status !== 'cancelled');
    const rest = activeFarms().filter(x => !recent.includes(x)).sort((a, b) => a.id.localeCompare(b.id));
    const row = x => `<li data-row="${esc((x.id + ' ' + x.name + ' ' + x.region).toLowerCase())}"><button class="linkbtn rowlink" data-farm="${esc(x.id)}"
      style="text-decoration:none;color:var(--ink);width:100%;display:flex;gap:12px;align-items:center;text-align:start">
      <span style="flex:1"><strong>${esc(farmTitle(x))}</strong><br><span class="small muted">${esc(x.region)}</span></span></button></li>`;
    body = `<h1 class="h1" style="font-size:26px">${esc(t('urgent_farm'))}</h1>
      <input class="input" id="problem-search" data-search placeholder="${esc(t('search'))}" autocomplete="off">
      <ul class="list">${[...recent, ...rest].map(row).join('')}</ul>`;
  } else {
    body = `<div class="banner warn">⚠ ${esc(t('urgent_title'))}</div>
      <div class="row between"><div class="h2" style="font-size:22px">${esc(farmTitle(f))}</div>
        ${farmId ? '' : `<button class="linkbtn" data-act="changefarm">${esc(t('change'))}</button>`}</div>
      <div class="eyebrow">${esc(t('category'))}</div>
      <div class="catgrid">${CATEGORIES.map(c => `<button class="cat ${d.category === c ? 'on' : ''}" data-cat="${c}">${esc(t('cat_' + c))}</button>`).join('')}</div>
      <div class="eyebrow">${esc(t('which_stage'))} <span class="muted">(${esc(t('optional'))})</span></div>
      <div class="chips">${[null, ...STAGES.map(x => x.id)].map(x => `<button class="cat ${d.stage === x ? 'on' : ''}" data-st="${x ?? ''}" style="padding:0 14px;flex:0 0 auto">${esc(stageName(x))}</button>`).join('')}</div>
      ${mediaSection(d)}
      <textarea class="input" id="problem-note" data-note placeholder="${esc(t('describe'))}">${esc(d.note)}</textarea>
      <button class="btn warn" data-act="send" ${d.category && (d.note.trim() || d.photos.length || d.videos.length) ? '' : 'disabled'}>${esc(t('urgent_send'))}</button>`;
  }
  return {
    html: `<div class="screen">${topbar({ back: farmId ? `#/work/${farmId}` : '#/' })}<main class="content">${body}</main></div>`,
    async mount(root) {
      const on = (act, fn) => root.querySelectorAll(`[data-act=${act}]`).forEach(b => { b.onclick = fn; });
      const search = root.querySelector('[data-search]');
      if (search) search.oninput = () => {
        const q = search.value.trim().toLowerCase();
        root.querySelectorAll('[data-row]').forEach(li => { li.hidden = !!q && !li.dataset.row.includes(q); });
      };
      root.querySelectorAll('[data-farm]').forEach(b => b.onclick = () => { d.farmId = b.dataset.farm; commit(); });
      on('changefarm', () => { d.farmId = null; commit(); });
      root.querySelectorAll('[data-cat]').forEach(b => b.onclick = () => { d.category = b.dataset.cat; commit(); });
      root.querySelectorAll('[data-st]').forEach(b => b.onclick = () => { d.stage = b.dataset.st || null; commit(); });
      const note = root.querySelector('[data-note]');
      if (note) note.oninput = () => {
        d.note = note.value;
        root.querySelector('[data-act=send]').disabled = !(d.category && (d.note.trim() || d.photos.length || d.videos.length));
        save();
      };
      if (f) bindMedia(root, d, () => ({ farmId: d.farmId, stage: d.stage, progress: null, kind: 'issue' }), commit);
      on('send', async () => {
        const online = navigator.onLine;
        await queueIssue(d.farmId, { category: d.category, stage: d.stage, note: d.note.trim(), photoId: d.photos[0] || null, lang: getLang() }, [...d.photos.slice(1), ...d.videos]);
        delete state.drafts.__problem;
        await save();
        toast(online ? t('urgent_sent') : t('urgent_queued'));
        go(farmId ? `#/work/${farmId}` : '#/');
      });
      await hydratePhotos(root);
    },
  };
}

// ---------- General report: not about one farm (transport, warehouse, team, safety…) ----------
export function generalView() {
  const d = upgradeMedia(state.drafts.__general ||= { note: '', photos: [], videos: [] });
  const commit = () => save().then(() => window.dispatchEvent(new Event('rerender')));
  const back = isMgr(me()) ? '#/manage' : '#/';
  const ready = () => !!d.note.trim();
  return {
    html: `<div class="screen">${topbar({ back })}<main class="content">
      <div class="eyebrow">📝 ${esc(t('general_report'))}</div>
      <h1 class="h1" style="font-size:26px">${esc(t('general_title'))}</h1>
      <p class="muted" style="margin:0">${esc(t('general_hint'))}</p>
      <textarea class="input" id="general-note" data-note rows="6" style="min-height:160px" placeholder="${esc(t('general_placeholder'))}">${esc(d.note)}</textarea>
      ${mediaSection(d)}
      <button class="btn" data-act="send" ${ready() ? '' : 'disabled'}>${esc(t('send'))}</button>
    </main></div>`,
    async mount(root) {
      const note = root.querySelector('[data-note]');
      note.oninput = () => { d.note = note.value; root.querySelector('[data-act=send]').disabled = !ready(); save(); };
      bindMedia(root, d, () => ({ farmId: null, stage: null, progress: null, kind: 'issue' }), commit);
      root.querySelector('[data-act=send]').onclick = async () => {
        const online = navigator.onLine;
        await queueGeneral({ note: d.note.trim(), photoId: d.photos[0] || null, extraIds: [...d.photos.slice(1), ...d.videos] });
        delete state.drafts.__general;
        await save();
        toast(online ? t('general_sent') : t('urgent_queued'));
        go(back);
      };
      await hydratePhotos(root);
    },
  };
}
