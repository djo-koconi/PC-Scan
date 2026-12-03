'use strict';
// PC Scan dashboard. Talks only to the local PC Scan server that opened this page.

const TOKEN = document.querySelector('meta[name="pcscan-token"]').content;
const $ = (s, el = document) => el.querySelector(s);
const GB = 1024 ** 3, MB = 1024 ** 2;
const esc = s => String(s ?? '').replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));

function fmt(b) {
  b = Number(b) || 0;
  const a = Math.abs(b);
  if (a >= 1000 * GB) return (b / (1024 * GB)).toFixed(2) + ' TB';
  if (a >= GB) return (b / GB).toFixed(1) + ' GB';
  if (a >= MB) return Math.round(b / MB) + ' MB';
  return a > 0 ? '<1 MB' : '0 MB';
}
const fmtSigned = b => (b > 0 ? '+' : b < 0 ? '−' : '') + fmt(Math.abs(b));
const plural = (n, one, many) => `${n.toLocaleString()} ${n === 1 ? one : many || one + 's'}`;
function fmtDate(s, time) {
  const d = new Date(s);
  if (isNaN(d)) return '';
  const o = { day: 'numeric', month: 'short', year: 'numeric' };
  if (time) Object.assign(o, { hour: '2-digit', minute: '2-digit' });
  return d.toLocaleString(undefined, o);
}
function ago(s) {
  const days = (Date.now() - new Date(s)) / 864e5;
  if (days < 1 / 24) return 'just now';
  if (days < 1) return `${Math.round(days * 24)} h ago`;
  if (days < 2) return 'yesterday';
  if (days < 60) return `${Math.round(days)} days ago`;
  if (days < 730) return `${Math.round(days / 30.4)} months ago`;
  return `${(days / 365).toFixed(1)} years ago`;
}

const ICONS = {
  folder: 'M3 7.5A2.5 2.5 0 0 1 5.5 5H9l2 2h7.5A2.5 2.5 0 0 1 21 9.5v7a2.5 2.5 0 0 1-2.5 2.5h-13A2.5 2.5 0 0 1 3 16.5z',
  file: 'M7 3h7l5 5v13H7zM14 3v5h5',
  trash: 'M4 7h16M10 11v6M14 11v6M9 7V4h6v3M6 7l1 13h10l1-13',
  copy: 'M9 9h11v11H9zM5 15H4V4h11v1',
  external: 'M14 4h6v6M20 4l-9 9M18 14v5a1 1 0 0 1-1 1H5a1 1 0 0 1-1-1V7a1 1 0 0 1 1-1h5',
  refresh: 'M20 12a8 8 0 1 1-2.6-5.9M20 4v5h-5',
  check: 'M5 12.5l4.5 4.5L19 7.5',
  chevron: 'M9 6l6 6-6 6',
  up: 'M12 19V5M6 11l6-6 6 6',
};
const ic = n => `<svg class="i" viewBox="0 0 24 24" aria-hidden="true"><path d="${ICONS[n]}"/></svg>`;

const state = {
  model: null, items: new Map(), session: null, scanId: null,
  filter: 'all', tab: 'large', explore: null, exploreLoading: false,
  busy: new Set(), opened: [], dead: false, lastFocusCheck: 0,
};

// ---------- server ----------
async function api(path, body) {
  let r;
  try {
    r = await fetch(path, {
      method: body === undefined ? 'GET' : 'POST',
      headers: { 'X-PCScan-Token': TOKEN, 'Content-Type': 'application/json' },
      body: body === undefined ? undefined : JSON.stringify(body),
    });
  } catch (e) { onDead(); throw e; }
  const j = await r.json().catch(() => ({ error: 'Unexpected reply from PC Scan.' }));
  if (r.status === 403) onDead();
  if (!r.ok) { const e = new Error(j.error || r.statusText); e.data = j; throw e; }
  return j;
}

function onDead() {
  if (state.dead) return;
  state.dead = true;
  $('#sessionbar').innerHTML = '';
  $('#banner').innerHTML = '';
  $('#main').classList.remove('dim');
  $('#main').innerHTML = `<section class="card error-card"><h2>PC Scan has closed</h2>
    <p class="muted" style="margin-top:8px">The window that runs it was closed, or it stopped after being idle. Double-click <b>Scan my PC.cmd</b> to start it again.</p></section>`;
}

// ---------- scanning ----------
const STAGES = [
  [0, 'Measuring folders'], [50, 'Temp files and caches'], [60, 'Project build folders'], [66, 'Large files'],
  [72, 'Duplicate files'], [82, 'Downloads'], [90, 'Comparing with earlier scans'], [96, 'Saving the report'],
];

