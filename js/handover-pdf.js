// The GAZI GROUP Farm Handover Report: a real PDF file, built on the device (jsPDF). Own design, bilingual EN/PT.
import { SECTIONS } from './handover-data.js';
import { mediaBlob, num, exceptions, DISCLAIMER } from './handover.js';

const NAVY = [13, 59, 102], GREEN = [9, 59, 53], GREY = [90, 105, 100], LINE = [211, 218, 215];
const STATUS = { submitted: ['SUBMITTED - REVIEW REQUIRED', 'ENVIADA - A REVER', [31, 79, 138]], full: ['FULLY HANDED OVER', 'TOTALMENTE ENTREGUE', [31, 138, 76]],
  partial: ['PARTIAL HANDOVER', 'ENTREGA PARCIAL', [184, 99, 20]], reservations: ['HANDED OVER WITH RESERVATIONS', 'ENTREGUE COM RESERVAS', [184, 99, 20]], blocked: ['BLOCKED', 'BLOQUEADA', [184, 67, 42]] };
const ANS = { yes: ['Yes / Sim', [31, 138, 76]], no: ['No / Não', [184, 67, 42]], na: ['N/A', GREY], nt: ['Not tested / Não testado', [184, 99, 20]] };
const dmy = s => (s ? s.slice(0, 10).split('-').reverse().join('.') : '');
// The standard PDF fonts cover Latin text (EN/PT). Anything else would print as garbage, so it is replaced visibly.
const latin = s => String(s ?? '').replace(/[‘’]/g, "'").replace(/[“”]/g, '"').replace(/[–—]/g, '-').replace(/…/g, '...').replace(/[^\n\x20-\xff]/g, '?');

function loadLib() {
  if (window.jspdf) return Promise.resolve();
  return new Promise((ok, no) => { const s = document.createElement('script'); s.src = 'js/vendor/jspdf.js'; s.onload = ok; s.onerror = () => no(new Error('PDF')); document.head.append(s); });
}
const dataUrl = blob => new Promise((ok, no) => { const r = new FileReader(); r.onload = () => ok(r.result); r.onerror = no; r.readAsDataURL(blob); });

