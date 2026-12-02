// Farm Handover: a guided checklist (one task at a time), evidence per system, review, submission, and the portal.
// The draft is shared per farm: every answer and note is saved on the phone at once and merged on the server when there is signal.
import { getLang, t as tApp } from './i18n.js';
import { SECTIONS, ITEMS } from './handover-data.js';
import { T } from './handover-text.js';
import { state, me, farm, user, isMgr, sb, newId, VIDEO_MAX_MB, activeFarms } from './store.js';
import { kvGet, kvSet, putPhoto, getPhoto } from './db.js';
import { byFarmCode, byRegion, dateKey, ddmmyyyy } from './data.js';
import { esc, ICONS, topbar, toast, fail, farmTitle, progressBar, pickPhotos, pickVideo, timeLabel } from './ui.js';
import { mgrNav } from './manage.js';
import { HANDOVER_AI_FUNCTION } from './config.js';

export const h = (k, v) => { let s = (T[getLang()] || {})[k] ?? T.en[k] ?? k; for (const x in v || {}) s = s.replace(`{${x}}`, v[x]); return s; };
// Printed at the end of every report (EN + PT), and under the report on screen.
export const DISCLAIMER = {
  en: 'This report was generated automatically by the GAZI FIELD system, based on data collected and reported from the field, and reflects the information held in the system at the time it was generated. The information presented is subject to the completeness of the data and the accuracy of the reports received, and the generation of this report does not constitute independent verification of their correctness or completeness. E&OE.',
  pt: 'Este relatório foi gerado automaticamente pelo sistema GAZI FIELD, com base em dados recolhidos e comunicados a partir do terreno, e reflecte a informação existente no sistema à data da sua emissão. A informação apresentada está sujeita à integridade dos dados e à exactidão dos relatos recebidos, e a emissão deste relatório não constitui verificação independente da sua exactidão ou integridade. Salvo erro ou omissão (S.E.O.).',
};
const L = o => o[getLang()] || o.en;
// The client's pages: read only, published reports only, whoever is looking.
const asClient = () => me().role === 'client' || location.hash.startsWith('#/client/');
const onPage = () => /^#\/(client\/)?handover/.test(location.hash);
const rerender = () => window.dispatchEvent(new Event('rerender'));
// The stored ids follow the client's document (3.1…11.12); people see them numbered from 1.
export const num = id => String(id).replace(/^\d+/, n => +n - 2);
const sectionOf = id => SECTIONS.find(s => String(s.id) === String(id).split('.')[0]);

// ---------------- data on the phone ----------------
let uid = null;
let S = { recs: {}, rows: [], media: [], policy: null, can: false, error: null };
const key = () => `handover:${uid}`;
async function load() {
  if (uid === me()?.id) return;
  uid = me().id;
  S = Object.assign({ recs: {}, rows: [], media: [], policy: null, can: false, error: null }, await kvGet(key()).catch(() => null));
}
const persist = () => (uid ? kvSet(key(), S) : Promise.resolve());
const policy = () => ({ ...(S.policy || {}) });
const liveNotes = r => Object.entries(r.notes || {}).filter(([, n]) => !n.removed);
const notesFor = (r, ref) => liveNotes(r).filter(([, n]) => n.ref === ref);
const mediaOf = (r, section, kind) => (r.media || []).filter(m => m.section === String(section) && (!kind || m.kind === kind));

function newRec(f) {
  return { id: newId(), farmId: f.id, version: 1, status: 'draft', synced: false, media: [], answers: {}, notes: {}, dirty: { d: {}, a: {}, n: {} }, pos: 0,
    details: { project_no: policy().project_nos?.[f.region] || '', project: `${state.project.name}, ${f.region}`, beneficiary: f.name || '', date: dateKey() } };
}
// What the phone still has to send wins over what the server says; everything else comes from the server.
function mergeRow(r, row) {
  const pick = (mine, theirs, dirty) => { const o = { ...theirs }; for (const k in mine) if (k in dirty || !(k in o)) o[k] = mine[k]; return o; };
  Object.assign(r, { version: row.version, status: row.status, review: row.review, submittedAt: row.submitted_at, submittedBy: row.submitted_by,
    details: pick(r.details, row.details, r.dirty.d), answers: pick(r.answers, row.answers, r.dirty.a), notes: pick(r.notes, row.notes, r.dirty.n) });
}
const setDetail = (r, k, v) => { r.details[k] = v; r.dirty.d[k] = v; };
const setAnswer = (r, id, v) => { const a = { v, at: Math.max(Date.now(), (r.answers[id]?.at || 0) + 1), by: uid }; r.answers[id] = a; r.dirty.a[id] = a; };
const setNote = (r, id, n) => { const x = { ...r.notes[id], ...n, at: Math.max(Date.now(), (r.notes[id]?.at || 0) + 1) }; x.by ||= uid; r.notes[id] = x; r.dirty.n[id] = x; };

// ---------------- sync ----------------
let busy = null;
export const handoverSync = () => (busy ||= run().finally(() => { busy = null; }));
async function run() {
  if (!me() || !sb) return;
  await load();
  if (!navigator.onLine) return;
  const ask = async p => { const { data, error } = await p; if (error) throw error; return data; };
  const before = JSON.stringify(S);
  try {
    await sb.auth.getSession();
    if (me().role === 'client') {
      S.rows = await ask(sb.rpc('handover_portal'));
    } else {
      for (const r of Object.values(S.recs)) {
        try { await push(r, ask); } catch (e) { if (e instanceof TypeError || /fetch|network/i.test(e.message)) throw e; r.error = e.message; }
      }
      S.policy = (await ask(sb.from('handover_policy').select('*')))[0] || null;
      S.can = await ask(sb.rpc('handover_can_approve'));
      S.rows = await ask(sb.from('handovers').select('*'));
      S.media = await ask(sb.from('handover_media').select('*'));
      for (const r of Object.values(S.recs)) {
        const row = S.rows.find(x => x.id === r.id);
        if (row) mergeRow(r, row);
        if (r.synced) r.media = [...S.media.filter(m => m.handover_id === r.id).map(m => ({ id: m.id, section: m.section, kind: m.kind, path: m.path, by: m.user_id })), ...r.media.filter(m => m.pending)];
        if (row && row.status !== 'draft' && !r.media.some(m => m.pending)) delete S.recs[r.farmId];
      }
    }
    S.error = null;
  } catch (e) { S.error = e.message; }
  await persist();
  if (JSON.stringify(S) !== before && onPage()) rerender();
}
async function push(r, ask) {
  r.error = null;
  if (!r.synced) {
    const row = await ask(sb.rpc('handover_open', { p_id: r.id, p_farm: r.farmId }));
    r.id = row.id; r.synced = true;
    mergeRow(r, row);
    for (const k in r.details) if (!(k in row.details)) r.dirty.d[k] = r.details[k];
    await persist();
  }
  const sent = JSON.parse(JSON.stringify(r.dirty));
  if (Object.values(sent).some(o => Object.keys(o).length)) {
    const row = await ask(sb.rpc('handover_save', { p_id: r.id, p_details: sent.d, p_answers: sent.a, p_notes: sent.n }));
    for (const k in sent.d) if (r.dirty.d[k] === sent.d[k]) delete r.dirty.d[k];
    for (const g of ['a', 'n']) for (const k in sent[g]) if (r.dirty[g][k]?.at === sent[g][k].at) delete r.dirty[g][k];
    mergeRow(r, row);
    await persist();
  }
  for (const m of r.media.filter(x => x.pending && !x.raw && !x.big)) {
    const f = await getPhoto(m.id);
    if (!f) { r.media = r.media.filter(x => x !== m); continue; }
    const up = await sb.storage.from('photos').upload(m.path, f.blob, { contentType: f.blob.type || 'image/jpeg', upsert: false });
    if (up.error && !/exists|duplicate/i.test(up.error.message)) throw up.error;
    const { error } = await sb.from('handover_media').insert({ id: m.id, handover_id: r.id, section: m.section, kind: m.kind, path: m.path, taken_at: new Date(m.at).toISOString() });
    if (error && error.code !== '23505') throw error;
    delete m.pending;                       // only now is it really on the server
    await persist();
  }
  if (r.submitWanted && !r.media.some(m => m.pending)) {      // everything is on the server before it is submitted
    try { mergeRow(r, await ask(sb.rpc('handover_submit', { p_id: r.id }))); r.submitWanted = false; } catch (e) {
      if (/INCOMPLETE|READ_ONLY|Not allowed/.test(e.message)) r.submitWanted = false;
      throw e;
    }
  }
}
window.addEventListener('online', handoverSync);
setInterval(() => { if (me() && document.visibilityState === 'visible' && (onPage() || Object.keys(S.recs).length)) handoverSync(); }, 20e3);
// While someone is typing, the screen is left alone.
const commit = () => persist().then(() => { if (!['TEXTAREA', 'INPUT'].includes(document.activeElement?.tagName) || document.activeElement.type === 'checkbox') rerender(); handoverSync(); });