async function pollStatus() {
  if (state.dead) return;
  let st;
  try { st = await api('/api/status'); } catch { return; }
  if (st.running) { renderProgress(st); setTimeout(pollStatus, 600); return; }
  $('#banner').innerHTML = '';
  $('#main').classList.remove('dim');
  if (st.hasResult && (state.scanId !== st.scanId || !state.model)) {
    state.scanId = st.scanId;
    await loadResult();
    if (st.error) toast(st.error, 'bad');
  } else if (!st.hasResult) {
    $('#main').innerHTML = `<section class="card error-card"><h2>The scan could not finish</h2><p class="muted" style="margin-top:8px">${esc(st.error || 'Unknown problem.')}</p>
      <p style="margin-top:16px"><button class="btn primary" data-action="rescan">Try again</button></p></section>`;
  }
}

function renderProgress(st) {
  const pct = Math.max(1, st.pct || 0);
  const idx = STAGES.findLastIndex(s => pct >= s[0]);
  if (state.model) {
    $('#main').classList.add('dim');
    $('#banner').innerHTML = `<div class="banner"><div class="inner"><b>Scanning again…</b><span>${esc(STAGES[idx][1])}</span>
      <div class="pbar"><span style="width:${pct}%"></span></div><span class="num">${Math.round(pct)}%</span></div></div>`;
    return;
  }
  const started = st.startedAt ? (Date.now() - new Date(st.startedAt)) / 1000 : 0;
  const left = pct > 8 && started > 5 ? Math.max(5, Math.round(started / pct * (100 - pct))) : null;
  $('#main').innerHTML = `<section class="card scanning">
    <h1>Scanning drive C:</h1>
    <p>Measuring everything and looking for what can go. This only reads. Nothing changes until you click a button.</p>
    <div class="pbar"><span style="width:${pct}%"></span></div>
    <div class="pmeta"><span>${Math.round(pct)}%</span><span>${left ? `about ${left < 60 ? left + ' s' : Math.round(left / 60) + ' min'} left` : ''}</span></div>
    <ul class="stages">${STAGES.map((s, i) => `<li class="${i < idx ? 'done' : i === idx ? 'now' : ''}"><span class="dot">${i < idx ? ic('check') : ''}</span>${esc(s[1])}</li>`).join('')}</ul>
    <div class="current" title="${esc(st.detail)}">${esc(st.detail || '')}</div>
  </section>`;
}

async function loadResult() {
  const m = await api('/api/result');
  state.model = m;
  state.items = new Map(m.items.map(i => [i.id, i]));
  state.session = await api('/api/session').catch(() => null);
  state.explore = null;
  state.opened = [];
  renderAll();
}

// ---------- rendering ----------
function renderAll() {
  const m = state.model;
  if (!m) return;
  $('#meta').textContent = `Drive ${m.drive.letter} · scanned ${fmtDate(m.scannedAt, true)} in ${m.tookSec} s`;
  $('#btnReport').hidden = false;
  $('#btnRescan').hidden = false;
  $('#main').innerHTML = heroHtml(m) + winsHtml(m) + cleanupHtml(m) + `<section class="card" id="tabsCard">${tabsHtml(m)}</section>`;
  renderSession();
}

function renderTabs() { const el = $('#tabsCard'); if (el) el.innerHTML = tabsHtml(state.model); }

function heroHtml(m) {
  const d = m.drive;
  const segs = m.breakdown.filter(b => b.bytes > 0).map(b =>
    `<span class="seg c-${b.key}" style="width:${(b.bytes / d.total * 100).toFixed(2)}%" title="${esc(b.label)}: ${fmt(b.bytes)}"></span>`).join('');
  const legend = m.breakdown.filter(b => b.bytes > 0).map(b => `<span><i class="c-${b.key}"></i>${esc(b.label)} <b class="num">${fmt(b.bytes)}</b></span>`).join('')
    + `<span><i class="c-free"></i>Free <b class="num">${fmt(d.free)}</b></span>`;

  const h = m.health;
  const col = h.score >= 85 ? 'var(--safe)' : h.score >= 65 ? 'var(--reb)' : h.score >= 45 ? '#d9822b' : 'var(--bad)';
  const C = 2 * Math.PI * 40;
  const ring = `<div class="ring"><svg viewBox="0 0 96 96"><circle class="track" cx="48" cy="48" r="40"/>
    <circle class="val" cx="48" cy="48" r="40" stroke="${col}" stroke-dasharray="${C}" stroke-dashoffset="${C * (1 - h.score / 100)}"/></svg><b>${h.score}</b></div>`;

  const f = m.forecast;
  let trend, sub;
  if (f.trend === 'losing') {
    trend = `Losing about ${Math.abs(f.gbPerWeek)} GB a week`;
    sub = f.days <= 0 ? 'The drive is already nearly full.' : `At this rate it is nearly full around <b>${fmtDate(f.fullDate)}</b> (${plural(f.days, 'day')}).`;
  } else if (f.trend === 'gaining') { trend = 'Free space is growing'; sub = `About +${f.gbPerWeek} GB a week recently.`; }
  else if (f.trend === 'stable') { trend = 'Free space is steady'; sub = 'No real change over recent scans.'; }
  else { trend = 'Not enough history yet'; sub = 'Scan again over the next few days to see a trend and a forecast.'; }

  return `<section class="hero">
    <div class="card"><div class="label">Free space</div>
      <div class="big">${fmt(d.free)} <small>free of ${fmt(d.total)}</small></div>
      <div class="muted">${d.freePct}% free on drive ${esc(d.letter)}${m.totals.quickWin > 0 ? ` · quick wins can add <b style="color:var(--safe)">${fmt(m.totals.quickWin)}</b>` : ''}</div>
      <div class="bar" role="img" aria-label="How the drive is used">${segs}</div>
      <div class="legend">${legend}</div></div>
    <div class="card"><div class="label">Drive health</div>
      <div class="health">${ring}<div><div class="state" style="color:${col}">${esc(h.label)}</div>
      <ul class="reasons">${h.reasons.map(r => `<li>${esc(r)}</li>`).join('')}</ul></div></div></div>
    <div class="card"><div class="label">Trend</div>
      <div class="trend-txt">${trend}</div><div class="trend-sub">${sub}</div>${sparkHtml(m.history)}</div>
  </section>`;
}

