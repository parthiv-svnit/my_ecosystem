/// The page a browser gets from QuickDrop: the shared files (or the storage) to browse
/// and download. Everything is inline - the device may be on a hotspot with no internet.
///
/// While open it checks every few seconds that the device still answers. When it stops
/// (the device's address changed), it asks the device's other addresses and then every
/// address on its network for the same QuickDrop, and moves there, offering to start again
/// the downloads the change cut off.
const quickDropPage = r'''<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="color-scheme" content="dark">
<title>QuickDrop</title>
<style>
:root{--bg:#0b0d12;--surface:#12151c;--raised:#181c26;--field:#1e2330;--border:#232836;--text:#e8eaf0;--muted:#9aa2b3;--faint:#687087;--accent:#6366f1;--accent2:#8e92fa;--soft:rgba(99,102,241,.16);--ok:#4ade80;--warn:#fbbf24}
*{box-sizing:border-box}
html,body{margin:0;background:var(--bg);color:var(--text);font:15px/1.45 system-ui,-apple-system,"Segoe UI",Roboto,sans-serif}
.wrap{max-width:1000px;margin:0 auto;padding:16px}
header{display:flex;flex-wrap:wrap;gap:12px;align-items:center;justify-content:space-between;margin:4px 0 18px}
.brand{display:flex;align-items:center;gap:10px;min-width:0}
.brand svg{flex:none;color:var(--accent2)}
h1{font-size:22px;margin:0;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.sub{color:var(--muted);font-size:13px}
.search{position:relative;flex:1 1 260px;max-width:360px}
.search input{width:100%;padding:9px 12px 9px 36px;border-radius:10px;border:1px solid var(--border);background:var(--field);color:var(--text);font:inherit}
.search input:focus{outline:2px solid var(--accent);border-color:transparent}
.search svg{position:absolute;left:11px;top:50%;transform:translateY(-50%);color:var(--faint)}
.banner{background:linear-gradient(135deg,rgba(99,102,241,.22),rgba(99,102,241,.06));border:1px solid rgba(99,102,241,.45);border-radius:16px;padding:22px;text-align:center;margin-bottom:18px}
.banner h2{margin:6px 0 4px;font-size:22px}
.banner p{margin:0 0 16px;color:#c7c9f9}
.btn{display:inline-flex;align-items:center;gap:8px;border:0;border-radius:10px;padding:10px 16px;font:600 15px system-ui,sans-serif;cursor:pointer;background:var(--accent);color:#fff;text-decoration:none}
.btn:disabled{background:#3a3f52;color:#8a90a3;cursor:not-allowed}
.btn.big{padding:13px 26px;font-size:17px;border-radius:999px}
.btn.ghost{background:var(--field);color:var(--text)}
.bar{display:flex;align-items:center;gap:10px;justify-content:space-between;margin-bottom:10px}
.crumbs{display:flex;flex-wrap:wrap;align-items:center;gap:4px;color:var(--muted);font-size:14px;min-width:0}
.crumbs a{color:var(--muted);text-decoration:none;padding:2px 4px;border-radius:6px}
.crumbs a:hover{color:var(--text);background:var(--field)}
.crumbs span{color:var(--faint)}
.tools{display:flex;gap:8px;align-items:center;flex:none}
select{background:var(--field);color:var(--text);border:1px solid var(--border);border-radius:10px;padding:8px;font:inherit}
.list{background:var(--surface);border:1px solid var(--border);border-radius:14px;overflow:hidden}
.row{display:flex;align-items:center;gap:12px;padding:10px 14px;border-top:1px solid var(--border);cursor:pointer;min-height:56px}
.row:first-child{border-top:0}
.row:hover{background:var(--raised)}
.row.head{cursor:default;color:var(--muted);font-size:12px;text-transform:uppercase;letter-spacing:.04em;min-height:0;background:#0f1218}
.row input{width:18px;height:18px;accent-color:var(--accent);flex:none;cursor:pointer}
.ico{width:36px;height:36px;border-radius:10px;display:grid;place-items:center;flex:none;background:var(--soft);color:var(--accent2)}
.ico.dir{background:rgba(245,158,11,.14);color:var(--warn)}
.name{flex:1;min-width:0}
.name b{display:block;font-weight:500;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.name small{color:var(--muted)}
.dl{flex:none;background:none;border:0;color:var(--muted);padding:8px;border-radius:8px;cursor:pointer}
.dl:hover{color:var(--text);background:var(--field)}
.empty{padding:40px 16px;text-align:center;color:var(--muted)}
.notice{position:sticky;top:0;z-index:5;margin:-16px -16px 16px;padding:10px 16px;background:#3b2f10;color:#fde68a;font-size:14px;display:none;align-items:center;gap:10px}
.notice.ok{background:#12301f;color:#bbf7d0}
.notice .spin{width:16px;height:16px;border:2px solid currentColor;border-right-color:transparent;border-radius:50%;animation:s 1s linear infinite;flex:none}
@keyframes s{to{transform:rotate(360deg)}}
.resume{background:var(--surface);border:1px solid var(--border);border-radius:14px;padding:12px 14px;margin-bottom:16px;display:none}
.resume h3{margin:0 0 8px;font-size:15px}
.resume div{display:flex;align-items:center;gap:10px;justify-content:space-between;padding:6px 0;border-top:1px solid var(--border)}
.resume div span{min-width:0;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
footer{color:var(--faint);font-size:12px;text-align:center;margin:18px 0 8px}
.hide{display:none!important}
@media (max-width:560px){h1{font-size:19px}.hide-sm{display:none}.row{padding:10px}}
</style>
</head>
<body>
<div class="wrap">
  <div class="notice" id="notice"><div class="spin" id="spin"></div><span id="noticeText"></span></div>
  <header>
    <div class="brand">
      <svg width="30" height="30" viewBox="0 0 24 24" fill="currentColor"><path d="M13 2 4 14h7l-1 8 9-12h-7z"/></svg>
      <div style="min-width:0"><h1 id="title">QuickDrop</h1><div class="sub" id="subtitle">Connecting…</div></div>
    </div>
    <label class="search" id="searchBox">
      <svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><circle cx="11" cy="11" r="7"/><path d="m20 20-3.5-3.5"/></svg>
      <input type="search" id="search" placeholder="Search this folder" autocomplete="off">
    </label>
  </header>

  <div class="resume" id="resume"><h3>Downloads that the address change may have cut off</h3><div id="resumeList"></div></div>

  <div class="banner hide" id="banner">
    <svg width="44" height="44" viewBox="0 0 24 24" fill="none" stroke="#8e92fa" stroke-width="1.8"><path d="M12 3v12m0 0-5-5m5 5 5-5M4 17v2a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2v-2"/></svg>
    <h2 id="bannerTitle">Files ready</h2>
    <p id="bannerText">Shared with you over this network.</p>
    <button class="btn big" id="all">Download all</button>
  </div>

  <div class="bar">
    <nav class="crumbs" id="crumbs"></nav>
    <div class="tools">
      <select id="sort" aria-label="Sort"><option value="name">Name</option><option value="new">Newest</option><option value="big">Largest</option></select>
      <button class="btn" id="dlSel" disabled>
        <svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2"><path d="M12 4v11m0 0-4.5-4.5M12 15l4.5-4.5M5 20h14"/></svg>
        <span id="dlSelText">Download</span>
      </button>
    </div>
  </div>
  <div class="list" id="list"><div class="empty">Loading…</div></div>
  <footer>QuickDrop · sharing stops when it’s turned off on the device</footer>
</div>
<script>
'use strict';
const $ = id => document.getElementById(id);
const S = {info: null, path: '', entries: [], sel: new Set(), started: [], searching: false, fails: 0};
const enc = encodeURIComponent;
const ICON_FILE = '<svg width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><path d="M14 3H7a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V8z"/><path d="M14 3v5h5"/></svg>';
const ICON_IMG = '<svg width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><rect x="3" y="3" width="18" height="18" rx="3"/><circle cx="9" cy="9" r="2"/><path d="m21 15-5-5L5 21"/></svg>';
const ICON_VID = '<svg width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><rect x="3" y="5" width="13" height="14" rx="2"/><path d="m16 10 5-3v10l-5-3z"/></svg>';
const ICON_AUD = '<svg width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><path d="M9 18V5l12-2v13"/><circle cx="6" cy="18" r="3"/><circle cx="18" cy="16" r="3"/></svg>';
const ICON_DIR = '<svg width="18" height="18" viewBox="0 0 24 24" fill="currentColor"><path d="M3 6a2 2 0 0 1 2-2h4l2 2h8a2 2 0 0 1 2 2v10a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2z"/></svg>';
const ICON_DL = '<svg width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2"><path d="M12 4v11m0 0-4.5-4.5M12 15l4.5-4.5M5 20h14"/></svg>';

function esc(s) { return String(s).replace(/[&<>"']/g, c => ({'&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;'})[c]); }
function bytes(n) { if (!n) return '0 B'; const u = ['B', 'KB', 'MB', 'GB', 'TB']; const i = Math.min(4, Math.floor(Math.log(n) / Math.log(1024))); return (n / Math.pow(1024, i)).toFixed(i ? 1 : 0) + ' ' + u[i]; }
function when(ms) { if (!ms) return ''; const d = new Date(ms); return d.toLocaleDateString(undefined, {day: 'numeric', month: 'short', year: d.getFullYear() === new Date().getFullYear() ? undefined : 'numeric'}) + ' ' + d.toLocaleTimeString(undefined, {hour: '2-digit', minute: '2-digit'}); }
function icon(e) {
  if (e.dir) return '<div class="ico dir">' + ICON_DIR + '</div>';
  const x = (e.name.split('.').pop() || '').toLowerCase();
  const i = /^(jpe?g|png|gif|webp|heic|bmp|svg)$/.test(x) ? ICON_IMG : /^(mp4|mkv|webm|mov|avi|3gp)$/.test(x) ? ICON_VID : /^(mp3|m4a|ogg|wav|flac|aac|opus)$/.test(x) ? ICON_AUD : ICON_FILE;
  return '<div class="ico">' + i + '</div>';
}

async function api(u) { const r = await fetch(u, {cache: 'no-store'}); if (!r.ok) throw new Error('HTTP ' + r.status); return r.json(); }

function readHash() {
  const h = new URLSearchParams(location.hash.slice(1));
  S.path = h.get('p') || '';
  try { const r = JSON.parse(h.get('r') || '[]'); if (Array.isArray(r) && r.length) showResume(r); } catch (_) {}
}
function writeHash() { history.replaceState(null, '', '#p=' + enc(S.path)); }

async function init() {
  readHash();
  try {
    S.info = await api('/api/info');
  } catch (e) { $('subtitle').textContent = 'Couldn’t reach the device'; return; }
  document.title = S.info.title + ' · QuickDrop';
  $('title').textContent = S.info.title;
  const shared = S.info.mode === 'shared';
  $('subtitle').textContent = shared ? 'Shared with you' : 'Its storage, shared with you';
  let top = [];
  try { top = (await api('/api/list?p=')).entries; } catch (_) {}
  S.rootNames = {}; top.forEach(e => S.rootNames[e.p] = e.name);
  await load();
  if (shared && top.length) {
    const one = top.length === 1 && !top[0].dir;
    $('banner').classList.remove('hide');
    $('bannerTitle').textContent = one ? top[0].name : top.length + ' items ready';
    $('bannerText').textContent = one ? bytes(top[0].size) + ' · shared with you over this network' : 'Shared with you over this network. Download them all as one .zip, or pick below.';
    $('all').textContent = one ? 'Download' : 'Download all (.zip)';
    $('all').onclick = () => one ? download({p: top[0].p, name: top[0].name, dir: false}) : start('/zip?name=' + enc(S.info.title), S.info.title + '.zip');
  }
  setInterval(watch, 3000);
  setInterval(() => api('/api/info').then(i => { if (i.session === S.info.session) S.info = i; }).catch(() => {}), 20000);
}

async function load() {
  $('list').innerHTML = '<div class="empty">Loading…</div>';
  let r;
  try { r = await api('/api/list?p=' + enc(S.path)); }
  catch (e) { if (S.path) { S.path = ''; writeHash(); return load(); } $('list').innerHTML = '<div class="empty">Couldn’t open this.</div>'; return; }
  S.entries = r.entries; S.sel.clear(); S.denied = !!r.denied;
  $('search').value = '';
  crumbs(); render();
}

function open(p) { S.path = p; writeHash(); load(); window.scrollTo(0, 0); }

function crumbs() {
  const top = S.info.mode === 'shared' ? 'Shared' : 'Storage';
  const parts = S.path ? S.path.split('/') : [];
  let html = '<a href="#" data-p="">' + esc(top) + '</a>';
  let acc = '';
  parts.forEach((part, i) => {
    acc = i ? acc + '/' + part : part;
    const label = i === 0 ? (S.rootNames && S.rootNames[part]) || '…' : part;
    html += '<span>/</span><a href="#" data-p="' + esc(acc) + '">' + esc(label) + '</a>';
  });
  $('crumbs').innerHTML = html;
}
$('crumbs').addEventListener('click', e => { const a = e.target.closest('a'); if (!a) return; e.preventDefault(); open(a.dataset.p); });

function shown() {
  const q = $('search').value.trim().toLowerCase();
  const by = $('sort').value;
  return S.entries.filter(e => !q || e.name.toLowerCase().includes(q)).sort((a, b) => {
    if (a.dir !== b.dir) return a.dir ? -1 : 1;
    if (by === 'new') return b.mtime - a.mtime;
    if (by === 'big') return b.size - a.size;
    return a.name.localeCompare(b.name, undefined, {numeric: true, sensitivity: 'base'});
  });
}

function render() {
  const list = shown();
  let html = '<div class="row head"><input type="checkbox" id="selAll" aria-label="Select all"><div class="name">Name</div></div>';
  if (S.path) {
    const up = S.path.split('/').slice(0, -1).join('/');
    html += '<div class="row" data-open="' + esc(up) + '"><span style="width:18px"></span><div class="ico dir">' + ICON_DIR + '</div><div class="name"><b>..</b><small>Up one folder</small></div></div>';
  }
  if (!list.length) html += '<div class="empty">' + (S.denied ? 'The device didn’t allow opening this folder.' : $('search').value ? 'Nothing here matches.' : 'This folder is empty.') + '</div>';
  for (const e of list) {
    const meta = e.dir ? 'Folder' + (e.mtime ? ' · ' + when(e.mtime) : '') : bytes(e.size) + (e.mtime ? ' · ' + when(e.mtime) : '');
    html += '<div class="row" data-p="' + esc(e.p) + '">' +
      '<input type="checkbox" class="pick" data-p="' + esc(e.p) + '"' + (S.sel.has(e.p) ? ' checked' : '') + ' aria-label="Select">' +
      icon(e) + '<div class="name"><b>' + esc(e.name) + '</b><small>' + esc(meta) + '</small></div>' +
      '<button class="dl" data-dl="' + esc(e.p) + '" title="' + (e.dir ? 'Download folder as .zip' : 'Download') + '">' + ICON_DL + '</button></div>';
  }
  $('list').innerHTML = html;
  $('selAll').checked = list.length > 0 && list.every(e => S.sel.has(e.p));
  $('selAll').onchange = ev => { list.forEach(e => ev.target.checked ? S.sel.add(e.p) : S.sel.delete(e.p)); render(); };
  selBtn();
}

function selBtn() {
  const n = S.sel.size;
  $('dlSel').disabled = !n;
  $('dlSelText').textContent = n ? 'Download (' + n + ')' : 'Download';
}

$('list').addEventListener('click', e => {
  const t = e.target;
  if (t.classList.contains('pick')) { t.checked ? S.sel.add(t.dataset.p) : S.sel.delete(t.dataset.p); selBtn(); return; }
  if (t.id === 'selAll') return;
  const dl = t.closest('[data-dl]');
  const byP = p => S.entries.find(x => x.p === p);
  if (dl) { const en = byP(dl.dataset.dl); if (en) download(en); return; }
  const row = t.closest('.row');
  if (!row || row.classList.contains('head')) return;
  if (row.dataset.open !== undefined) return open(row.dataset.open);
  const en = byP(row.dataset.p);
  if (!en) return;
  en.dir ? open(en.p) : download(en);
});
$('search').addEventListener('input', render);
$('sort').addEventListener('change', render);
$('dlSel').addEventListener('click', () => {
  const picked = S.entries.filter(e => S.sel.has(e.p));
  if (picked.length === 1) return download(picked[0]);
  const here = S.path ? (S.path.split('/').pop() || 'Files') : S.info.title;
  start('/zip?' + picked.map(e => 'p=' + enc(e.p)).join('&') + '&name=' + enc(here + ' (' + picked.length + ')'), here + '.zip');
});

function download(e) { e.dir ? start('/zip?p=' + enc(e.p), e.name + '.zip') : start('/dl?p=' + enc(e.p), e.name); }

function start(url, name) {
  const a = document.createElement('a');
  a.href = url; a.download = name; a.rel = 'noopener';
  document.body.appendChild(a); a.click(); a.remove();
  S.started = S.started.filter(d => d.u !== url).concat([{u: url, n: name}]).slice(-12);
}

function showResume(list) {
  $('resumeList').innerHTML = list.map((d, i) => '<div><span>' + esc(d.n) + '</span><button class="btn ghost" data-i="' + i + '">Download again</button></div>').join('');
  $('resumeList').onclick = e => { const b = e.target.closest('button'); if (!b) return; const d = list[+b.dataset.i]; start(d.u, d.n); b.textContent = 'Started'; b.disabled = true; };
  $('resume').style.display = 'block';
}

function notice(text, ok) {
  $('notice').style.display = text ? 'flex' : 'none';
  $('notice').classList.toggle('ok', !!ok);
  $('spin').style.display = ok ? 'none' : '';
  $('noticeText').textContent = text || '';
}

async function ping(host, ms) {
  const c = new AbortController();
  const t = setTimeout(() => c.abort(), ms);
  try {
    const r = await fetch('http://' + host + '/api/ping', {signal: c.signal, cache: 'no-store', mode: 'cors'});
    const j = await r.json();
    return j.session === S.info.session;
  } catch (_) { return false; } finally { clearTimeout(t); }
}

async function watch() {
  if (S.searching || !S.info) return;
  if (await ping(location.host, 2500)) { S.fails = 0; return; }
  if (++S.fails >= 2) relocate();
}

// The device stopped answering here: look for it at its other addresses, then on the networks it was on.
async function relocate() {
  S.searching = true;
  const port = S.info.port || location.port || 80;
  const here = location.hostname;
  const known = [...new Set([here, ...(S.info.addresses || [])])];
  for (let round = 0; ; round++) {
    notice('Lost the connection to ' + S.info.title + ' — looking for it on the network…');
    if (await ping(location.host, 2000)) { S.searching = false; S.fails = 0; notice(''); return; }
    for (const ip of known) if (ip !== here && await ping(ip + ':' + port, 1500)) return move(ip, port);
    const nets = [...new Set(known.filter(a => /^\d+\.\d+\.\d+\.\d+$/.test(a)).map(a => a.split('.').slice(0, 3).join('.')))];
    for (const net of nets) {
      const ips = []; for (let i = 1; i < 255; i++) ips.push(net + '.' + i);
      for (let k = 0; k < ips.length; k += 32) {
        const batch = ips.slice(k, k + 32).filter(ip => ip !== here);
        const hits = await Promise.all(batch.map(ip => ping(ip + ':' + port, 1500).then(ok => ok ? ip : null)));
        const hit = hits.find(Boolean);
        if (hit) return move(hit, port);
      }
    }
    notice('Can’t find ' + S.info.title + ' on this network. Is QuickDrop still on there? If it moved to another network, scan its QR code again.');
    await new Promise(r => setTimeout(r, round < 3 ? 3000 : 10000));
  }
}

function move(ip, port) {
  notice('Found ' + S.info.title + ' at its new address — moving there…', true);
  const r = S.started.length ? '&r=' + enc(JSON.stringify(S.started)) : '';
  location.replace('http://' + ip + ':' + port + '/#p=' + enc(S.path) + r);
}

init();
</script>
</body>
</html>
''';