export async function handoverPdf(x, f) {
  await loadLib();
  const doc = new window.jspdf.jsPDF({ unit: 'mm', format: 'a4', compress: true });
  const W = 210, M = 14, CW = W - 2 * M, BOTTOM = 280;
  const img = p => fetch(p).then(r => r.blob()).then(dataUrl);
  const [logo, client, edison] = await Promise.all([img('assets/logo.jpg'), img('assets/client-logo.jpg'), img('assets/edison-vision-logo.png')]);
  const st = STATUS[x.status] || STATUS.submitted, rid = `GAZI-HO-${f.id}-v${x.version}`, draft = !x.published;
  let y = 0;
  const color = c => doc.setTextColor(...c);
  const font = (size, style = 'normal', c = [16, 32, 28]) => { doc.setFont('helvetica', style); doc.setFontSize(size); color(c); };
  const header = () => {
    doc.addImage(logo, 'JPEG', M, 10, 38, 6);
    font(8, 'normal', GREY); doc.text(latin(`Farm Handover Report / Relatório de Entrega da Fazenda · ${f.id}`), W - M, 14.5, { align: 'right' });
    doc.setDrawColor(...GREEN); doc.setLineWidth(.7); doc.line(M, 19, W - M, 19); y = 27;
  };
  const page = () => { doc.addPage(); header(); };
  const room = need => { if (y + need > BOTTOM) page(); };
  const para = (text, size = 9.5, style = 'normal', c, width = CW, left = M) => {
    font(size, style, c); const lh = size * .46;
    for (const l of doc.splitTextToSize(latin(text), width)) { room(lh); font(size, style, c); doc.text(l, left, y); y += lh; }
  };
  const h2 = (en, pt) => {
    room(22); y += 3; doc.setFillColor(...GREEN); doc.rect(M, y - 5, 2, 10, 'F');
    font(12.5, 'bold', GREEN); doc.text(latin(en), M + 5, y - .5); font(8.5, 'normal', GREY); doc.text(latin(pt), M + 5, y + 4); y += 11;
  };

  // ---- cover block ----
  doc.addImage(logo, 'JPEG', M, 10, 62, 9.75);
  // the client: first page only, smaller than GAZI GROUP
  font(7, 'normal', GREY); doc.text('Produced by GAZI GROUP for:', W - M, 11.2, { align: 'right' });
  doc.addImage(client, 'JPEG', W - M - 27.7, 12.6, 27.7, 8, 'client', 'FAST');
  doc.setFillColor(...GREEN); doc.rect(0, 25, W, 30, 'F');
  font(24, 'bold', [255, 255, 255]); doc.text('Farm Handover Report', M, 39);
  font(13, 'normal', [159, 211, 166]); doc.text(latin('Relatório de Entrega da Fazenda'), M, 47);
  font(9, 'normal', [255, 255, 255]); doc.text(rid, W - M, 50, { align: 'right' });
  if (draft) { font(8, 'bold', [255, 196, 120]); doc.text('INTERNAL DRAFT - NOT APPROVED, NOT SENT TO THE CLIENT', M, 52.5); }
  y = 65;
  doc.setFillColor(...st[2]); doc.roundedRect(M, y - 6, CW, 13, 2, 2, 'F');
  font(12, 'bold', [255, 255, 255]); doc.text(st[0], M + 5, y - .3); font(9, 'normal', [255, 255, 255]); doc.text(latin(st[1]), M + 5, y + 4.3); y += 16;
  const info = [['Farm / Fazenda', `${f.id} · ${f.name || x.details.farm_name || ''}`], ['Beneficiary / Beneficiário', x.details.beneficiary], ['Project no. / Projecto n.º', x.details.project_no], ['Project / Projecto', x.details.project],
    ['Client / Cliente', 'Netafim'], ['Contractor / Empreiteiro', 'GAZI GROUP'], ['Date / Data', dmy(x.details.date)], ['Submitted / Enviado', dmy(x.submitted_at)]];
  info.forEach(([k, v], i) => {
    const left = M + (i % 2) * (CW / 2); if (i % 2 === 0) room(13);
    font(7.5, 'normal', GREY); doc.text(latin(k), left, y); font(10, 'bold', NAVY); doc.text(doc.splitTextToSize(latin(v || '-'), CW / 2 - 4)[0], left, y + 5); if (i % 2) y += 12;
  });
  const ans = SECTIONS.flatMap(s => s.items).map(i => x.answers[i.id]?.v || 'nt'), n = v => ans.filter(a => a === v).length;
  y += 1; doc.setDrawColor(...LINE); doc.setLineWidth(.3);
  [['61', 'checks / verificações'], [n('yes'), 'Yes / Sim'], [n('no'), 'No / Não'], [n('na'), 'N/A'], [n('nt'), 'Not tested']].forEach(([v, l], i) => {
    const w = CW / 5, left = M + i * w; doc.roundedRect(left, y, w - 3, 17, 2, 2); font(16, 'bold', GREEN); doc.text(String(v), left + (w - 3) / 2, y + 8, { align: 'center' });
    font(7, 'normal', GREY); doc.text(latin(l), left + (w - 3) / 2, y + 13.5, { align: 'center' });
  });
  y += 26;
  // ---- first page: everything unfinished, each with its reason ----
  const gen = x.english.filter(e => e.ref === 'general'), open = exceptions(x), RED = [184, 67, 42];
  y -= 2; h2('Handover Summary & Site Limitations', 'Resumo da entrega e limitações do local');
  if (x.status !== 'full') { para('This report records a handover that is not marked as fully handed over. It does not state that the client has accepted the farm.', 8.5, 'bold', st[2]); y += 1; }
  if (open.length) { para(`Unfinished work and reasons / Trabalho por concluir e motivos (${open.length})`, 10, 'bold', GREEN); y += 1; }
  for (const e of open) {
    const title = e.v ? `${num(e.ref)}  ${e.i.en}` : `${num(e.i.id)}  ${e.i.en}: ${e.k} ${e.have} of ${e.need}`, res = e.v ? ANS[e.v][0] : (e.k === 'photo' ? 'Photo missing / Falta foto' : 'Video missing / Falta vídeo');
    font(9, 'bold'); const tl = doc.splitTextToSize(latin(title), CW - 44); font(9, 'normal'); const rl = doc.splitTextToSize(latin('Reason: ' + (e.why.join(' ') || 'not written yet')), CW - 8);
    room(tl.length * 4.1 + rl.length * 4.1 + 2); const top = y;
    font(9, 'bold', NAVY); doc.text(tl, M, y); font(8.5, 'bold', RED); doc.text(latin(res), W - M, top, { align: 'right' }); y += tl.length * 4.1;
    font(9, 'normal', e.why.length ? [16, 32, 28] : RED); doc.text(rl, M + 6, y); y += rl.length * 4.1;
    doc.setDrawColor(...LINE); doc.setLineWidth(.2); doc.line(M, y - 2.2, W - M, y - 2.2); y += 1.8;
  }
  if (!open.length) para('All checks are complete. / Todas as verificações estão completas.', 10, 'bold', [31, 138, 76]);
  for (const e of gen) { y += 1; para(e.en, 9.5); }

  // ---- the 61 checks ----
  page();
  const noteFor = ref => x.english.filter(e => e.ref === ref).map(e => e.en);
  for (const s of SECTIONS) {
    h2(`${num(s.id)}. ${s.en}`, s.pt);
    for (const i of s.items) {
      const a = ANS[x.answers[i.id]?.v || 'nt'], tw = CW - 12 - 40;
      font(9); const en = doc.splitTextToSize(latin(i.en), tw); font(8); const pt = doc.splitTextToSize(latin(i.pt), tw);
      const notes = noteFor(i.id).flatMap(t => { font(8, 'italic'); return doc.splitTextToSize(latin('Note: ' + t), tw); });
      const hgt = en.length * 4.1 + pt.length * 3.6 + notes.length * 3.6 + 4;
      room(hgt); const top = y;
      font(8.5, 'bold', NAVY); doc.text(num(i.id), M, y); font(9); doc.text(en, M + 12, y); y += en.length * 4.1;
      font(8, 'normal', GREY); doc.text(pt, M + 12, y); y += pt.length * 3.6;
      if (notes.length) { font(8, 'italic', [184, 99, 20]); doc.text(notes, M + 12, y); y += notes.length * 3.6; }
      font(8.5, 'bold', a[1]); doc.text(doc.splitTextToSize(latin(a[0]), 36), W - M, top, { align: 'right' });
      for (const r of ['p', 'v']) for (const t of noteFor(r + i.id)) para(`${r === 'p' ? 'Photo' : 'Video'} not available: ${t}`, 8, 'italic', [184, 99, 20], tw, M + 12);
      await photos(x.media.filter(m => m.section === i.id));   // the evidence for this check, right under it
      doc.setDrawColor(...LINE); doc.setLineWidth(.2); doc.line(M, y - 1, W - M, y - 1); y += 4;
    }
    for (const r of ['p', 'v']) for (const t of noteFor(r + s.id)) para(`${r === 'p' ? 'Photo' : 'Video'} not available: ${t}`, 8.5, 'italic', [184, 99, 20]);
    await photos(x.media.filter(m => m.section === String(s.id)));
    y += 3;
  }
  // ---- comments, evidence, sign-off ----
  h2('General Comments & Supporting Evidence', 'Comentários gerais e provas de apoio');
  para(x.review?.comments || '-', 10); y += 2;
  await photos(x.media.filter(m => m.section === 'general'));
  room(80); h2('Sign-off & Approval', 'Assinatura e aprovação');
  [['Contractor / Empreiteiro', 'GAZI GROUP'], ['Date / Data', dmy(x.review?.date)]].forEach(([k, v]) => {
    font(8, 'normal', GREY); doc.text(latin(k), M, y); font(11, 'bold', NAVY); doc.text(latin(v || ''), M, y + 7); doc.setDrawColor(...GREY); doc.line(M, y + 9, M + 110, y + 9); y += 14;
  });
  // ---- statement ----
  y += 2; const now = new Date(), stamp = `${dmy(`${now.getFullYear()}-${String(now.getMonth() + 1).padStart(2, '0')}-${String(now.getDate()).padStart(2, '0')}`)} ${String(now.getHours()).padStart(2, '0')}:${String(now.getMinutes()).padStart(2, '0')}`;
  para(`Generated / Emitido: ${stamp}`, 8, 'bold', GREY); y += 1;
  para(DISCLAIMER.en, 8, 'normal', GREY); y += 1.5; para(DISCLAIMER.pt, 8, 'normal', GREY);
  const total = doc.getNumberOfPages();
  for (let p = 1; p <= total; p++) {
    doc.setPage(p); font(6.5, 'normal', GREY); doc.text('Powered by', W / 2 + 1, 290, { align: 'right' }); doc.addImage(edison, 'PNG', W / 2 + 2, 285.6, 6.2, 5.5, 'edison', 'FAST');   // every page, small
    font(7.5, 'normal', GREY); doc.text(latin(`${rid} · ${draft ? 'INTERNAL DRAFT - NOT APPROVED' : st[0]}`), M, 290); doc.text(`${p} / ${total}`, W - M, 290, { align: 'right' }); }
  return doc.output('blob');

  async function photos(list) {
    const pics = list.filter(m => m.kind === 'photo'), vids = list.filter(m => m.kind === 'video').length, w = (CW - 12) / 3, H = 48;
    for (let k = 0; k < pics.length; k += 3) {
      room(H + 5);
      for (const [c, m] of [pics[k], pics[k + 1], pics[k + 2]].entries()) {
        if (!m) continue;
        const blob = await mediaBlob(m).catch(() => null), left = M + c * (w + 6);
        doc.setDrawColor(...LINE); doc.rect(left, y, w, H);
        if (!blob) { font(8, 'italic', GREY); doc.text('Photo not available on this device', left + 4, y + 8); continue; }   // never left out silently
        const url = await dataUrl(blob), p = doc.getImageProperties(url), z = Math.min(w / p.width, H / p.height);
        doc.addImage(url, 'JPEG', left + (w - p.width * z) / 2, y + (H - p.height * z) / 2, p.width * z, p.height * z, m.id, 'FAST');
      }
      y += H + 5;
    }
    if (vids) { y += 1; para(`${vids} video(s) available in the GAZI FIELD portal.`, 8, 'italic', GREY); }
  }
}