function sparkHtml(history) {
  const pts = (history || []).slice(-30).map(p => ({ t: +new Date(p.at), v: p.free / GB }));
  if (pts.length < 2) return '';
  const W = 300, H = 64, t0 = pts[0].t, t1 = pts.at(-1).t || t0 + 1;
  const vs = pts.map(p => p.v), lo = Math.min(...vs), hi = Math.max(...vs), pad = (hi - lo) * 0.15 || 1;
  const x = t => ((t - t0) / Math.max(1, t1 - t0)) * (W - 8) + 4;
  const y = v => H - 4 - ((v - (lo - pad)) / ((hi + pad) - (lo - pad))) * (H - 8);
  const line = pts.map((p, i) => `${i ? 'L' : 'M'}${x(p.t).toFixed(1)},${y(p.v).toFixed(1)}`).join('');
  const last = pts.at(-1);
  return `<svg class="spark" viewBox="0 0 ${W} ${H}" preserveAspectRatio="none" role="img" aria-label="Free space over recent scans">
    <path class="area" d="${line}L${x(last.t).toFixed(1)},${H}L${x(t0).toFixed(1)},${H}Z"/><path class="line" d="${line}"/>
    <circle cx="${x(last.t).toFixed(1)}" cy="${y(last.v).toFixed(1)}" r="3.5"/></svg>`;
}

function winsHtml(m) {
  const wins = m.quickWins.map(id => state.items.get(id)).filter(Boolean);
  if (!wins.length) return `<section class="card"><header><div><h2>Quick wins</h2><p>Nothing quick to clear right now. Have a look at large files and duplicates below.</p></div></header></section>`;
  const open = wins.filter(i => i.recyclable && i.bytes > 0);
  const openBytes = open.reduce((s, i) => s + i.bytes, 0);
  const freed = wins.reduce((s, i) => s + (i.freed || 0), 0);
  const head = open.length
    ? `Free up to <b>${fmt(openBytes)}</b> in ${plural(open.length, 'click')}. Everything here is safe to remove or comes back on its own.`
    : `All done: <b>${fmt(freed)}</b> moved to the Recycle Bin.`;
  return `<section class="card" id="wins"><header><div><h2>Quick wins</h2><p>${head}</p></div>
    ${open.length > 1 ? `<button class="btn primary lg" data-action="clean-all">${ic('trash')}Clean all ${open.length}</button>` : ''}</header>
    <ol class="rows">${wins.map(i => rowHtml(i, { cat: true })).join('')}</ol></section>`;
}

const CATS = [['Safe', 'Safe to delete', 'Junk nothing needs.'], ['Rebuilds', 'Comes back if needed', 'Caches and build folders that are recreated when used.'],
  ['Decide', 'Your decision', 'Could matter to you. Look before you remove.']];

function cleanupHtml(m) {
  const all = m.items.filter(i => i.section === 'cleanup');
  const sum = c => all.filter(i => i.category === c).reduce((s, i) => s + i.bytes, 0);
  const pills = [['all', 'All', all.reduce((s, i) => s + i.bytes, 0)], ...CATS.map(c => [c[0], c[1], sum(c[0])])]
    .map(([k, label, b]) => `<button class="chip-btn" data-action="filter" data-val="${k}" aria-pressed="${state.filter === k}">${label}<span class="num">${fmt(b)}</span></button>`).join('');
  const groups = CATS.filter(c => state.filter === 'all' || state.filter === c[0]).map(([key, label, blurb]) => {
    const list = all.filter(i => i.category === key).sort((a, b) => (b.bytes + (b.freed || 0)) - (a.bytes + (a.freed || 0)));
    if (!list.length) return '';
    return `<div class="group-h"><h3>${label}</h3><span class="muted">${blurb}</span></div><ol class="rows">${list.map(i => rowHtml(i)).join('')}</ol>`;
  }).join('');
  return `<section class="card" id="cleanup"><header><div><h2>Everything that can be cleaned</h2>
    <p>Open any folder to look and delete by hand, or let PC Scan move it to the Recycle Bin for you.</p></div>
    <div class="seg-tabs" role="group" aria-label="Filter">${pills}</div></header>${groups}</section>`;
}