// ---------------- media ----------------
const urls = new Map();
async function shrink(file) {                 // photos only: at most 1600 px, so they upload on weak signal
  const bmp = await createImageBitmap(file, { imageOrientation: 'from-image' });
  const k = Math.min(1, 1600 / Math.max(bmp.width, bmp.height)), c = document.createElement('canvas');
  c.width = Math.round(bmp.width * k); c.height = Math.round(bmp.height * k);
  c.getContext('2d').drawImage(bmp, 0, 0, c.width, c.height);
  return new Promise(ok => c.toBlob(ok, 'image/jpeg', .82));
}
const extOf = type => (/quicktime/.test(type) ? 'mov' : /webm/.test(type) ? 'webm' : /ogg/.test(type) ? 'ogg' : 'mp4');
async function addMedia(r, section, kind, file) {
  const blob = kind === 'photo' ? await shrink(file) : file, id = newId();
  const m = { id, section: String(section), kind, at: Date.now(), by: uid, pending: true, path: `${r.farmId}/ho-${id}.${kind === 'photo' ? 'jpg' : extOf((blob.type || '').split(';')[0])}` };
  await putPhoto({ id, blob });                // safe on the phone first; a video is made smaller afterwards
  if (kind === 'video') m.raw = true;
  r.media.push(m);
  return id;
}
// ---------------- video: at most 1280 px and about 2 Mbit/s, in the background, one at a time ----------------
let actx = null;
const primeAudio = () => { try { actx ||= new AudioContext(); actx.resume(); } catch { /* the original is kept */ } };   // needs the person's tap
export async function compressVideo(file, onPct = () => {}) {
  if (!window.MediaRecorder || !HTMLCanvasElement.prototype.captureStream) return file;
  const type = ['video/mp4;codecs=avc1.42E01F,mp4a.40.2', 'video/mp4', 'video/webm;codecs=vp8,opus', 'video/webm'].find(x => MediaRecorder.isTypeSupported(x));
  const v = document.createElement('video'), url = URL.createObjectURL(file); let timer, rec, src;
  v.playsInline = true; v.preload = 'auto'; v.src = url;
  v.style.cssText = 'position:fixed;width:1px;height:1px;opacity:0;pointer-events:none'; document.body.append(v);
  try {
    await new Promise((ok, no) => { v.onloadedmetadata = ok; v.onerror = () => no(new Error('video')); setTimeout(() => no(new Error('slow')), 10e3); });
    if (!type || !isFinite(v.duration) || file.size * 8 / v.duration < 2.6e6) return file;      // already small
    if (actx?.state !== 'running') return file;                                                    // without it the sound would be lost
    const k = Math.min(1, 1280 / Math.max(v.videoWidth, v.videoHeight)), c = document.createElement('canvas');
    c.width = Math.round(v.videoWidth * k / 2) * 2; c.height = Math.round(v.videoHeight * k / 2) * 2;
    const g = c.getContext('2d'), out = c.captureStream(25), dest = actx.createMediaStreamDestination(), parts = [];
    src = actx.createMediaElementSource(v); src.connect(dest); out.addTrack(dest.stream.getAudioTracks()[0]);
    rec = new MediaRecorder(out, { mimeType: type, videoBitsPerSecond: 2e6, audioBitsPerSecond: 64e3 }); rec.ondataavailable = e => e.data.size && parts.push(e.data);
    const done = new Promise(ok => { rec.onstop = ok; });
    await new Promise((ok, no) => {
      let last = -1, still = 0;
      const stop = why => no(new Error(why));
      timer = setInterval(() => {
        if (document.visibilityState === 'hidden') return stop('hidden');                        // a half video is never kept
        g.drawImage(v, 0, 0, c.width, c.height);
        if (v.currentTime === last) { if (++still > 250) stop('stuck'); } else { still = 0; last = v.currentTime; onPct(Math.round(last / v.duration * 100)); }
      }, 40);
      v.onended = ok; v.onerror = () => stop('video'); rec.start(1000); v.play().catch(no);
    });
    clearInterval(timer); rec.stop(); await done;
    const blob = new Blob(parts, { type: type.split(';')[0] });
    if (blob.size < 1000 || blob.size > file.size * .9) return file;
    return blob;
  } catch { return file; } finally {
    clearInterval(timer); if (rec?.state === 'recording') rec.stop(); src?.disconnect(); v.pause(); v.removeAttribute('src'); v.remove(); URL.revokeObjectURL(url);
  }
}
let working = null;
async function prepareVideos() {
  if (working) return;
  for (;;) {
    let r, m;
    for (const x of Object.values(S.recs)) { m = x.media.find(y => y.raw); if (m) { r = x; break; } }
    if (!m) return;
    working = m.id;
    try {
      const rec = await getPhoto(m.id);
      const show = n => document.querySelectorAll(`[data-pct="${m.id}"]`).forEach(e => { e.textContent = h('making_small', { n }); });
      const blob = rec && await compressVideo(rec.blob, show);
      // written before it is marked ready, so an interruption only repeats the work
      if (blob && blob !== rec.blob) { await putPhoto({ id: m.id, blob }); m.path = `${r.farmId}/ho-${m.id}.${extOf(blob.type)}`; urls.delete(m.id); }
      if (blob && blob.size > VIDEO_MAX_MB * 1048576) m.big = true;
    } catch (e) { r.error = e.message; }
    delete m.raw; working = null;
    await commit();
  }
}
async function removeMedia(r, id) {
  const m = r.media.find(x => x.id === id);
  if (m && !m.pending) { const { error } = await sb.from('handover_media').delete().eq('id', id); if (error) throw error; }
  r.media = r.media.filter(x => x.id !== id);
}
export async function mediaUrl(m) {
  if (urls.has(m.id)) return urls.get(m.id);
  const b = await mediaBlob(m, m.kind === 'photo');
  let u = b && URL.createObjectURL(b);
  if (!u && m.path) u = (await sb.storage.from('photos').createSignedUrl(m.path, 6 * 3600)).data?.signedUrl;
  if (u) urls.set(m.id, u);
  return u;
}
export async function mediaBlob(m, fetchIt = true) {
  const rec = await getPhoto(m.id).catch(() => null);
  if (rec) return rec.blob;
  if (!fetchIt) return null;
  const { data } = await sb.storage.from('photos').download(m.path);
  if (data && m.kind === 'photo') await putPhoto({ id: m.id, blob: data }).catch(() => {});
  return data;
}
const mediaTile = (m, { remove = false, download = false } = {}) => `<div class="ho-media">
  ${m.kind === 'photo' ? `<img data-ho="${m.id}" alt="">` : m.kind === 'video' ? `<video data-ho="${m.id}" controls playsinline preload="metadata"></video>` : `<audio data-ho="${m.id}" controls></audio>`}
  <div class="row between small">${m.big ? `<span class="tag warn">${esc(h('vid_big'))}</span>` : m.raw ? `<span class="tag amber" data-pct="${m.id}">${esc(h('making_small', { n: 0 }))}</span>` : m.pending ? `<span class="tag amber">${esc(h('waiting_up'))}</span>` : remove ? `<span class="tag ok">✓ ${esc(h('saved'))}</span>` : '<span></span>'}
    ${remove ? `<button class="linkbtn" data-rm="${m.id}">${esc(h('remove'))}</button>` : ''}${download ? `<button class="linkbtn" data-dl="${m.id}">${esc(h('download'))}</button>` : ''}</div></div>`;