function chipsHtml(it, opts) {
  const c = [];
  if (opts.cat) c.push(`<span class="tag ${it.category}">${CATS.find(x => x[0] === it.category)[1]}</span>`);
  if (it.kind === 'build') c.push(it.stale ? `<span class="tag warn">Idle ${it.idleDays} days</span>` : `<span class="tag good">Active project</span>`);
  if (it.synced) c.push(`<span class="tag warn">Cloud-synced</span>`);
  if (it.type && it.section !== 'download') c.push(`<span class="tag plain">${esc(it.type)}</span>`);
  if (it.section === 'dupe') c.push(it.keep ? `<span class="tag good">Keep</span>` : `<span class="tag plain">Extra copy</span>`);
  return c.join('');
}

function rowHtml(it, opts = {}) {
  const done = (it.freed || 0) > 0 && it.bytes < 5 * MB;
  const partial = (it.freed || 0) > 0 && !done;
  const size = done ? `${fmt(it.freed)}<small>freed</small>` : partial ? `${fmt(it.bytes)}<small>${fmt(it.freed)} freed</small>` : fmt(it.bytes);
  return `<li class="row${done ? ' done' : ''}${state.busy.has(it.id) ? ' busy' : ''}" data-id="${it.id}">
    <div class="size">${size}</div>
    <div class="main"><div class="title"><span class="name">${esc(it.name)}</span>${chipsHtml(it, opts)}</div>
      ${it.why ? `<div class="why">${esc(it.why)}</div>` : ''}
      ${it.command ? `<div class="cmd"><code>${esc(it.command)}</code></div>` : ''}
      ${it.open !== 'bin' ? `<div class="path">${esc(it.path)}</div>` : ''}</div>
    <div class="actions">${done ? `<span class="tag good">${ic('check')} Moved to Recycle Bin</span>` : actionsHtml(it)}</div></li>`;
}

function actionsHtml(it) {
  const a = [];
  const openLabel = it.open === 'bin' ? 'Open bin' : it.open === 'inside' ? 'Open folder' : 'Show in folder';
  a.push(`<button class="btn" data-action="open" title="Open in File Explorer">${ic('folder')}${openLabel}</button>`);
  if (it.kind === 'bin') { if (it.bytes > 0) a.push(`<button class="btn warn" data-action="empty-bin">${ic('trash')}Empty</button>`); }
  else if (it.recyclable && it.bytes > 0) a.push(`<button class="btn warn" data-action="recycle" title="Move to the Recycle Bin (you can restore it)">${ic('trash')}Recycle</button>`);
  if (it.settings) a.push(`<button class="btn" data-action="settings" title="Open Windows Settings">${ic('external')}Settings</button>`);
  if (it.command) a.push(`<button class="btn icon" data-action="copy" title="Copy command: ${esc(it.command)}" aria-label="Copy command">${ic('copy')}</button>`);
  a.push(`<button class="btn icon" data-action="remeasure" title="Check the size again (after you deleted things yourself)" aria-label="Check size again">${ic('refresh')}</button>`);
  return a.join('');
}

// ---------- tabs ----------
function tabsHtml(m) {
  const by = s => m.items.filter(i => i.section === s);
  const dupeGroups = groupDupes(by('dupe'));
  const changes = [...m.changes.grew, ...m.changes.shrank];
  const tabs = [
    ['large', 'Large files', by('large').length], ['dupes', 'Duplicates', dupeGroups.length], ['downloads', 'Old downloads', by('download').length],
    ['changes', 'What changed', changes.length], ['explore', 'Explore', null], ['history', 'History', m.history.length],
  ];
  const head = `<div class="tabs" role="tablist">${tabs.map(([k, l, n]) =>
    `<button class="tab" role="tab" data-action="tab" data-val="${k}" aria-selected="${state.tab === k}">${l}${n !== null ? `<span class="num">${n}</span>` : ''}</button>`).join('')}</div>`;
  let body = '';
  switch (state.tab) {
    case 'large': {
      const list = by('large');
      body = `<p class="intro">Single files of 1 GB or more in your own folders, biggest first. Old and forgotten ones are usually the best to move to an external drive or delete.</p>`
        + (list.length ? `<ol class="rows">${list.map(i => rowHtml(i)).join('')}</ol>` : `<div class="empty">No files of 1 GB or more outside system folders.</div>`);
      break;
    }
    case 'dupes': {
      const waste = dupeGroups.reduce((s, g) => s + g.size * (g.copies.length - 1), 0);
      body = `<p class="intro">Files of 100 MB or more that exist more than once.${dupeGroups.length ? ` Removing the extra copies frees <b>${fmt(waste)}</b>.` : ''} PC Scan always keeps at least one copy.</p>`
        + (dupeGroups.length ? dupeGroups.map(dupeHtml).join('') : `<div class="empty">No duplicate files found.</div>`);
      break;
    }
    case 'downloads': {
      const list = by('download');
      body = `<p class="intro">Installers, archives and disk images in Downloads that are older than 30 days.</p>`
        + (list.length ? `<ol class="rows">${list.map(i => rowHtml(i)).join('')}</ol>` : `<div class="empty">Nothing old in Downloads.</div>`);
      break;
    }
    case 'changes': {
      const since = m.changes.since;
      const g = m.changes.grew.map(id => state.items.get(id)).filter(Boolean), s = m.changes.shrank.map(id => state.items.get(id)).filter(Boolean);
      body = !since ? `<div class="empty">This is the first scan. From the next one on, this shows which folders grew or shrank.</div>`
        : `<p class="intro">Folders that changed by 0.5 GB or more since <b>${fmtDate(since)}</b>. When a single subfolder explains the change, only that one is shown.</p>`
        + (g.length ? `<div class="group-h"><h3>Grew</h3></div><ol class="rows">${g.map(changeRow).join('')}</ol>` : `<div class="empty">Nothing grew by 0.5 GB or more.</div>`)
        + (s.length ? `<div class="group-h"><h3>Shrank</h3></div><ol class="rows">${s.map(changeRow).join('')}</ol>` : '');
      break;
    }
    case 'explore': body = exploreHtml(); break;
    case 'history': body = historyHtml(m); break;
  }
  return head + `<div class="panel" role="tabpanel">${body}</div>`;
}

function groupDupes(list) {
  const map = new Map();
  for (const i of list) { if (!map.has(i.group)) map.set(i.group, []); map.get(i.group).push(i); }
  return [...map.values()].map(copies => ({ copies, size: Math.max(...copies.map(c => c.bytes + (c.freed || 0))), verified: copies[0].verified }));
}

function dupeHtml(g) {
  const name = (g.copies.find(c => c.keep) || g.copies[0]).name;
  return `<div class="dupe"><header><div><b>${esc(name)}</b> <span class="muted">· ${fmt(g.size)} each · ${plural(g.copies.length, 'copy', 'copies')}</span></div>
    <span class="tag ${g.verified ? 'good' : 'plain'}">${g.verified ? 'Identical, checked byte by byte' : 'Very likely identical'}</span></header>
    <ol class="rows">${g.copies.map(i => rowHtml(i)).join('')}</ol></div>`;
}

function changeRow(it) {
  return `<li class="row" data-id="${it.id}"><div class="size" style="color:${it.delta > 0 ? 'var(--reb)' : 'var(--safe)'}">${fmtSigned(it.delta)}<small>now ${fmt(it.bytes)}</small></div>
    <div class="main"><div class="title"><span class="name">${esc(it.name)}</span>${it.isNew ? '<span class="tag plain">New</span>' : ''}</div><div class="path">${esc(it.path)}</div></div>
    <div class="actions"><button class="btn" data-action="open">${ic('folder')}Open folder</button>
    <button class="btn" data-action="explore-path" data-path="${esc(it.path)}">Explore</button></div></li>`;
}

function exploreHtml() {
  const v = state.explore;
  if (!v) { if (!state.exploreLoading) loadNode(''); return `<div class="empty">Loading…</div>`; }
  const crumbs = v.crumbs.map(c => `<button data-action="node" data-node="${c.id}">${esc(c.name)}</button>`).join(`<span class="sep">${ic('chevron')}</span>`);
  const max = Math.max(1, ...v.dirs.map(d => d.bytes), ...v.files.map(f => f.bytes));
  const dirRows = v.dirs.map(d => `<li class="xrow"><button class="xname" data-action="node" data-node="${d.id}">${ic('folder')}<span>${esc(d.name)}</span></button>
    <div class="xbar"><span style="width:${(d.bytes / max * 100).toFixed(1)}%"></span></div><span class="size">${fmt(d.bytes)}</span>
    <button class="btn icon" data-action="open-node" data-node="${d.id}" title="Open in File Explorer" aria-label="Open ${esc(d.name)} in File Explorer">${ic('external')}</button></li>`).join('');
  const fileRows = v.files.map(f => `<li class="xrow file"><span class="xname">${ic('file')}<span title="Changed ${esc(ago(f.modified))}">${esc(f.name)}</span></span>
    <div class="xbar"><span style="width:${(f.bytes / max * 100).toFixed(1)}%"></span></div><span class="size">${fmt(f.bytes)}</span>
    <button class="btn icon" data-action="open-node" data-node="${f.id}" title="Show in File Explorer" aria-label="Show ${esc(f.name)} in File Explorer">${ic('external')}</button></li>`).join('');
  return `<div class="crumbs">${crumbs}<span class="muted" style="margin-left:8px">${fmt(v.bytes)}</span>
      <span style="flex:1"></span><button class="btn" data-action="open-node" data-node="${v.id}">${ic('folder')}Open this folder</button></div>
    ${state.exploreLoading ? `<div class="xsub">Measuring… large folders can take a few seconds.</div>` : ''}
    ${v.dirs.length ? `<ul class="xlist">${dirRows}</ul>` : ''}${v.moreDirs ? `<div class="xsub">…and ${plural(v.moreDirs, 'smaller folder')}</div>` : ''}
    ${v.fileCount ? `<div class="xsub">${plural(v.fileCount, 'file')} directly in this folder, ${fmt(v.filesBytes)}${v.fileCount > v.files.length ? `. Largest ${v.files.length}:` : ':'}</div><ul class="xlist">${fileRows}</ul>` : ''}
    ${!v.dirs.length && !v.fileCount ? `<div class="empty">This folder is empty.</div>` : ''}`;
}