async function hydrate(root, list) {
  for (const el of root.querySelectorAll('[data-ho]')) {
    const m = list.find(x => x.id === el.dataset.ho), u = m && await mediaUrl(m).catch(() => null);
    if (u) el.src = u;
    if (u && el.tagName === 'IMG') el.onclick = () => window.open(u, '_blank');
  }
}
export function saveBlob(blob, name) { const a = document.createElement('a'); a.href = URL.createObjectURL(blob); a.download = name; a.click(); }

// ---------------- steps ----------------
const STEPS = [{ k: 'details' }];
for (const s of SECTIONS) for (const i of s.items) {
  STEPS.push({ k: 'check', s, i });
  for (const k of ['photo', 'video']) if (i.ev?.[k]) STEPS.push({ k, s, i, n: i.ev[k].n });     // what the checklist asks for this check
}
STEPS.push({ k: 'review' });
// Photos and videos still missing, per check. Same rule as handover_short on the server. Photos taken for a whole system
// by older versions of the app count for that system's checks, in order.
export function short(x, ans = x.answers, hide = []) {
  const out = [], ok = m => !hide.includes(m.id) && !m.big, media = x.media || [];
  for (const s of SECTIONS) for (const k of ['photo', 'video']) {
    let pool = media.filter(m => m.section === String(s.id) && m.kind === k && ok(m)).length;
    for (const i of s.items) {
      const n = i.ev?.[k]?.n; if (!n || ans[i.id]?.v === 'na') continue;
      let d = Math.max(0, n - media.filter(m => m.section === i.id && m.kind === k && ok(m)).length);
      const use = Math.min(d, pool); pool -= use; d -= use;
      if (d > 0) out.push({ ref: k[0] + i.id, old: k[0] + s.id, s, i, k, need: n, have: n - d });
    }
  }
  return out;
}
// The same rules the server applies (handover_missing): what still has to be done, in order, with the step to jump to.
export function missing(r) {
  const out = [], noteOk = ref => notesFor(r, ref).some(([, n]) => (n.text || '').trim() || (n.audio && r.media.some(m => m.id === n.audio)));
  const sh = short(r);
  STEPS.forEach((st, idx) => {
    if (st.k === 'details' && !r.details.date) out.push({ idx, text: h('date') });
    if (st.k === 'check') {
      const v = r.answers[st.i.id]?.v;
      if (!v) out.push({ idx, text: `${L(st.s.name)}: ${L(st.i.q)}` });
      else if (v !== 'yes' && !noteOk(st.i.id)) out.push({ idx, text: `${h('needs_reason')}: ${L(st.i.q)}` });
    }
    if (st.k === 'photo' || st.k === 'video') {
      const g = sh.find(e => e.ref === st.k[0] + st.i.id);
      if (g && !noteOk(g.ref) && !noteOk(g.old)) out.push({ idx, text: `${num(st.i.id)} ${L(st.s.name)}: ${h('no_' + st.k)} (${h('n_of', { have: g.have, n: g.need })})` });
    }
  });
  for (const m of r.media.filter(x => x.big)) {
    const i = STEPS.findIndex(x => x.k === m.kind && (x.i?.id === m.section || String(x.s?.id) === m.section));
    out.push({ idx: i < 0 ? STEPS.length - 1 : i, text: h('vid_big') });
  }
  return out;
}
// How far the handover is: checks still to answer, and systems where nothing at all is missing.
export function progress(r) {
  const miss = missing(r), left = s => miss.filter(m => STEPS[m.idx].s === s);
  return { left: 61 - answered(r), done: SECTIONS.filter(s => !left(s).length).length, systems: SECTIONS.map(s => ({ s, left: left(s).length, idx: left(s)[0]?.idx ?? STEPS.findIndex(x => x.s === s) })) };
}
const progressText = r => { const p = progress(r); return `${h('checks_left', { n: p.left })} · ${h('systems_done', { n: p.done })}`; };
const asRec = row => ({ ...row, media: S.media.filter(m => m.handover_id === row.id) });
const answered = r => ITEMS.filter(i => r.answers[i.id]?.v).length;
export const unresolved = r => ITEMS.filter(i => ['no', 'nt'].includes(r.answers[i.id]?.v));
export const STATUS_CLS = { draft: 'amber', submitted: 'blue', full: 'ok', partial: 'warn', reservations: 'warn', blocked: 'warn' };
const statusTag = s => `<span class="tag ${STATUS_CLS[s] || ''}">${esc(h('st_' + s))}</span>`;