async function loadNode(id) {
  state.exploreLoading = true;
  if (state.explore) renderTabs();
  try { state.explore = await api('/api/children' + (id ? `?id=${encodeURIComponent(id)}` : '')); }
  catch (e) { toast(e.message, 'bad'); }
  state.exploreLoading = false;
  if (state.tab === 'explore') renderTabs();
}

function historyHtml(m) {
  const pts = m.history.map(p => ({ t: +new Date(p.at), v: p.free / GB, total: p.total / GB })).filter(p => !isNaN(p.t));
  if (pts.length < 2) return `<div class="empty">One scan so far. Each scan adds a point here, and after a few days PC Scan can forecast when the drive fills up.</div>`;
  const f = m.forecast, total = m.drive.total / GB, floor = total * 0.05;
  const W = 760, H = 240, L = 46, R = 16, T = 12, B = 28;
  const tEnd = f.trend === 'losing' && f.fullDate ? Math.max(pts.at(-1).t, +new Date(f.fullDate)) : pts.at(-1).t;
  const t0 = pts[0].t, span = Math.max(864e5, tEnd - t0);
  const vmax = Math.max(...pts.map(p => p.v)) * 1.1, vmin = 0;
  const x = t => L + (t - t0) / span * (W - L - R);
  const y = v => T + (1 - (v - vmin) / (vmax - vmin)) * (H - T - B);
  const ticks = [0, 0.25, 0.5, 0.75, 1].map(k => vmin + k * (vmax - vmin));
  const grid = ticks.map(v => `<line x1="${L}" x2="${W - R}" y1="${y(v)}" y2="${y(v)}"/><text x="${L - 8}" y="${y(v) + 4}" text-anchor="end">${Math.round(v)} GB</text>`).join('');
  const line = pts.map((p, i) => `${i ? 'L' : 'M'}${x(p.t).toFixed(1)},${y(p.v).toFixed(1)}`).join('');
  const last = pts.at(-1);
  const fc = f.trend === 'losing' && f.fullDate
    ? `<path class="fc" d="M${x(last.t)},${y(last.v)}L${x(+new Date(f.fullDate))},${y(floor)}"/><text x="${x(+new Date(f.fullDate))}" y="${y(floor) - 8}" text-anchor="end" style="fill:var(--bad)">nearly full ~${fmtDate(f.fullDate)}</text>` : '';
  const xl = `<text x="${L}" y="${H - 6}">${fmtDate(t0)}</text><text x="${W - R}" y="${H - 6}" text-anchor="end">${fmtDate(tEnd)}</text>`;
  const rows = [...m.history].reverse().slice(0, 30).map(p => `<tr><td>${fmtDate(p.at, true)}</td><td>${fmt(p.free)}</td><td>${(p.free / p.total * 100).toFixed(1)}%</td></tr>`).join('');
  return `<p class="intro">Free space at each scan${f.trend === 'losing' ? ', with the forecast (dashed) to 5% free' : ''}.</p>
    <div class="chart"><svg viewBox="0 0 ${W} ${H}" role="img" aria-label="Free space over time"><g class="grid">${grid}</g>
    <line class="floor" x1="${L}" x2="${W - R}" y1="${y(floor)}" y2="${y(floor)}"/>${xl}
    <path class="line" d="${line}"/>${fc}${pts.map(p => `<circle cx="${x(p.t)}" cy="${y(p.v)}" r="3.5"><title>${fmtDate(p.t, true)}: ${p.v.toFixed(1)} GB free</title></circle>`).join('')}</svg></div>
    <table class="simple"><tr><th>Scan</th><th>Free</th><th>Free %</th></tr>${rows}</table>`;
}

// ---------- session bar ----------
function renderSession() {
  const s = state.session;
  if (!s || !state.model) { $('#sessionbar').innerHTML = ''; return; }
  const d = s.freeDelta;
  const delta = Math.abs(d) >= 50 * MB ? `<span class="${d > 0 ? 'up' : 'down'}">${fmtSigned(d)} since the scan</span>` : '';
  const bin = s.bin.bytes > 0
    ? `<div class="bin"><span>Recycle Bin holds <b>${fmt(s.bin.bytes)}</b>.${s.moved > 0 ? ' The space comes back when you empty it.' : ''}</span>
       <button class="btn" data-action="open-bin">Open</button><button class="btn primary" data-action="empty-bin">Empty bin</button></div>` : '';
  $('#sessionbar').innerHTML = `<div class="sbar"><div><span class="k">Free now</span><b>${fmt(s.freeNow)}</b>${delta}</div>
    ${s.moved > 0 ? `<div><span class="k">Cleaned this session</span><b>${fmt(s.moved)}</b></div>` : ''}${bin}</div>`;
}