// ---------------- choose the farm ----------------
export async function handoverHomeView() {
  await load(); handoverSync();
  const latest = id => S.rows.filter(x => x.farm_id === id).sort((a, b) => b.version - a.version)[0];
  const item = f => {
    const r = S.recs[f.id], row = latest(f.id), st = r ? r.status : row?.status;
    return `<li data-row="${esc(`${f.id} ${f.name} ${f.region}`.toLowerCase())}"><a class="rowlink" href="${st && st !== 'draft' ? `#/handovers/${row?.id || r.id}` : `#/handover/${esc(f.id)}`}">
      <div style="flex:1;min-width:0"><div class="strong">${esc(farmTitle(f))}</div><div class="small muted">${esc(f.region)}${st === 'draft' ? ` · ${esc(progressText(r || asRec(row)))}` : ''}</div></div>
      <span class="r">${st ? statusTag(st) : `<span class="tag">${esc(h('st_none'))}</span>`}</span></a></li>`;
  };
  const farms = activeFarms().sort(byFarmCode), going = farms.filter(f => S.recs[f.id]?.status === 'draft' || latest(f.id)?.status === 'draft');
  return {
    html: `<div class="screen">${topbar({ back: isMgr(me()) ? '#/handovers' : '#/' })}<main class="content">
      <div class="eyebrow teal">🤝 ${esc(h('handover'))}</div><h1 class="h1">${esc(h('which_farm'))}</h1>
      <input class="input" data-q placeholder="${esc(tApp('search'))}" autocomplete="off">
      ${going.length ? `<div class="eyebrow">${esc(h('continue_draft'))}</div><ul class="list">${going.map(item).join('')}</ul>` : ''}
      <div class="eyebrow muted">${esc(h('all_farms'))}</div><ul class="list">${farms.filter(f => !going.includes(f)).map(item).join('')}</ul>
      ${S.error ? `<div class="small" style="color:var(--red)">${esc(h('sync_later'))}</div>` : ''}
    </main></div>`,
    mount(root) {
      const q = root.querySelector('[data-q]');
      q.oninput = () => root.querySelectorAll('[data-row]').forEach(li => { li.hidden = !li.dataset.row.includes(q.value.trim().toLowerCase()); });
    },
  };
}

// ---------------- the guided checklist ----------------
let recorder = null;
export async function handoverFlowView({ farmId }) {
  await load();
  const f = farm(farmId);
  if (!f) { location.hash = '#/handover'; return { html: '' }; }
  let r = S.recs[farmId];
  const rows = S.rows.filter(x => x.farm_id === farmId).sort((a, b) => b.version - a.version);
  // Already handed over: show the receipt. A corrected version is only started by management, on purpose.
  if (!r && rows[0] && rows[0].status !== 'draft') return receipt({ status: rows[0].status, submittedAt: rows[0].submitted_at, media: [] }, f);
  if (!r) {
    r = S.recs[farmId] = newRec(f);
    const row = S.rows.find(x => x.farm_id === farmId && x.status === 'draft');
    if (row) {
      Object.assign(r, { id: row.id, synced: true, details: {}, answers: {}, notes: {} }); mergeRow(r, row);
      r.media = S.media.filter(m => m.handover_id === row.id).map(m => ({ id: m.id, section: m.section, kind: m.kind, path: m.path, by: m.user_id }));
    }
    await persist(); handoverSync();
  }
  if (r.status !== 'draft' || r.submitWanted) return receipt(r, f);
  const idx = Math.min(r.pos || 0, STEPS.length - 1), st = STEPS[idx];
  const people = [...new Set([...Object.values(r.answers).map(a => a.by), ...r.media.map(m => m.by)])].filter(x => x && x !== uid).map(x => user(x)?.name).filter(Boolean);
  const canSkip = st.k === 'photo' || st.k === 'video';
  const ref = st.k === 'check' ? st.i.id : canSkip ? st.k[0] + st.i.id : 'general';
  const ans = st.k === 'check' ? r.answers[st.i.id]?.v : null;
  // older drafts: photos taken for the whole system are shown at that system's first photo (or video) step
  const first = canSkip && STEPS.find(x => x.k === st.k && x.s === st.s) === st;
  const notes = canSkip ? [...notesFor(r, ref), ...notesFor(r, st.k[0] + st.s.id)] : notesFor(r, ref);
  const list = canSkip ? [...mediaOf(r, st.i.id, st.k), ...(first ? mediaOf(r, st.s.id, st.k) : [])] : [];
  const gap = canSkip && short(r).find(e => e.ref === ref), na = canSkip && r.answers[st.i.id]?.v === 'na';
  const needsWhy = ans && ans !== 'yes';
  const isReason = needsWhy || (canSkip && gap && notes.length);

  const noteBox = `<div class="stack ho-note">${needsWhy ? `<div class="strong">${esc(h('tell_why'))}</div>` : ''}
    ${notes.map(([id, n]) => `<div class="card flat stack" style="gap:6px;padding:12px" data-note="${id}">
      ${n.audio ? r.media.filter(m => m.id === n.audio).map(m => mediaTile(m)).join('') : ''}
      <textarea class="input" data-text="${id}" placeholder="${esc(h('write_here'))}" dir="auto">${esc(n.text || '')}</textarea>
      ${HANDOVER_AI_FUNCTION ? `<button class="btn ghost xs" data-ai="${id}">${esc(h('make_english'))}</button>` : ''}
      ${n.en != null ? `<div class="small muted">${esc(h('english_text'))}</div><textarea class="input" data-en="${id}" dir="ltr">${esc(n.en)}</textarea>
        ${n.back ? `<div class="small" dir="auto">${esc(h('means'))} ${esc(n.back)}</div>` : ''}
        <label class="row small"><input type="checkbox" data-ok="${id}" ${n.ok ? 'checked' : ''}> ${esc(h('approve_en'))}</label>` : ''}
      <button class="linkbtn" data-rmnote="${id}" style="align-self:flex-start">${esc(h('remove'))}</button></div>`).join('')}
    ${recorder ? `<button class="btn warn sm" data-act="stoprec">■ ${esc(h('stop'))}</button>` : `<div class="btn-row">
      <button class="btn ghost sm" style="width:100%" data-act="rec">🎤 ${esc(h('voice'))}</button><button class="btn ghost sm" style="width:100%" data-act="type">✎ ${esc(h('type'))}</button></div>`}</div>`;

  let body = '';
  if (st.k === 'details') body = `<div class="h2">${esc(farmTitle(f))}</div><div class="eyebrow">${esc(h('confirm_details'))}</div>
      <div class="kv small"><b>${esc(h('project_no'))}</b><span>${esc(r.details.project_no)}</span><b>${esc(h('project'))}</b><span>${esc(r.details.project)}</span><b>${esc(h('farm_no'))}</b><span>${esc(f.id)}</span></div>
      <div class="form"><label>${esc(h('beneficiary'))}<input class="input" data-d="beneficiary" value="${esc(r.details.beneficiary || '')}"></label>
      <label>${esc(h('date'))}<input class="input" type="date" data-d="date" max="${dateKey()}" value="${esc(r.details.date || '')}"></label></div>`;
  if (st.k === 'check') body = `<p class="ho-q">${esc(L(st.i.q))}</p>
      <div class="ho-ans">${['yes', 'no', 'na'].map(v => `<button class="ho-btn ${v} ${ans === v ? 'on' : ''}" data-v="${v}">${esc(h(v))}</button>`).join('')}</div>
      <button class="linkbtn" data-v="nt" style="${ans === 'nt' ? 'font-weight:800' : ''}">${ans === 'nt' ? '✓ ' : ''}${esc(h('cant'))}</button>
      ${needsWhy || notes.length ? noteBox : `<button class="linkbtn" data-act="type" style="align-self:flex-start">+ ${esc(h('add_note'))}</button>`}
      <details class="small"><summary class="linkbtn">${esc(h('original'))}</summary><div class="card flat" style="padding:12px"><p style="margin:0 0 6px"><b>${num(st.i.id)}</b> ${esc(st.i.en)}</p><p style="margin:0" class="muted">${esc(st.i.pt)}</p></div></details>`;
  if (canSkip) body = `<div class="row" style="gap:10px"><span class="ho-ic">${st.k === 'photo' ? '📷' : '🎬'}</span><span class="ho-need ${gap ? '' : 'ok'}">${esc(h('n_of', { have: st.n - (gap ? st.n - gap.have : 0), n: st.n }))}</span></div>
      <p class="ho-q sm">${esc(L(st.i.ev[st.k]))}</p><div class="small muted">${num(st.i.id)} · ${esc(L(st.i.q))}</div>${na ? `<div class="card flat small">${esc(h('not_needed'))}</div>` : ''}
      <button class="btn" data-act="cap">${ICONS.camera} ${esc(h(st.k === 'photo' ? (list.length ? 'take_more' : 'take_photo') : 'take_video'))}</button>
      <button class="btn ghost sm" style="width:100%" data-act="gal">${esc(h('from_phone'))}</button>
      ${st.k === 'photo' ? `<div class="small">${list.length > 1 ? `<b>${esc(h('n_photos', { n: list.length }))}</b> · ` : ''}${esc(h('more_hint'))}</div>` : ''}
      ${list.length ? `<div class="ho-grid">${list.map(m => mediaTile(m, { remove: true })).join('')}</div>` : ''}
      ${gap ? (notes.length ? noteBox : `<button class="linkbtn" data-act="type">${esc(h('cant_task'))}</button>`) : notes.length ? noteBox : ''}
      <div class="small muted">${esc(h('safety'))}</div>`;
  if (st.k === 'review') {
    const miss = missing(r), open = unresolved(r), wait = r.media.filter(m => m.pending).length, na = ITEMS.filter(i => r.answers[i.id]?.v === 'na');
    body = `<div class="h2">${esc(h('review'))}</div><div class="grid" style="grid-template-columns:repeat(3,1fr)"><div class="kpi center" style="min-height:80px;padding:12px 6px"><span class="v" style="font-size:30px">${answered(r)}/61</span><span class="small">${esc(h('answers'))}</span></div>
      <div class="kpi center" style="min-height:80px"><span class="v" style="font-size:30px">${r.media.filter(m => m.kind === 'photo').length}</span><span class="small">${esc(h('photos'))}</span></div>
      <div class="kpi center" style="min-height:80px"><span class="v" style="font-size:30px">${r.media.filter(m => m.kind === 'video').length}</span><span class="small">${esc(h('videos'))}</span></div></div>
      <div class="ho-sys">${progress(r).systems.map(x => `<button class="${x.left ? '' : 'done'}" data-go="${x.idx}"><span>${esc(L(x.s.name))}</span><b>${x.left ? x.left : '✓'}</b></button>`).join('')}</div>
      ${miss.length ? `<div class="strong">${esc(h('still_missing', { n: miss.length }))}</div><ul class="list ho-miss">${miss.map(m => `<li><button class="linkbtn" data-go="${m.idx}">${esc(m.text)}</button></li>`).join('')}</ul>`
        : `<div class="card flat" style="background:#dcefe2">✓ ${esc(h('all_there'))}</div>`}
      ${open.length || na.length ? `<div class="strong">${esc(h('exceptions'))}</div><ul class="list">${[...open, ...na].map(i => `<li><span class="tag ${r.answers[i.id].v === 'na' ? '' : 'warn'}">${esc(h(r.answers[i.id].v))}</span>
        <button class="linkbtn" style="text-align:start" data-go="${STEPS.findIndex(x => x.i === i)}">${esc(L(i.q))}</button></li>`).join('')}</ul>` : ''}
      <div class="strong">${esc(h('general_notes'))}</div>${noteBox}
      <div class="btn-row"><button class="btn ghost sm" style="width:100%" data-act="gcam">📷 ${esc(h('add_photos'))}</button><button class="btn ghost sm" style="width:100%" data-act="gvid">🎬 ${esc(h('add_videos'))}</button></div>
      <div class="ho-grid">${mediaOf(r, 'general').filter(m => m.kind !== 'audio').map(m => mediaTile(m, { remove: true })).join('')}</div>
      ${wait ? `<div class="small"><span class="tag amber">${esc(h('uploads_wait', { n: wait }))}</span></div>` : ''}${r.error ? `<div class="small" style="color:var(--red)">${esc(r.error)}</div>` : ''}`;
  }
  const canNext = st.k === 'check' ? ans && (!needsWhy || notes.some(([, n]) => (n.text || '').trim() || n.audio)) : canSkip ? !gap || isReason || na : true;
  const secIdx = st.s ? SECTIONS.indexOf(st.s) + 1 : 0;
  return {
    html: `<div class="screen"><header class="topbar"><a class="iconbtn flip" href="#/handover" aria-label="${esc(tApp('back'))}">${ICONS.close}</a><span class="brand">${esc(f.id)}</span><span class="muted small" style="overflow:hidden;text-overflow:ellipsis;white-space:nowrap">${esc(f.name || '')}</span><span class="grow"></span>
        <button class="btn ghost xs" data-act="toreview">${esc(h('review'))}</button></header>
      <div class="flowbar"><i style="width:${answered(r) / 61 * 100}%"></i></div><div class="small muted ho-prog" data-progress>${esc(progressText(r))}</div>
      <main class="content">
        ${st.s ? `<div class="row between"><span class="stepcount">${secIdx} / 9 · ${esc(L(st.s.name).toUpperCase())}</span><span class="small muted">${st.i ? `${num(st.i.id)}${st.k === 'check' ? ` · ${st.s.items.indexOf(st.i) + 1} / ${st.s.items.length}` : ''}` : ''}</span></div>` : ''}
        ${people.length && st.k === 'details' ? `<div class="small muted">👥 ${esc(h('with'))} ${esc(people.join(', '))}</div>` : ''}
        ${body}<span class="spacer"></span>
        ${st.k === 'review' ? `<button class="btn" data-act="submit" ${missing(r).length ? 'disabled' : ''}>${esc(h('submit'))}</button>` : ''}
        <div class="btn-row">${idx ? `<button class="btn ghost" data-act="prev">${esc(h('back'))}</button>` : '<span></span>'}
          ${st.k !== 'review' ? `<button class="btn" data-act="next" ${canNext ? '' : 'disabled'}>${esc(h('next'))}</button>` : '<span></span>'}</div>
        ${st.k !== 'review' && !canNext ? `<button class="linkbtn muted" data-act="later">${esc(h('later'))}</button>` : ''}
      </main></div>`,
    async mount(root) {
      const on = (a, fn) => root.querySelectorAll(`[data-act=${a}]`).forEach(b => { b.onclick = () => Promise.resolve(fn()).catch(fail); });
      const go = i => { document.activeElement?.blur(); r.pos = i; window.scrollTo(0, 0); return commit(); };
      on('prev', () => go(idx - 1)); on('next', () => go(idx + 1)); on('later', () => go(idx + 1)); on('toreview', () => go(STEPS.length - 1));
      root.querySelectorAll('[data-go]').forEach(b => { b.onclick = () => go(+b.dataset.go); });
      root.querySelectorAll('[data-d]').forEach(i => { i.oninput = () => { setDetail(r, i.dataset.d, i.value); persist(); }; });
      root.querySelectorAll('[data-v]').forEach(b => { b.onclick = () => {
        setAnswer(r, st.i.id, b.dataset.v);
        if (b.dataset.v !== 'yes' && !notes.length) setNote(r, newId(), { ref, text: '', lang: getLang(), en: null, ok: false });
        commit();
      }; });
      const section = canSkip ? st.i.id : st.s ? st.s.id : 'general';
      const photos = async cam => { for (const x of await pickPhotos(cam)) await addMedia(r, section, 'photo', x); return commit(); };
      const video = async cam => { primeAudio(); const x = await pickVideo(cam); if (!x) return; await addMedia(r, section, 'video', x); await commit(); prepareVideos().catch(fail); };
      on('cap', () => (st.k === 'photo' ? photos(true) : video(true))); on('gal', () => (st.k === 'photo' ? photos(false) : video(false)));
      on('gcam', () => photos(false)); on('gvid', () => video(false));
      root.querySelectorAll('[data-rm]').forEach(b => { b.onclick = () => removeMedia(r, b.dataset.rm).then(commit).catch(fail); });
      on('type', () => { setNote(r, newId(), { ref, text: '', lang: getLang(), en: null, ok: false }); return commit(); });
      root.querySelectorAll('[data-text]').forEach(x => { x.oninput = () => {
        const text = x.value, was = r.notes[x.dataset.text];
        setNote(r, x.dataset.text, { text, lang: getLang(), ok: false, en: getLang() === 'en' ? text : was.en });
        if (getLang() === 'en') setNote(r, x.dataset.text, { ok: true });
        persist();
        const nx = root.querySelector('[data-act=next]'); if (nx && (ans || canSkip)) nx.disabled = !text.trim();
      }; x.onblur = handoverSync; });
      root.querySelectorAll('[data-en]').forEach(x => { x.oninput = () => { setNote(r, x.dataset.en, { en: x.value, ok: false }); persist(); }; });
      root.querySelectorAll('[data-ok]').forEach(x => { x.onchange = () => { setNote(r, x.dataset.ok, { ok: x.checked }); commit(); }; });
      root.querySelectorAll('[data-rmnote]').forEach(b => { b.onclick = () => { setNote(r, b.dataset.rmnote, { removed: true }); commit(); }; });
      on('rec', async () => {
        const stream = await navigator.mediaDevices.getUserMedia({ audio: true }), parts = [];
        const mr = recorder = new MediaRecorder(stream);
        mr.ondataavailable = e => parts.push(e.data);
        mr.onstop = async () => {
          stream.getTracks().forEach(x => x.stop()); recorder = null;
          const audio = await addMedia(r, section, 'audio', new Blob(parts, { type: (mr.mimeType || 'audio/webm').split(';')[0] }));
          const empty = notes.find(([, n]) => !n.audio && !(n.text || '').trim());
          setNote(r, empty ? empty[0] : newId(), { ref, text: '', lang: getLang(), audio, en: null, ok: false });
          commit();
        };
        mr.start(); rerender();
      });
      on('stoprec', () => recorder?.stop());
      root.querySelectorAll('[data-ai]').forEach(b => { b.onclick = async () => {
        b.disabled = true;
        const n = r.notes[b.dataset.ai];
        await handoverSync();                    // the server reads the note and the recording from its own copy
        const { data, error } = await askAI(r.id, b.dataset.ai, n);
        if (error || !data?.english) { b.disabled = false; toast(h('ai_off')); return; }       // the note itself is never lost
        setNote(r, b.dataset.ai, { text: data.transcript || n.text, en: data.english, back: data.back || '', ok: false }); commit();
      }; });
      on('submit', () => { r.submitWanted = true; return commit(); });
      prepareVideos().catch(fail);          // a video left half-way when the app was closed
      await hydrate(root, r.media);
    },
  };
}

function receipt(r, f) {
  const sent = r.status !== 'draft', wait = r.media.filter(m => m.pending).length;
  return { html: `<div class="screen">${topbar({ back: '#/handover' })}<main class="content"><div class="eyebrow">${esc(farmTitle(f))}</div>
    <div class="check" style="color:${sent ? 'var(--ok)' : 'var(--orange)'}">${sent ? '✓' : '…'}</div><div class="h2">${esc(h(sent ? 'sent' : 'not_sent_yet'))}</div>
    <p class="muted">${esc(h(sent ? 'sent_note' : 'sending_note'))}</p>${sent ? `<div>${statusTag(r.status)} ${esc(timeLabel(new Date(r.submittedAt).getTime()))}</div>` : `<div><span class="tag amber">${esc(h('uploads_wait', { n: wait }))}</span></div>`}
    <span class="spacer"></span><a class="btn ghost" href="#/handover">${esc(h('all_farms'))}</a></main></div>` };
}

const askAI = (handover, note, n) => sb.functions.invoke(HANDOVER_AI_FUNCTION, { body: { handover, note, text: n.text || '', audio: n.audio || null, lang: n.lang } }).catch(error => ({ error }));

// ---------------- portal (client and management) ----------------
// One shape for both. Client: published copies from the server. Management: the published copy, or the report as edited so far.
export function portalRows() {
  if (me().role === 'client') return S.rows.map(x => ({ ...x, published: true, english: Object.values(x.notes || {}).map(n => ({ ref: n.ref, en: n.en })) }));
  const rows = S.rows.filter(x => x.status !== 'draft' && (!asClient() || x.published));
  return rows.map(x => {
    const rv = x.review || {}, all = S.media.filter(m => m.handover_id === x.id), p = x.published;
    if (p) return { ...x, ...p, raw: x, all, published: true, english: Object.values(p.notes).map(n => ({ ref: n.ref, en: n.en })) };
    const hide = rv.hide || [];
    return { ...x, raw: x, all, published: false, details: { ...x.details, ...rv.details }, answers: { ...x.answers, ...rv.answers }, media: all.filter(m => m.kind !== 'audio' && !hide.includes(m.id)),
      english: [...liveNotes(x).map(([id, n]) => ({ ref: n.ref, en: rv.en && id in rv.en ? rv.en[id] : n.ok ? n.en : '' })), ...Object.entries(rv.reasons || {}).map(([ref, en]) => ({ ref, en }))].filter(e => (e.en || '').trim()) };
  });
}
// Everything unfinished, with its reason, in the order of the checklist (same rule as handover_unfinished on the server).
export function exceptions(x) {
  const out = [], why = (...refs) => x.english.filter(e => refs.includes(e.ref)).map(e => e.en), sh = short(x);
  for (const s of SECTIONS) for (const i of s.items) {
    const v = x.answers[i.id]?.v || 'nt';
    if (v === 'no' || v === 'nt') out.push({ ref: i.id, s, i, v, why: why(i.id) });
    for (const e of sh.filter(e => e.i === i)) out.push({ ...e, why: why(e.ref, e.old) });
  }
  return out;
}
export async function handoversView() {
  await load(); handoverSync();
  const mgr = !asClient(), base = mgr ? '#/handovers' : '#/client/handovers';
  const qp = new URLSearchParams(location.hash.split('?')[1] || ''), st = qp.get('s') || '';
  const all = portalRows(), top = all.filter(x => !all.some(y => y.farm_id === x.farm_id && y.version > x.version));
  const wait = x => !x.published, n = s => top.filter(x => (s === 'wait' ? wait(x) : s === 'part' ? ['partial', 'reservations', 'blocked'].includes(x.status) : x.status === s)).length;
  const show = top.filter(x => !st || (st === 'wait' ? wait(x) : st === 'part' ? ['partial', 'reservations', 'blocked'].includes(x.status) : x.status === st));
  const name = x => farmTitle(farm(x.farm_id) || { id: x.farm_id, name: x.details.farm_name });
  const card = x => `<a class="card flat stack ho-card ${x.status}" data-row="${esc(name(x).toLowerCase())}" href="${base}/${x.id}"><strong>${esc(name(x))}</strong>
    ${mgr ? `<div><span class="tag ${x.published ? 'ok' : 'amber'}">${esc(h(x.published ? 'published' : 'wait_approval'))}</span></div>` : ''}<div class="row between"><span>${statusTag(x.status)}</span><span class="small muted">${esc(ddmmyyyy((x.submitted_at || '').slice(0, 10)))}</span></div>
    <div class="small muted">📷 ${x.media.filter(m => m.kind === 'photo').length} · 🎬 ${x.media.filter(m => m.kind === 'video').length} · v${x.version}${unresolved(x).length ? ` · ⚠ ${unresolved(x).length}` : ''}</div></a>`;
  const regions = [...new Set(show.map(x => x.details.region || farm(x.farm_id)?.region || '—'))].sort(byRegion);
  const kpi = (v, s, label) => `<a class="kpi center" style="background:${st === s ? '#e4efe9' : '#fff'};text-decoration:none;color:inherit" href="${base}${s ? `?s=${s}` : ''}"><span class="v">${v}</span><span>${esc(label)}</span></a>`;
  return {
    html: `<div class="screen wide">${topbar({ back: mgr ? undefined : '#/client' })}<main class="content">${mgr ? mgrNav('handover') : ''}
      <div class="row between"><div>${mgr ? `<div class="eyebrow">🤝 ${esc(h('handover'))}</div>` : ''}<h1 class="h1">${esc(h('portal'))}</h1></div>${mgr ? `<a class="btn sm" href="#/handover">＋ ${esc(h('start'))}</a>` : ''}</div>
      <div class="grid ${mgr ? 'c4' : 'c3'}">${kpi(top.length, '', h(mgr ? 'all_submitted' : 'portal'))}${kpi(n('full'), 'full', h('st_full'))}${kpi(n('part'), 'part', h('st_part'))}${mgr ? kpi(n('wait'), 'wait', h('wait_approval')) : ''}</div>
      <input class="input" data-q placeholder="${esc(tApp('search'))}" autocomplete="off">
      ${regions.map(g => `<section class="stack"><h2 class="h2">${esc(g)}</h2><div class="farmgrid">${show.filter(x => (x.details.region || farm(x.farm_id)?.region || '—') === g).sort((a, b) => byFarmCode({ id: a.farm_id }, { id: b.farm_id })).map(card).join('')}</div></section>`).join('') || `<div class="empty">${esc(h('none_yet'))}</div>`}
      ${S.error ? `<div class="small" style="color:var(--red)">${esc(h('sync_later'))}</div>` : ''}</main></div>`,
    mount(root) { const q = root.querySelector('[data-q]'); q.oninput = () => root.querySelectorAll('[data-row]').forEach(c => { c.hidden = !c.dataset.row.includes(q.value.trim().toLowerCase()); }); },
  };
}

export async function handoverDetailView({ id }) {
  await load(); handoverSync();
  const x = portalRows().find(r => r.id === id);
  if (!x) return { html: `<div class="screen wide">${topbar({ back: asClient() ? '#/client/handovers' : '#/handovers' })}<main class="content"><div class="empty">…</div></main></div>` };
  const f = farm(x.farm_id) || { id: x.farm_id, name: x.details.farm_name, region: x.details.region }, mgr = isMgr(me()) && !asClient();
  const can = mgr && S.can, edit = can && !x.published, w = x.raw || x, rv = w.review || {}, raw = mgr ? liveNotes(w) : [], exc = exceptions(x), lang = getLang() === 'pt' ? 'pt' : 'en';
  const tag = v => `<span class="tag ${v === 'yes' ? 'ok' : v === 'na' ? '' : 'warn'}">${esc(h(v || 'nt'))}</span>`;
  const label = ref => (/^[pv]/.test(ref) ? `${ref.includes('.') ? num(ref.slice(1)) : L(sectionOf(ref.slice(1)).name)} · ${h(ref[0] === 'p' ? 'no_photo' : 'no_video')}` : ref === 'general' ? h('general_notes') : num(ref));
  return {
    html: `<div class="screen wide">${topbar({ back: asClient() ? '#/client/handovers' : me().role === 'field' ? '#/handover' : '#/handovers' })}<main class="content">
      <div class="row between"><div><div class="eyebrow">${esc(h(asClient() ? 'portal' : 'handover'))} · v${x.version}</div><h1 class="h1">${esc(farmTitle(f))}</h1><div class="row" style="margin-top:8px">${statusTag(x.status)}<span class="small muted">${esc(timeLabel(new Date(x.submitted_at).getTime()))}</span></div></div>
        <button class="btn sm" data-act="pdf">⬇ ${esc(h('pdf'))}</button></div>
      ${x.status !== 'full' ? `<div class="card flat small" style="background:#fbefd2">${esc(h('not_accepted'))}</div>` : ''}
      ${mgr ? `<div class="card flat row between" data-pub style="background:${x.published ? '#dcefe2' : '#fbefd2'}"><div><b>${esc(h(x.published ? 'published' : 'wait_approval'))}</b><div class="small">${esc(x.published ? timeLabel(new Date(w.published_at).getTime()) : h('not_published'))}${can ? '' : ` ${esc(h('view_only'))}`}</div></div>
        ${can ? `<div class="row">${x.published ? `<button class="btn ghost sm" data-act="withdraw">${esc(h('withdraw'))}</button>` : `<button class="btn sm" data-act="publish">✓ ${esc(h('publish'))}</button>`}</div>` : ''}</div>` : ''}
      <div class="card flat stack" data-exc><div class="strong">${esc(h('unfinished'))} (${exc.length})</div>
        ${exc.map(e => `<div dir="ltr"><b>${esc(label(e.ref))}</b>${e.v ? ` · ${esc(e.i[lang])} ${tag(e.v)}` : ` · ${esc(e.i[lang])} (${esc(h('n_of', { have: e.have, n: e.need }))})`}<div class="small muted">${esc(e.why.join(' ') || h('no_reason'))}</div></div>`).join('') || esc(h('all_done'))}
        ${x.english.filter(n => n.ref === 'general').map(n => `<p style="margin:0" dir="ltr">${esc(n.en)}</p>`).join('')}</div>
      ${edit ? `<form class="card stack form" data-review><div class="h3">${esc(h('approval'))}</div>
        <div class="strong">${esc(h('edit_details'))}</div><div class="grid c3">${['beneficiary', 'project_no', 'project', 'date'].map(k => `<label>${esc(h(k))}<input class="input" ${k === 'date' ? 'type="date"' : ''} data-det="${k}" value="${esc(x.details[k] || '')}"></label>`).join('')}</div>
        <div class="strong">${esc(h('edit_text'))}</div>
        ${raw.map(([nid, n]) => `<label>${esc(label(n.ref))} · ${esc(user(n.by)?.name || '')}: <span dir="auto" style="font-weight:400">${esc(n.text || (n.audio ? '🎤' : ''))}</span>
          ${n.audio ? S.media.filter(m => m.id === n.audio).map(m => mediaTile(m)).join('') : ''}<textarea class="input" data-en="${nid}" dir="ltr" placeholder="${esc(h('english_text'))}">${esc(rv.en?.[nid] ?? n.en ?? '')}</textarea>
          ${HANDOVER_AI_FUNCTION ? `<button class="btn ghost xs" type="button" data-ai="${nid}">${esc(h('make_english'))}</button>` : ''}</label>`).join('')}
        ${[...new Set([...exc.map(e => e.ref), ...Object.keys(rv.reasons || {})])].filter(ref => rv.reasons?.[ref] || !raw.some(([, n]) => n.ref === ref)).map(ref => `<label>${esc(label(ref))} · ${esc(h('client_reason'))}<textarea class="input" data-reason="${esc(ref)}" dir="ltr">${esc(rv.reasons?.[ref] || '')}</textarea></label>`).join('')}
        <details><summary class="strong">${esc(h('edit_answers'))}</summary>${SECTIONS.map(s => `<div class="eyebrow" style="margin-top:12px">${num(s.id)}. ${esc(L(s.name))}</div>${s.items.map(i => `<div class="ho-edit" data-ans="${i.id}"><span><b>${num(i.id)}</b> ${esc(i[lang])} <span class="muted small">${esc(h('was'))} ${esc(h(w.answers[i.id]?.v || 'nt'))}</span></span>
          <select class="input">${['yes', 'no', 'na', 'nt'].map(v => `<option value="${v}" ${(x.answers[i.id]?.v || 'nt') === v ? 'selected' : ''}>${esc(h(v))}</option>`).join('')}</select>
          <div class="why" ${rv.answers?.[i.id] ? '' : 'hidden'}><input class="input" data-why placeholder="${esc(h('why_change'))}" value="${esc(rv.answers?.[i.id]?.why || '')}"><input class="input" dir="ltr" data-newreason placeholder="${esc(h('client_reason'))}" ${rv.reasons?.[i.id] || raw.some(([, n]) => n.ref === i.id) ? 'hidden' : ''}></div></div>`).join('')}`).join('')}</details>
        <div class="strong">${esc(h('edit_media'))}</div><div class="ho-grid">${x.all.filter(m => m.kind !== 'audio').map(m => `<div>${mediaTile(m)}<label class="row small"><input type="checkbox" data-show="${m.id}" ${(rv.hide || []).includes(m.id) ? '' : 'checked'}> ${esc(m.section === 'general' ? h('general_notes') : `${num(m.section)}. ${L(sectionOf(m.section).name)}`)}</label></div>`).join('')}</div>
        <div class="row"><select class="input" data-addsec style="width:auto" aria-label="${esc(h('sys'))}">${SECTIONS.map(s => `<option value="${s.id}">${num(s.id)}. ${esc(L(s.name))}</option>`).join('')}<option value="general">${esc(h('general_notes'))}</option></select>
          <button class="btn ghost sm" type="button" data-act="addphoto">📷 ${esc(h('add_photos'))}</button><button class="btn ghost sm" type="button" data-act="addvideo">🎬 ${esc(h('add_videos'))}</button><span class="small" data-addpct></span></div>
        <label>${esc(h('comments'))}<textarea class="input" name="comments" dir="ltr">${esc(rv.comments || '')}</textarea></label>
        <div class="grid c3"><label>${esc(h('contractor'))}<input class="input" value="GAZI GROUP" disabled></label><label>${esc(h('sign_date'))}<input class="input" type="date" name="date" value="${esc(rv.date || '')}"></label>
        <label>${esc(h('outcome'))}<select class="input" name="outcome">${['submitted', 'full', 'partial', 'reservations', 'blocked'].map(s => `<option value="${s}" ${x.status === s ? 'selected' : ''}>${esc(h('st_' + s))}</option>`).join('')}</select></label></div>
        <div class="row"><button class="btn sm" type="submit">${esc(h('save_draft'))}</button></div></form>` : ''}
      ${can && x.published ? `<div class="small muted">${esc(h('published_lock'))} <button class="linkbtn" data-act="amend">${esc(h('amend'))}</button></div>` : ''}
      ${SECTIONS.map(s => `<section class="card flat stack"><h2 class="h3">${num(s.id)}. ${esc(s[lang])}</h2><div class="tbl-wrap"><table class="tbl ho-tbl"><tbody>${s.items.map(i => `<tr><td class="num">${num(i.id)}</td><td>${esc(i[lang])}</td><td>${tag(x.answers[i.id]?.v)}</td></tr>`).join('')}</tbody></table></div>
        <div class="ho-grid">${x.media.filter(m => m.section === String(s.id) || m.section.startsWith(s.id + '.')).map(m => `<div>${mediaTile(m, { download: true })}<div class="small muted">${m.section.includes('.') ? num(m.section) : ''}</div></div>`).join('')}</div></section>`).join('')}
      ${mediaOf(x, 'general').length ? `<section class="card flat stack"><h2 class="h3">${esc(h('general_notes'))}</h2><div class="ho-grid">${mediaOf(x, 'general').map(m => mediaTile(m, { download: true })).join('')}</div></section>` : ''}
      <p class="small muted" dir="ltr" data-disclaimer>${esc(DISCLAIMER[lang])}</p>
    </main></div>`,
    async mount(root) {
      root.querySelector('[data-act=pdf]').onclick = async e => {
        const b = e.currentTarget; b.disabled = true;
        try { const { handoverPdf } = await import('./handover-pdf.js'); saveBlob(await handoverPdf(x, f), `GAZI - Farm Handover - ${f.id} - v${x.version}.pdf`); } catch (err) { fail(err); }
        b.disabled = false;
      };
      root.querySelectorAll('[data-dl]').forEach(b => { b.onclick = async () => {
        const m = x.media.find(k => k.id === b.dataset.dl), blob = await mediaBlob(m);
        if (blob) saveBlob(blob, `${f.id}-${m.section === 'general' ? 'general' : num(m.section)}-${m.kind}-${m.id.slice(0, 4)}.${m.path.split('.').pop()}`); else toast(h('sync_later'));
      }; });
      const form = root.querySelector('[data-review]'), say = e => toast(/UNRESOLVED/.test(e.message) ? h('full_blocked') : /DATE:/.test(e.message) ? h('need_date') : /WHY:/.test(e.message) ? h('need_why')
        : /ENGLISH:/.test(e.message) ? h('need_english') : /OUTCOME:/.test(e.message) ? h('need_outcome') : /PUBLISHED:/.test(e.message) ? h('published_lock') : e.message);
      const again = async () => { if (form) delete form.dataset.dirty; if (busy) await busy; await handoverSync(); rerender(); };
      const saveReview = async () => {
        document.activeElement?.blur();
        const en = {}, reasons = {}, answers = {}, details = {}, hide = [];
        form.querySelectorAll('[data-en]').forEach(a => { en[a.dataset.en] = a.value.trim(); });
        form.querySelectorAll('[data-reason]').forEach(a => { if (a.value.trim()) reasons[a.dataset.reason] = a.value.trim(); });
        form.querySelectorAll('[data-det]').forEach(a => { if (a.value.trim() !== (w.details[a.dataset.det] || '')) details[a.dataset.det] = a.value.trim(); });
        for (const d of form.querySelectorAll('[data-ans]')) {
          const v = d.querySelector('select').value, nr = d.querySelector('[data-newreason]').value.trim();
          if (v !== (w.answers[d.dataset.ans]?.v || 'nt')) { answers[d.dataset.ans] = { v, why: d.querySelector('[data-why]').value.trim() }; if (nr) reasons[d.dataset.ans] = nr; } else if (rv.answers?.[d.dataset.ans]) delete reasons[d.dataset.ans];
          if (answers[d.dataset.ans] && v === 'yes') delete reasons[d.dataset.ans];
        }
        form.querySelectorAll('[data-show]').forEach(c => { if (!c.checked) hide.push(c.dataset.show); });
        const { error } = await sb.rpc('handover_edit', { p_id: x.id, p_outcome: form.elements.outcome.value, p_review: { en, reasons, answers, details, hide, comments: form.elements.comments.value.trim(), date: form.elements.date.value } });
        if (error) say(error);
        return !error;
      };
      const act = (a, fn) => { const b = root.querySelector(`[data-act=${a}]`); if (b) b.onclick = async () => { b.disabled = true; try { await fn(b); } catch (e) { fail(e); } b.disabled = false; }; };
      if (form) {
        form.oninput = form.onchange = () => { form.dataset.dirty = '1'; };
        form.onsubmit = async e => { e.preventDefault(); if (await saveReview()) { toast(tApp('saved')); await again(); } };
        form.querySelectorAll('[data-ans]').forEach(d => { d.querySelector('select').onchange = e => { d.querySelector('.why').hidden = e.target.value === (w.answers[d.dataset.ans]?.v || 'nt'); }; });
        form.querySelectorAll('[data-ai]').forEach(b => { b.onclick = async () => {
          b.disabled = true; const n = w.notes[b.dataset.ai];
          const { data, error } = await askAI(x.id, b.dataset.ai, n); b.disabled = false;
          if (error || !data?.english) return toast(h('ai_off'));
          form.querySelector(`[data-en="${b.dataset.ai}"]`).value = data.english; toast(h('ai_filled'));
        }; });
        const add = async (kind, files) => {
          if (!files.length) return;
          if (!await saveReview()) return;                // what was typed is kept before the screen reloads
          for (const file of files) {
            const sec = form.querySelector('[data-addsec]').value, id = newId();
            const blob = kind === 'photo' ? await shrink(file) : await compressVideo(file, n => { const e = root.querySelector('[data-addpct]'); if (e) e.textContent = h('making_small', { n }); });
            if (kind === 'video' && blob.size > VIDEO_MAX_MB * 1048576) { toast(h('vid_big')); continue; }
            const path = `${x.farm_id}/ho-${id}.${kind === 'photo' ? 'jpg' : extOf(blob.type)}`;
            const up = await sb.storage.from('photos').upload(path, blob, { contentType: blob.type || 'video/mp4', upsert: false }); if (up.error) throw up.error;
            const { error } = await sb.from('handover_media').insert({ id, handover_id: x.id, section: sec, kind, path, taken_at: new Date().toISOString() }); if (error) throw error;
          }
          await again();
        };
        act('addphoto', async () => add('photo', await pickPhotos(false)));
        act('addvideo', async () => { primeAudio(); const v = await pickVideo(false); await add('video', v ? [v] : []); });
      }
      // Publishing first saves what is on the screen, so what the client gets is exactly what was checked.
      act('publish', async () => {
        if (!confirm(h('sure_publish')) || !await saveReview()) return;
        const { error } = await sb.rpc('handover_publish', { p_id: x.id, p_on: true });
        if (error) say(error); else toast(h('published'));
        await again();
      });
      act('withdraw', async () => { if (!confirm(h('sure_withdraw'))) return; const { error } = await sb.rpc('handover_publish', { p_id: x.id, p_on: false }); if (error) say(error); await again(); });
      act('amend', async () => {
        const { error } = await sb.rpc('handover_open', { p_id: newId(), p_farm: x.farm_id });
        if (error) return fail(error);
        await handoverSync(); location.hash = `#/handover/${x.farm_id}`;
      });
      await hydrate(root, [...x.media, ...S.media]);
    },
  };
}