// ---------- actions ----------
function setItem(ci) {
  state.items.set(ci.id, ci);
  const m = state.model, k = m.items.findIndex(i => i.id === ci.id);
  if (k >= 0) m.items[k] = ci;
}

function refresh() { const y = scrollY; renderAll(); scrollTo(0, y); }

async function withBusy(id, fn) {
  state.busy.add(id); refresh();
  try { return await fn(); }
  finally { state.busy.delete(id); refresh(); }
}

function confirmBox(title, html, okLabel = 'Move to Recycle Bin') {
  const dlg = $('#confirm');
  $('#cTitle').textContent = title;
  $('#cBody').innerHTML = html;
  $('#cOk').textContent = okLabel;
  dlg.returnValue = '';
  dlg.showModal();
  return new Promise(res => dlg.addEventListener('close', () => res(dlg.returnValue === 'ok'), { once: true }));
}

function recycleNotes(it) {
  const n = [];
  if (it.kind === 'build' && it.command) n.push(`<p class="note">To bring it back later, run <code>${esc(it.command)}</code> in the project folder.</p>`);
  if (it.kind === 'build' && !it.stale) n.push(`<p class="note warn">You edited this project recently. Removing it means a full reinstall or rebuild next time.</p>`);
  if (it.synced) n.push(`<p class="note warn">This file is in a cloud-synced folder. Removing it here removes it from the cloud too.</p>`);
  if (it.section === 'dupe') {
    const keep = [...state.items.values()].find(i => i.group === it.group && i.keep);
    n.push(it.keep ? `<p class="note warn">This is the copy PC Scan suggests keeping (the oldest).</p>`
      : keep ? `<p class="note">The copy that stays:<br><span class="path">${esc(keep.path)}</span></p>` : '');
  }
  n.push(`<p>You can restore it from the Recycle Bin. Files that are in use are skipped. If something is too big for the Recycle Bin, Windows asks before deleting it for good.</p>`);
  return n.join('');
}

async function doRecycle(it, quiet) {
  const r = await api('/api/recycle', { id: it.id });
  setItem(r.item); state.session = r.session;
  if (!quiet) {
    let msg = r.freed > 0 ? `Moved ${fmt(r.freed)} to the Recycle Bin.` : 'Nothing could be moved.';
    if (r.skipped) msg += ` ${plural(r.skipped, 'item')} in use ${r.skipped === 1 ? 'was' : 'were'} skipped. Close the program using ${r.skipped === 1 ? 'it' : 'them'} and try again.`;
    if (r.blocked) msg += ` ${plural(r.blocked, 'protected item')} left alone.`;
    if (r.cancelled) msg = 'Stopped: you chose not to delete permanently. ' + (r.freed > 0 ? `${fmt(r.freed)} was moved before that.` : '');
    toast(msg, r.freed > 0 ? 'ok' : 'info');
  }
  return r;
}

const actions = {
  async open(it) {
    await api('/api/open', { id: it.id });
    state.opened = [it.id, ...state.opened.filter(x => x !== it.id)].slice(0, 6);
    toast('Opened in File Explorer. Delete what you like there; when you come back, PC Scan re-measures it.', 'info');
  },
  async settings(it) { await api('/api/open', { id: it.id, what: 'settings' }); },
  async copy(it) { await navigator.clipboard.writeText(it.command); toast(`Copied: ${it.command}`, 'info'); },
  async remeasure(it) {
    const r = await withBusy(it.id, () => api('/api/remeasure', { id: it.id }));
    setItem(r.item); state.session = r.session; refresh();
    toast(r.freed > 0 ? `${fmt(r.freed)} less than before. Nice.` : `Still ${fmt(r.item.bytes)}.`, r.freed > 0 ? 'ok' : 'info');
  },
  async recycle(it) {
    const count = it.targetCount > 1 ? ` · ${plural(it.targetCount, 'item')}` : '';
    const ok = await confirmBox(`Move “${it.name}” to the Recycle Bin?`, `<div class="figure">${fmt(it.bytes)}<span class="muted" style="font-size:14px;font-weight:500">${count}</span></div>
      ${it.why ? `<p>${esc(it.why)}</p>` : ''}${it.open !== 'bin' ? `<p class="path">${esc(it.path)}</p>` : ''}${recycleNotes(it)}`);
    if (!ok) return;
    await withBusy(it.id, () => doRecycle(it));
  },
  async 'empty-bin'() {
    const b = state.session?.bin || { bytes: 0, count: 0 };
    const ok = await confirmBox('Empty the Recycle Bin?', `<div class="figure">${fmt(b.bytes)}<span class="muted" style="font-size:14px;font-weight:500"> · ${plural(b.count, 'item')}</span></div>
      <p class="note warn">This deletes everything in the Recycle Bin for good, including things you deleted before today. It cannot be undone.</p>
      <p>Want to check first? Cancel and use <b>Open</b> to look through it.</p>`, 'Empty Recycle Bin');
    if (!ok) return;
    const r = await api('/api/empty-bin', {});
    state.session = r.session;
    for (const i of state.items.values()) if (i.kind === 'bin') { const x = await api('/api/remeasure', { id: i.id }); setItem(x.item); state.session = x.session; }
    refresh();
    toast(`Recycle Bin emptied. ${fmt(state.session.freeNow)} free now.`, 'ok');
  },
  async 'open-bin'() { await api('/api/open', { what: 'bin' }); },
  async 'clean-all'() {
    const list = state.model.quickWins.map(id => state.items.get(id)).filter(i => i && i.recyclable && i.bytes > 0);
    const total = list.reduce((s, i) => s + i.bytes, 0);
    const ok = await confirmBox(`Clean all ${list.length} quick wins?`, `<div class="figure">${fmt(total)}</div>
      <ul>${list.map(i => `<li>${esc(i.name)} <span class="muted">${fmt(i.bytes)}</span></li>`).join('')}</ul>
      <p class="note">Close VS Code, Chrome and Edge first so their caches can be cleared. Anything in use is skipped. Everything goes to the Recycle Bin.</p>`, `Clean all ${list.length}`);
    if (!ok) return;
    let freed = 0, skipped = 0;
    for (const it of list) {
      try { const r = await withBusy(it.id, () => doRecycle(it, true)); freed += r.freed; skipped += r.skipped; if (r.cancelled) break; }
      catch (e) { toast(`${it.name}: ${e.message}`, 'bad'); }
    }
    toast(`Moved ${fmt(freed)} to the Recycle Bin.${skipped ? ` ${plural(skipped, 'item')} in use skipped.` : ''} Empty the bin to get the space back.`, 'ok');
  },
};

async function onClick(e) {
  const el = e.target.closest('[data-action]');
  if (!el || state.dead) return;
  const act = el.dataset.action;
  try {
    switch (act) {
      case 'rescan': await api('/api/scan', {}); pollStatus(); return;
      case 'report': await api('/api/report', {}); toast('Opened the saved report.', 'info'); return;
      case 'filter': state.filter = el.dataset.val; refresh(); return;
      case 'tab': state.tab = el.dataset.val; renderTabs(); return;
      case 'node': loadNode(el.dataset.node); return;
      case 'open-node': await api('/api/open', { id: el.dataset.node }); return;
      case 'explore-path': await explorePath(el.dataset.path); return;
    }
    if (actions[act] && !el.closest('[data-id]')) { await actions[act](); return; }
    const id = el.closest('[data-id]')?.dataset.id;
    const it = id && state.items.get(id);
    if (it && actions[act]) await actions[act](it);
  } catch (err) { if (!state.dead) toast(err.message || 'Something went wrong.', 'bad'); refresh(); }
}

// Walk the explorer down to a folder (used from "What changed").
async function explorePath(path) {
  state.tab = 'explore';
  state.explore = await api('/api/children');
  for (let guard = 0; guard < 12; guard++) {
    const v = state.explore;
    if (v.path.toLowerCase() === path.toLowerCase()) break;
    const next = v.dirs.find(d => path.toLowerCase().startsWith((v.path.replace(/\\$/, '') + '\\' + d.name).toLowerCase()));
    if (!next) break;
    state.explore = await api('/api/children?id=' + encodeURIComponent(next.id));
  }
  renderTabs();
  $('#tabsCard').scrollIntoView({ behavior: 'smooth', block: 'start' });
}

// When you come back from File Explorer, re-measure what you opened.
async function onFocus() {
  if (!state.model || state.dead || Date.now() - state.lastFocusCheck < 3000) return;
  state.lastFocusCheck = Date.now();
  let freed = 0;
  const names = [];
  for (const id of state.opened) {
    const it = state.items.get(id);
    if (!it || state.busy.has(id)) continue;
    try {
      const r = await api('/api/remeasure', { id });
      setItem(r.item); state.session = r.session;
      if (r.freed > 0) { freed += r.freed; names.push(it.name); }
    } catch { }
  }
  if (!state.opened.length) { try { state.session = await api('/api/session'); } catch { } }
  refresh();
  if (freed > 0) toast(`You freed ${fmt(freed)} in ${names.slice(0, 2).join(', ')}${names.length > 2 ? '…' : ''}.`, 'ok');
}

function toast(msg, kind = 'ok') {
  const el = document.createElement('div');
  el.className = `toast ${kind}`;
  el.textContent = msg;
  $('#toasts').append(el);
  setTimeout(() => el.remove(), kind === 'bad' ? 9000 : 6000);
}

document.addEventListener('click', onClick);
window.addEventListener('focus', onFocus);
setInterval(() => { if (!state.dead) api('/api/ping', {}).catch(() => { }); }, 15000);
pollStatus();
