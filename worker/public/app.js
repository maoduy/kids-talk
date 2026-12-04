'use strict';
const $ = (id) => document.getElementById(id);
const esc = (s) => String(s ?? '').replace(/[&<>"]/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' })[c]);
const pad = (n) => String(n).padStart(2, '0');
const hm = (ms) => { const d = new Date(ms); return `${pad(d.getHours())}:${pad(d.getMinutes())}`; };
const dayKey = (ms) => new Date(ms).toDateString();
const dayLabel = (ms) => {
  const d = new Date(ms), t = new Date();
  if (d.toDateString() === t.toDateString()) return 'Hôm nay';
  const y = new Date(t); y.setDate(t.getDate() - 1);
  if (d.toDateString() === y.toDateString()) return 'Hôm qua';
  return `${pad(d.getDate())}/${pad(d.getMonth() + 1)}`;
};
const when = (ms) => (dayKey(ms) === dayKey(Date.now()) ? hm(ms) : `${hm(ms)} ${dayLabel(ms)}`);
const dur = (s) => { s = Math.round(s / 60); return s < 60 ? `${s} phút` : `${Math.floor(s / 60)} giờ ${s % 60 ? (s % 60) + ' ph' : ''}`; };

async function api(path, body) {
  const r = await fetch(path, body === undefined ? { credentials: 'same-origin' } : {
    method: 'POST', credentials: 'same-origin', headers: { 'content-type': 'application/json' }, body: JSON.stringify(body),
  });
  const j = await r.json().catch(() => ({}));
  if (r.status === 401) { showLogin(); throw new Error('401'); }
  if (!r.ok) throw new Error(j.error || r.status);
  return j;
}

// ---------- login ----------
function showLogin() {
  for (const id of ['hdr', 'devBar', 'nav', 'composer', 'recBar', 'tab-chat', 'tab-tasks', 'tab-pc', 'tab-set']) $(id).classList.add('hide');
  $('login').classList.remove('hide');
  stopPoll();
}
// A link from another parent's phone: #i=<invite code>&k=<family key> (the fragment never reaches the relay).
async function fromLink() {
  const h = new URLSearchParams(location.hash.slice(1));
  if (h.get('k')) { try { await KT.set(h.get('k')); } catch (e) { $('loginErr').textContent = e.message; } }
  if (h.get('i')) $('regCode').value = h.get('i');
  if (location.hash) history.replaceState(null, '', location.pathname);
}
async function boot() {
  await KT.load().catch(() => {});
  await fromLink();
  const s = await api('/auth/status');
  if (!s.loggedIn) {
    showLogin();
    if (!s.hasPasskeys) { $('btnLogin').classList.add('hide'); $('loginHint').textContent = 'Chưa có passkey nào. Nhập mã thiết lập để tạo passkey đầu tiên.'; }
    return;
  }
  $('login').classList.add('hide');
  $('hdr').classList.remove('hide');
  $('nav').classList.remove('hide');
  showTab(localStorage.getItem('tab') || 'chat');
  startPoll();
  iceServers().catch(() => {});   // ready before the first call
}
$('btnLogin').onclick = async () => {
  $('loginErr').textContent = '';
  try {
    const { options, cid } = await api('/auth/login/options', {});
    const response = await SimpleWebAuthnBrowser.startAuthentication({ optionsJSON: options });
    await api('/auth/login/verify', { cid, response });
    boot();
  } catch (e) { $('loginErr').textContent = 'Không đăng nhập được: ' + e.message; }
};
$('btnReg').onclick = async () => {
  $('loginErr').textContent = '';
  try {
    const who = document.querySelector('input[name=who]:checked')?.value || 'bo';
    const { options, cid } = await api('/auth/register/options', { code: $('regCode').value, who });
    const response = await SimpleWebAuthnBrowser.startRegistration({ optionsJSON: options });
    await api('/auth/register/verify', { cid, response, name: $('regName').value || navigator.platform });
    boot();
  } catch (e) { $('loginErr').textContent = 'Không tạo được passkey: ' + e.message; }
};

// ---------- tabs ----------
let tab = 'chat';
function showTab(t) {
  tab = t;
  try { localStorage.setItem('tab', t); } catch {}
  for (const n of ['chat', 'tasks', 'pc', 'set']) $('tab-' + n).classList.toggle('hide', n !== t);
  $('composer').classList.toggle('hide', t !== 'chat' || !!rec);
  $('recBar').classList.toggle('hide', t !== 'chat' || !rec);
  for (const b of document.querySelectorAll('nav button')) b.classList.toggle('act', b.dataset.tab === t);
  if (t === 'chat') scrollEnd();
  if (t === 'set') { loadSettings(); renderE2e().catch(() => {}); renderApps(); renderDevList(); $('appWho').value = S.me; }
  render();
}
for (const b of document.querySelectorAll('nav button')) b.onclick = () => showTab(b.dataset.tab);

// ---------- state + polling ----------
let S = { messages: [], tasks: [], devices: [], calls: [], me: 'bo', now: Date.now() };
const PARENT = { bo: 'Bố', me: 'Mẹ' };
// DEV: which child's computer the app is on ('all' = every one). PCDEV: the one shown in "Máy con" when DEV is 'all'.
let DEV = (() => { try { return localStorage.getItem('dev') || 'all'; } catch { return 'all'; } })();
let PCDEV = null;
let lastId = 0, timer = null, busy = false, pollGen = 0;
const devObj = (id) => S.devices.find((d) => d.id === id);
const devName = (id) => devObj(id)?.name || 'con';
const pcDev = () => (DEV === 'all' ? (devObj(PCDEV) ? PCDEV : S.devices[0]?.id) : DEV);
function setDev(id) {
  DEV = id;
  try { localStorage.setItem('dev', id); } catch {}
  lastId = 0; S.messages = []; S.tasks = [];
  $('msgs').dataset.html = '';
  pollGen++; busy = false;
  renderDevBar(); poll();
}
function renderDevBar() {
  const many = S.devices.length > 1;
  $('devBar').classList.toggle('hide', !many);
  if (!many) { if (DEV !== 'all' && !devObj(DEV) && S.devices.length) DEV = 'all'; return; }
  const chips = [...S.devices.map((d) => [d.id, d.name, online(d)]), ['all', 'Tất cả', null]];
  const html = chips.map(([id, name, on]) => `<button data-dev="${esc(id)}" class="${id === DEV ? 'act' : ''}">${on === null ? '' : `<span class="dot ${on ? 'on' : ''}"></span>`}${esc(name)}</button>`).join('');
  if ($('devBar').dataset.html !== html) { $('devBar').innerHTML = html; $('devBar').dataset.html = html; }
  $('txt').placeholder = DEV === 'all' ? 'Nhắn cho tất cả các con…' : `Nhắn cho ${devName(DEV)}…`;
}
document.addEventListener('click', (e) => { const p = e.target.closest('[data-pcdev]'); if (p) { PCDEV = p.dataset.pcdev; renderPc(); } });
document.addEventListener('click', (e) => { const b = e.target.closest('[data-dev]'); if (b) setDev(b.dataset.dev); });
async function poll() {
  if (busy) return;
  busy = true;
  const gen = pollGen;
  try {
    const live = document.visibilityState === 'visible' ? '&live=1' : '';   // the child's status is refreshed while we look
    const j = await api(`/api/state?dev=${encodeURIComponent(DEV)}${live}` + (lastId ? `&since=${lastId}` : ''));
    await openState(j);
    if (gen !== pollGen) return;
    const fresh = j.messages.length > 0;
    if (lastId) S.messages.push(...j.messages); else S.messages = j.messages;
    if (S.messages.length) lastId = S.messages[S.messages.length - 1].id;
    const rc = new Map(j.receipts.map((r) => [r.id, r]));
    for (const m of S.messages) { const r = rc.get(m.id); if (r) { m.delivered_at = r.delivered_at; m.read_at = r.read_at; } }
    Object.assign(S, { tasks: j.tasks, devices: j.devices || [], calls: j.calls || [], me: j.me || 'bo', now: j.now, keyFp: j.keyFp || null });
    renderDevBar();
    render(fresh);
    watchCall();
  } catch (e) { if (e.message !== '401') console.warn(e); }
  if (gen === pollGen) busy = false;
}
// ---------- end-to-end encryption (crypto.js): decrypt what the relay hands us ----------
const PLAIN = new Map();   // ciphertext → plain text
async function op(s) {
  if (!KT.isEnc(s)) return s;
  if (PLAIN.has(s)) return PLAIN.get(s);
  const p = await KT.decText(s);
  if (p !== null) PLAIN.set(s, p);
  return p;
}
const UNREAD = '🔒 Không đọc được: điện thoại này chưa có khóa gia đình (Cài đặt → Mã hóa)';
async function openState(j) {
  for (const m of j.messages) {
    m.sealed = KT.isEnc(m.body);
    const p = await op(m.body);
    m.unread = p === null;
    m.body = p ?? UNREAD;
    if (m.file) {
      m.sealed = KT.isEnc(m.file_name);
      m.file_name = (await op(m.file_name || '')) ?? '🔒 tệp (không đọc được)';
    }
  }
  for (const t of j.tasks) t.title = (await op(t.title)) ?? '🔒 (không đọc được)';
  for (const d of j.devices || []) {
    if (d.status?.e) {
      const p = await op(d.status.e);
      try { Object.assign(d.status, p ? JSON.parse(p) : {}); } catch {}
      delete d.status.e;
    }
    if (d.lock?.msg) d.lock.msg = (await op(d.lock.msg)) ?? '';
    if (d.policy?.p) {
      const p = await op(d.policy.p);
      try { d.policy.rules = p ? JSON.parse(p) : null; } catch { d.policy.rules = null; }
    }
  }
}
// Once the family has a key, a phone without it must not send plaintext (the relay refuses it anyway).
function needKey() {
  if (!S.keyFp || KT.has()) return false;
  alertBox('Điện thoại này chưa có khóa gia đình');
  showTab('set');
  return true;
}
// SDP carries the call's DTLS fingerprints: encrypted + authenticated, the relay cannot sit in the middle.
async function openSdp(s) {
  if (KT.isEnc(s)) {
    const p = await KT.decText(s);
    if (p === null) throw new Error('Không giải mã được cuộc gọi (khác khóa gia đình?)');
    return p;
  }
  if (KT.has()) throw new Error('Cuộc gọi không được mã hoá: đã từ chối để tránh nghe lén');
  return s;
}
const VURL = new Map();    // voice key → blob URL of the decrypted WAV
document.addEventListener('click', async (e) => {
  const b = e.target.closest('[data-voice]');
  if (!b) return;
  const k = b.dataset.voice;
  b.disabled = true; b.textContent = '…';
  try {
    const r = await fetch('/api/voice/' + encodeURIComponent(k), { credentials: 'same-origin' });
    if (!r.ok) throw new Error((await r.json().catch(() => ({}))).error || r.status);
    const plain = await KT.decBlob(await r.arrayBuffer());
    if (!plain) throw new Error('không đọc được (thiếu khóa gia đình)');
    const url = URL.createObjectURL(new Blob([plain], { type: 'audio/wav' }));
    VURL.set(k, url);
    const a = document.createElement('audio');
    a.controls = true; a.src = url;
    b.replaceWith(a);
    a.play().catch(() => {});
  } catch (err) { b.disabled = false; b.textContent = '⚠ ' + err.message; }
});
// ---------- photos and files in messages ----------
const FILE_MAX = 10_000_000;
const FURL = new Map();    // file key → blob URL of the decrypted bytes
const MIME = { jpg: 'image/jpeg', jpeg: 'image/jpeg', png: 'image/png', gif: 'image/gif', webp: 'image/webp', heic: 'image/heic',
  pdf: 'application/pdf', txt: 'text/plain', mp4: 'video/mp4', mp3: 'audio/mpeg' };
const mimeOf = (name) => MIME[(String(name).split('.').pop() || '').toLowerCase()] || 'application/octet-stream';
const kb = (n) => (n >= 1e6 ? (n / 1e6).toFixed(1) + ' MB' : Math.max(1, Math.round(n / 1e3)) + ' KB');
async function fileUrl(key, name) {
  if (FURL.has(key)) return FURL.get(key);
  const r = await fetch('/api/file/' + encodeURIComponent(key), { credentials: 'same-origin' });
  if (!r.ok) throw new Error((await r.json().catch(() => ({}))).error || r.status);
  const plain = await KT.decBlob(await r.arrayBuffer());
  if (!plain) throw new Error('không đọc được (thiếu khóa gia đình)');
  const u = URL.createObjectURL(new Blob([plain], { type: mimeOf(name) }));
  FURL.set(key, u);
  return u;
}
// Photos load by themselves once they are in the chat; a file is fetched when tapped, then saved under its name.
function loadImages(box) {
  for (const el of box.querySelectorAll('[data-fimg]:not([data-busy])')) {
    el.dataset.busy = '1';
    fileUrl(el.dataset.fimg, el.dataset.name)
      .then(() => { delete $('msgs').dataset.html; render(); })
      .catch((err) => { el.textContent = '⚠ ' + err.message; });
  }
}
document.addEventListener('click', async (e) => {
  const img = e.target.closest('img[data-view]');
  if (img) { $('viewImg').src = img.src; $('viewSave').href = img.src; $('viewSave').download = img.dataset.name; $('viewer').classList.remove('hide'); return; }
  if (e.target.closest('#viewer') && !e.target.closest('#viewSave')) { $('viewer').classList.add('hide'); return; }
  const b = e.target.closest('[data-file]');
  if (!b || b.dataset.busy) return;
  b.dataset.busy = '1';
  const label = b.textContent;
  b.textContent = '… ' + label;
  try {
    const a = document.createElement('a');
    a.href = await fileUrl(b.dataset.file, b.dataset.name); a.download = b.dataset.name;
    document.body.append(a); a.click(); a.remove();
    b.textContent = label;
  } catch (err) { b.textContent = '⚠ ' + err.message; }
  delete b.dataset.busy;
});
// A photo: turned upright and shrunk to 1600 px JPEG (a phone photo is 3–8 MB, this is ~300 KB). GIFs go as they are.
async function shrinkPhoto(file) {
  if (file.type === 'image/gif') return null;
  const bmp = await createImageBitmap(file, { imageOrientation: 'from-image' });
  const k = Math.min(1, 1600 / Math.max(bmp.width, bmp.height));
  const c = document.createElement('canvas');
  c.width = Math.round(bmp.width * k); c.height = Math.round(bmp.height * k);
  c.getContext('2d').drawImage(bmp, 0, 0, c.width, c.height);
  bmp.close?.();
  const blob = await new Promise((res) => c.toBlob(res, 'image/jpeg', 0.82));
  return blob && blob.size < file.size ? blob : null;
}
const stamp = () => { const d = new Date(), p = (n) => String(n).padStart(2, '0');
  return `${d.getFullYear()}${p(d.getMonth() + 1)}${p(d.getDate())}-${p(d.getHours())}${p(d.getMinutes())}`; };
async function sendFile(file) {
  if (!file || needKey()) return;
  const btns = [$('btnPhoto'), $('btnFile')];
  btns.forEach((b) => { b.disabled = true; });
  $('fileBusy').textContent = 'Đang gửi ' + (file.name || 'tệp') + '…';
  try {
    let blob = file, name = file.name || 'tep', kind = 'file';
    if (file.type.startsWith('image/')) {
      kind = 'img';
      const small = await shrinkPhoto(file).catch(() => null);
      if (small) { blob = small; name = `anh-${stamp()}.jpg`; }
      else if (!/\.(jpe?g|png|gif|webp)$/i.test(name)) kind = 'file';   // e.g. HEIC the browser cannot draw
    }
    if (blob.size > FILE_MAX) throw new Error(`Tệp quá lớn (${kb(blob.size)}, tối đa 10 MB)`);
    const buf = await blob.arrayBuffer();
    const qs = `kind=${kind}&size=${buf.byteLength}&speak=${$('speak').checked ? 1 : 0}&dev=${encodeURIComponent(DEV)}`;
    const res = await fetch('/api/file?' + qs, {
      method: 'POST', credentials: 'same-origin',
      headers: { 'content-type': 'application/octet-stream', 'x-name': encodeURIComponent(await KT.encText(name)) },
      body: await KT.encBlob(buf),
    });
    if (!res.ok) throw new Error((await res.json().catch(() => ({}))).error || 'Gửi không được (' + res.status + ')');
    await poll(); scrollEnd();
  } catch (e) { alertBox(e.message); }
  $('fileBusy').textContent = '';
  btns.forEach((b) => { b.disabled = false; });
}
$('btnPhoto').onclick = () => $('inPhoto').click();
$('btnFile').onclick = () => $('inFile').click();
for (const id of ['inPhoto', 'inFile']) $(id).onchange = (e) => { const f = e.target.files[0]; e.target.value = ''; sendFile(f); };
// Ctrl+V of a copied picture or file sends it; pasting plain text still goes into the box
document.addEventListener('paste', (e) => {
  const f = [...(e.clipboardData?.files || [])][0];
  if (!f || $('btnFile').disabled) return;
  e.preventDefault();
  sendFile(f.name && f.name !== 'image.png' ? f : new File([f], `anh-${stamp()}.${(f.type.split('/')[1] || 'png').replace('jpeg', 'jpg')}`, { type: f.type }));
});

const SHOTURL = new Map(); // screenshot id → blob URL of the decrypted JPEG
async function shotUrl(id) {
  if (SHOTURL.has(id)) return SHOTURL.get(id);
  const r = await fetch('/api/shot/' + id, { credentials: 'same-origin' });
  if (!r.ok) throw new Error((await r.json().catch(() => ({}))).error || r.status);
  const plain = await KT.decBlob(await r.arrayBuffer());
  if (!plain) throw new Error('không đọc được (thiếu khóa gia đình)');
  const u = URL.createObjectURL(new Blob([plain], { type: 'image/jpeg' }));
  SHOTURL.set(id, u);
  return u;
}

// No polling every few seconds. A WebSocket (/api/ws) says at once when something changed, then one
// /api/state; long-poll (/api/wait) takes over by itself where WebSocket does not work (a filter or proxy that
// blocks it, a connection that keeps dropping) and WebSocket is tried again later. Both carry the same version,
// so switching misses nothing. A refresh every 30 s keeps the online dots current. A hidden tab stops (push).
let waitGen = 0, wsNow = null;
const WSF = { until: 0, gap: 15 * 60e3, drops: [] };   // long-poll until 'until'; the next try waits longer
function startPoll() { stopPoll(); poll(); timer = setInterval(poll, 30000); waitLoop(++waitGen); }
function stopPoll() { if (timer) clearInterval(timer); timer = null; waitGen++; wsNow?.close(); }
const nap = (ms) => new Promise((res) => setTimeout(res, ms));
async function waitLoop(g) {
  let ver = 0, back = 1000;
  const alive = () => g === waitGen && document.visibilityState === 'visible';
  const seen = (v) => { if (v !== ver) { if (ver) { callNow(); poll(); } ver = v; } };
  // One long-poll round: true if the relay answered.
  const longPoll = async () => {
    try {
      const r = await fetch(`/api/wait?ver=${ver}&t=55`, { credentials: 'same-origin', cache: 'no-store' });
      if (r.status === 401) { waitGen++; return false; }
      if (!r.ok) throw new Error(r.status);
      seen((await r.json()).ver);
      back = 1000;
      return true;
    } catch { return false; }
  };
  while (alive()) {
    if ('WebSocket' in window && Date.now() >= WSF.until) {
      const t0 = Date.now();
      const ok = await wsSession(g, seen);
      if (!alive()) return;
      if (ok) {   // it worked, then closed: reconnect soon, unless it keeps dropping
        WSF.gap = 15 * 60e3;
        WSF.drops = WSF.drops.filter((t) => Date.now() - t < 300e3);
        if (Date.now() - t0 < 120e3) WSF.drops.push(Date.now());
        if (WSF.drops.length >= 3) { WSF.until = Date.now() + 30 * 60e3; WSF.drops = []; continue; }
        await nap(1000 + Math.random() * 3000);
        continue;
      }
      // No WebSocket: the network, or WebSocket only? A long-poll that works means WebSocket is blocked here.
      if (await longPoll()) { WSF.until = Date.now() + WSF.gap; WSF.gap = Math.min(WSF.gap * 2, 60 * 60e3); }
      else { await nap(back); back = Math.min(back * 2, 30000); }
      continue;
    }
    if (!(await longPoll())) { await nap(back); back = Math.min(back * 2, 30000); }
  }
}
// Resolves true if the relay said hello (WebSocket works here), false if it never did.
function wsSession(g, seen) {
  return new Promise((res) => {
    let hello = false, last = Date.now(), ws, over = false;
    try { ws = new WebSocket(location.origin.replace(/^http/, 'ws') + '/api/ws'); } catch { return res(false); }
    wsNow = ws;
    const done = () => {
      if (over) return;
      over = true; clearInterval(iv); clearTimeout(ht);
      if (wsNow === ws) wsNow = null;
      try { ws.close(); } catch {}
      res(hello);
    };
    const ht = setTimeout(() => { if (!hello) done(); }, 10000);
    const iv = setInterval(() => {
      if (g !== waitGen || Date.now() - last > 70000) return done();   // silent dead connection
      if (ws.readyState === 1) ws.send('ping');
    }, 30000);
    ws.onmessage = (e) => {
      last = Date.now();
      if (e.data === 'pong') return;
      try {
        const j = JSON.parse(e.data);
        if (j.t === 'hello') hello = true;
        if (typeof j.ver === 'number') seen(j.ver);
      } catch {}
    };
    ws.onclose = done;
  });
}
document.addEventListener('visibilitychange', () => {
  if (document.visibilityState === 'visible' && timer) { poll(); waitLoop(++waitGen); }
  else if (document.visibilityState !== 'visible') { waitGen++; wsNow?.close(); }
});
// Back online, or a new network: reconnect now instead of after the next missed ping.
window.addEventListener('online', () => { if (timer && document.visibilityState === 'visible') { wsNow?.close(); WSF.until = 0; } });

function online(d) { return !!(d && (d.online ?? (d.lastSeen && S.now - d.lastSeen < 90000))); }
function presence(d) {
  const st = d?.status;
  if (!online(d) && st?.phone?.platform === 'iPhone') return `iPhone · nhắn và gọi được · mở app lần cuối ${when(d.lastSeen)}`;
  if (!online(d)) return d?.lastSeen ? `Máy tắt · ${when(d.lastSeen)}` : 'Máy chưa kết nối';
  if (st?.session === 'active') return st.idle_s > 120 ? `${d.name} rời máy ${dur(st.idle_s)}` : `${d.name} đang dùng máy`;
  return st?.session === 'locked' ? 'Máy đang khoá màn hình' : 'Máy bật, chưa đăng nhập';
}
function render(fresh) {
  if (DEV === 'all' && S.devices.length > 1) $('pres').textContent = '';
  else { const d = devObj(DEV) || S.devices[0]; $('pres').innerHTML = `<span class="dot ${online(d) ? 'on' : ''}"></span>${esc(presence(d))}`; }
  if (tab === 'chat') renderChat(fresh);
  if (tab === 'tasks') renderTasks();
  if (tab === 'pc') renderPc();
}

// ---------- chat ----------
function scrollEnd() { const m = $('tab-chat'); m.scrollTop = m.scrollHeight; }
function renderChat(fresh) {
  const m = $('tab-chat');
  const atEnd = m.scrollHeight - m.scrollTop - m.clientHeight < 80;
  let html = '', lastDay = '';
  for (const x of S.messages) {
    const dk = dayKey(x.created_at);
    if (dk !== lastDay) { html += `<div class="day">${dayLabel(x.created_at)}</div>`; lastDay = dk; }
    const parent = x.sender in PARENT;
    let tick = '';
    if (parent) tick = x.read_at ? ' · ✓✓ con đã xem' : x.delivered_at ? ' · ✓ đã tới máy' : ' · đang chờ';
    const spoke = parent && x.speak ? (x.repeat_play ? ' 🔁' : ' 🔊') : '';
    const voice = x.audio && (VURL.has(x.audio)
      ? `<audio controls src="${VURL.get(x.audio)}"></audio>`
      : `<button class="vplay" data-voice="${esc(x.audio)}">▶ Nghe</button>`);
    const file = x.file && (x.file_kind === 'img'
      ? (FURL.has(x.file)
        ? `<img class="fimg" src="${FURL.get(x.file)}" data-view data-name="${esc(x.file_name)}" alt="${esc(x.file_name)}">`
        : `<span class="vplay" data-fimg="${esc(x.file)}" data-name="${esc(x.file_name)}">📷 đang tải ảnh…</span>`)
      : `<button class="vplay" data-file="${esc(x.file)}" data-name="${esc(x.file_name)}">📎 ${esc(x.file_name)}${x.file_size ? ' · ' + kb(x.file_size) : ''}</button>`);
    const body = x.audio ? voice + (x.body ? `<div class="tr">“${esc(x.body)}”</div>` : '')
      : file ? file + (x.body ? `<div>${esc(x.body)}</div>` : '') : esc(x.body);
    const open = S.keyFp && x.sender !== 'he' && !x.sealed && !x.audio ? ' · 🔓 không mã hoá' : '';
    const len = x.audio && x.audio_ms ? ` · 🎤 ${Math.round(x.audio_ms / 1000)}s` : x.audio ? ' · 🎤' : '';
    const who = (DEV === 'all' && S.devices.length > 1 ? `<span class="who">${parent ? '→ ' : ''}${esc(devName(x.device))}</span> · ` : '')
      + (parent && x.sender !== S.me ? `<span class="who">${PARENT[x.sender]}</span> · ` : '');
    html += `<div class="m ${parent ? 'bo' : x.sender}">${body}<small>${who}${hm(x.created_at)}${len}${spoke}${tick}${open}</small></div>`;
  }
  if (!S.messages.length) html = '<div class="mute">Chưa có tin nhắn. Tin bố gửi sẽ hiện trên máy con và được đọc to.</div>';
  const box = $('msgs');
  const playing = [...box.querySelectorAll('audio')].some((a) => !a.paused);
  if (html !== box.dataset.html && !playing) { box.innerHTML = html; box.dataset.html = html; }
  loadImages(box);
  if (atEnd || fresh) scrollEnd();
}
async function send() {
  const body = $('txt').value.trim();
  if (!body || needKey()) return;
  $('btnSend').disabled = true;
  try {
    await api('/api/message', { body: await KT.encText(body), speak: $('speak').checked, repeat: $('repeat').checked, devices: DEV });
    $('txt').value = ''; $('repeat').checked = false; await poll(); scrollEnd();
  }
  catch (e) { alertBox(e.message); }
  $('btnSend').disabled = false;
}
$('btnSend').onclick = send;
$('txt').addEventListener('keydown', (e) => { if (e.key === 'Enter' && !e.shiftKey && !('ontouchstart' in window)) { e.preventDefault(); send(); } });
// ---------- voice message: record on the phone, convert to 22 kHz mono WAV, upload ----------
let rec = null;
function wavBytes(samples, rate) {
  const b = new ArrayBuffer(44 + samples.length * 2), v = new DataView(b);
  const str = (o, t) => { for (let i = 0; i < t.length; i++) v.setUint8(o + i, t.charCodeAt(i)); };
  str(0, 'RIFF'); v.setUint32(4, 36 + samples.length * 2, true); str(8, 'WAVE'); str(12, 'fmt ');
  v.setUint32(16, 16, true); v.setUint16(20, 1, true); v.setUint16(22, 1, true); v.setUint32(24, rate, true);
  v.setUint32(28, rate * 2, true); v.setUint16(32, 2, true); v.setUint16(34, 16, true); str(36, 'data');
  v.setUint32(40, samples.length * 2, true);
  for (let i = 0; i < samples.length; i++) v.setInt16(44 + i * 2, Math.max(-1, Math.min(1, samples[i])) * 0x7fff, true);
  return b;
}
async function toWav(blob) {
  const RATE = 22050;
  const ctx = new (window.AudioContext || window.webkitAudioContext)();
  const decoded = await ctx.decodeAudioData(await blob.arrayBuffer());
  ctx.close();
  const off = new OfflineAudioContext(1, Math.ceil(decoded.duration * RATE), RATE);
  const src = off.createBufferSource();
  src.buffer = decoded; src.connect(off.destination); src.start();
  const out = (await off.startRendering()).getChannelData(0);
  let peak = 0;
  for (const x of out) peak = Math.max(peak, Math.abs(x));
  if (peak > 0.02 && peak < 0.7) { const g = 0.7 / peak; for (let i = 0; i < out.length; i++) out[i] *= g; } // even out quiet phones
  return { wav: wavBytes(out, RATE), ms: Math.round(decoded.duration * 1000) };
}
async function startRec() {
  if (rec) return;
  if (!navigator.mediaDevices?.getUserMedia || !window.MediaRecorder) return alertBox('Trình duyệt không ghi âm được');
  let stream;
  try { stream = await navigator.mediaDevices.getUserMedia({ audio: { echoCancellation: true, noiseSuppression: true } }); }
  catch { return alertBox('Chưa cho phép dùng micro'); }
  const type = ['audio/webm;codecs=opus', 'audio/mp4', 'audio/ogg;codecs=opus'].find((t) => MediaRecorder.isTypeSupported?.(t));
  const mr = new MediaRecorder(stream, type ? { mimeType: type } : undefined);
  const chunks = [];
  mr.ondataavailable = (e) => e.data.size && chunks.push(e.data);
  rec = { mr, stream, chunks, t0: Date.now(), send: false };
  mr.onstop = () => finishRec(rec);
  mr.start(250);
  $('composer').classList.add('hide'); $('recBar').classList.remove('hide');
  rec.timer = setInterval(() => {
    const s = Math.floor((Date.now() - rec.t0) / 1000);
    $('recTime').textContent = `${Math.floor(s / 60)}:${pad(s % 60)}`;
    if (s >= 60) stopRec(true);
  }, 250);
}
function stopRec(send) {
  if (!rec || rec.mr.state === 'inactive') return;
  rec.send = send;
  clearInterval(rec.timer);
  rec.mr.stop();
}
async function finishRec(r) {
  rec = null;
  r.stream.getTracks().forEach((t) => t.stop());
  $('recBar').classList.add('hide'); $('composer').classList.remove('hide');
  if (!r.send || needKey()) return;
  $('btnMic').disabled = true; $('btnMic').textContent = '…';
  try {
    const { wav, ms } = await toWav(new Blob(r.chunks, { type: r.chunks[0]?.type || 'audio/webm' }));
    if (ms < 600) throw new Error('Ghi âm quá ngắn');
    const res = await fetch(`/api/voice?ms=${ms}&speak=${$('speak').checked ? 1 : 0}&repeat=${$('repeat').checked ? 1 : 0}&dev=${encodeURIComponent(DEV)}`, {
      method: 'POST', credentials: 'same-origin', headers: { 'content-type': 'audio/wav' }, body: await KT.encBlob(wav),
    });
    if (res.status === 401) return showLogin();
    if (!res.ok) throw new Error((await res.json().catch(() => ({}))).error || res.status);
    $('repeat').checked = false; await poll(); scrollEnd();
  } catch (e) { alertBox('Không gửi được ghi âm: ' + e.message); }
  $('btnMic').disabled = false; $('btnMic').textContent = '🎤';
}
$('btnMic').onclick = startRec;
$('repeat').onchange = () => { if ($('repeat').checked) $('speak').checked = true; };
$('speak').onchange = () => { if (!$('speak').checked) $('repeat').checked = false; };
$('btnRecSend').onclick = () => stopRec(true);
$('btnRecCancel').onclick = () => stopRec(false);

function alertBox(msg) { $('pres').textContent = '⚠ ' + msg; }

// ---------- tasks ----------
function taskRow(t) {
  const over = !t.done_at && t.due_at && t.due_at < S.now;
  const meta = [t.created_by === 'con' ? 'con tự thêm' : t.created_by !== S.me ? `${PARENT[t.created_by] || ''} giao` : '', t.due_at ? `hạn ${when(t.due_at)}` : '', t.done_at ? `xong ${when(t.done_at)}` : '']
    .filter(Boolean).join(' · ');
  return `<div class="task ${t.done_at ? 'done' : ''}">
    <input type="checkbox" data-done="${t.id}" ${t.done_at ? 'checked' : ''}>
    <div class="t"><div class="title">${esc(t.title)}</div><div class="meta ${over ? 'over' : ''}">${esc(meta)}${over ? ' · quá hạn' : ''}</div></div>
    <button class="x" data-del="${t.id}" title="Xoá">✕</button></div>`;
}
function renderTasks() {
  const open = S.tasks.filter((t) => !t.done_at), done = S.tasks.filter((t) => t.done_at);
  $('taskList').innerHTML = open.length ? open.map(taskRow).join('') : '<div class="mute">Không còn việc nào 🎉</div>';
  $('doneBox').classList.toggle('hide', !done.length);
  $('doneList').innerHTML = done.map(taskRow).join('');
}
document.addEventListener('click', async (e) => {
  const d = e.target.closest('[data-done]'), x = e.target.closest('[data-del]');
  try {
    if (d) { await api('/api/task/' + d.dataset.done, { done: d.checked }); poll(); }
    if (x && confirmDel(x)) { await api('/api/task/' + x.dataset.del, { deleted: true }); poll(); }
  } catch (err) { alertBox(err.message); }
});
function confirmDel(btn) {
  if (btn.dataset.armed) return true;
  btn.dataset.armed = '1'; btn.textContent = 'Xoá?';
  setTimeout(() => { delete btn.dataset.armed; btn.textContent = '✕'; }, 3000);
  return false;
}
$('btnTask').onclick = async () => {
  const title = $('tTitle').value.trim();
  if (!title || needKey()) return;
  const v = $('tDue').value;
  try { await api('/api/task', { title: await KT.encText(title), due_at: v ? new Date(v).getTime() : null, devices: DEV }); $('tTitle').value = ''; $('tDue').value = ''; poll(); }
  catch (e) { alertBox(e.message); }
};

// ---------- the child's PC ----------
function renderPc() {
  renderLock();
  renderSched();
  renderApps();
  const D = devObj(pcDev()) || {};
  const many = DEV === 'all' && S.devices.length > 1;
  $('pcDevBar').classList.toggle('hide', !many);
  if (many) $('pcDevBar').innerHTML = S.devices.map((d) => `<button data-pcdev="${esc(d.id)}" class="${d.id === D.id ? 'act' : ''}"><span class="dot ${online(d) ? 'on' : ''}"></span>${esc(d.name)}</button>`).join('');
  const st = D.status;
  const ph = st?.phone;   // a child's phone (agent-mobile): {platform, battery, charging, usage, admin}
  const phLine = ph ? `<div class="mute">📱 ${esc(ph.platform)}${ph.battery != null ? ` · pin ${ph.battery}%${ph.charging ? ' ⚡' : ''}` : ''}`
    + (ph.platform === 'Android' && !ph.admin ? ' · chưa cho phép khóa máy' : '')
    + (ph.platform === 'Android' && !ph.usage ? ' · chưa cho xem thời gian dùng' : '') + '</div>' : '';
  if (ph?.platform === 'iPhone' && !online(D)) {
    $('nowCard').innerHTML = `<div class="big">iPhone của ${esc(D.name || 'con')}</div><div class="mute">iPhone chỉ cập nhật khi con mở ứng dụng; tin nhắn và cuộc gọi vẫn tới bằng thông báo.${D.lastSeen ? ' Lần cuối: ' + when(D.lastSeen) : ''}</div>${phLine}`;
  } else if (!st || !online(D)) {
    $('nowCard').innerHTML = `<div class="big">Máy của ${esc(D.name || 'con')} đang tắt hoặc mất mạng</div><div class="mute">${D.lastSeen ? 'Lần cuối thấy: ' + when(D.lastSeen) : ''}</div>`;
  } else {
    const f = st.focus || {};
    const idle = st.idle_s > 120 ? `<div class="mute">Không chạm máy ${dur(st.idle_s)}</div>` : '';
    const body = st.session === 'active'
      ? `<div class="mute">Đang mở</div><div class="big">${esc(f.app || '—')}</div><div>${esc(f.title || '')}</div>${idle}`
      : st.session === 'locked' ? '<div class="big">Màn hình đang khoá</div>' : '<div class="big">Chưa có ai đăng nhập</div>';
    $('nowCard').innerHTML = body + (ph ? phLine : '') + `<div class="mute" style="margin-top:6px">${ph ? '' : `Âm lượng ${st.volume ?? '?'} · `}cập nhật ${hm(st.at)}</div>`;
  }
  const today = st?.today || [];
  const max = Math.max(1, ...today.map((a) => a.sec));
  $('today').innerHTML = today.length ? '<table>' + today.slice(0, 12).map((a) =>
    `<tr><td>${esc(a.app)}<div class="bar" style="width:${Math.max(4, (a.sec / max) * 100)}%"></div>${(a.titles || []).slice(0, 3).map((t) => `<div class="mute">· ${esc(t.title)} (${dur(t.sec)})</div>`).join('')}</td><td class="n">${dur(a.sec)}</td></tr>`).join('') + '</table>'
    : 'Chưa có dữ liệu hôm nay.';
  if (st?.screen_s !== undefined) $('today').insertAdjacentHTML('afterbegin', `<div style="margin-bottom:6px">Tổng thời gian dùng: <b>${dur(st.screen_s)}</b></div>`);
  const recent = st?.recent || [];
  $('recent').innerHTML = recent.length ? '<table>' + recent.slice(0, 15).map((r) =>
    `<tr><td class="n" style="text-align:left;padding:4px 8px 4px 0">${hm(r.at)}</td><td>${esc(r.app)} — <span class="mute">${esc(r.title)}</span></td></tr>`).join('') + '</table>' : '—';
  const s = (D.shots || [])[0];
  if (!s) $('shot').innerHTML = '';
  else if (!s.done_at) $('shot').innerHTML = `<div style="margin-top:8px">Đang chụp… (${hm(s.created_at)})</div>`;
  else if (s.result !== 'ok') $('shot').innerHTML = `<div style="margin-top:8px">Không chụp được: ${esc(s.result)}</div>`;
  else if (!$('shot').querySelector(`img[data-id="${s.id}"]`) && $('shot').dataset.loading !== String(s.id)) {
    $('shot').dataset.loading = String(s.id);
    $('shot').innerHTML = `<div style="margin-top:8px">Chụp lúc ${when(s.done_at)} · đang giải mã…</div>`;
    shotUrl(s.id)
      .then((u) => { $('shot').innerHTML = `<div style="margin-top:8px">Chụp lúc ${when(s.done_at)}</div><a href="${u}" target="_blank"><img data-id="${s.id}" src="${u}"></a>`; })
      .catch((e) => { $('shot').innerHTML = `<div style="margin-top:8px">Ảnh lúc ${when(s.done_at)}: ${esc(e.message)}</div>`; })
      .finally(() => { delete $('shot').dataset.loading; });
  }
}
// ---- allowed hours (the same rule as sched_state() in the agents: days "0".."6", 0 = Sunday)
const SDAYS = [[1, 'T2'], [2, 'T3'], [3, 'T4'], [4, 'T5'], [5, 'T6'], [6, 'T7'], [0, 'CN']];
const mins = (x) => Number(x.slice(0, 2)) * 60 + Number(x.slice(3, 5));
const ymd = (d) => `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, '0')}-${String(d.getDate()).padStart(2, '0')}`;
const openToday = (Sc, t) => !!Sc?.open_day && Sc.open_day === ymd(new Date(t));   // "Mở cả hôm nay"
function schedState(Sc, t) {
  if (!Sc?.on) return [false, null];
  if (Sc.extra_until && t < Sc.extra_until) return [false, null];
  if (openToday(Sc, t)) return [false, null];
  const d = new Date(t), day = d.getDay(), cur = d.getHours() * 60 + d.getMinutes();
  const win = (k) => (Sc.days || {})[k] || [];
  if (win(day).some(([a, b]) => mins(a) <= cur && cur < mins(b))) return [false, null];
  for (let k = 0; k < 8; k++) {
    for (const a of win((day + k) % 7).map((w) => mins(w[0])).sort((x, y) => x - y)) {
      const at = new Date(d.getFullYear(), d.getMonth(), d.getDate() + k, Math.floor(a / 60), a % 60).getTime();
      if (at > t) return [true, at];
    }
  }
  return [true, null];
}
function renderSched() {
  const D = devObj(pcDev()) || {};
  const Sc = D.sched || { on: false, days: {} };
  const tag = `${D.id}:${Sc.at || 0}`;
  if ($('schedDays').dataset.tag !== tag && !$('schedCard').contains(document.activeElement)) {
    $('schedDays').dataset.tag = tag;
    $('schedOn').checked = !!Sc.on;
    const has = Object.keys(Sc.days || {}).length > 0;
    $('schedDays').innerHTML = SDAYS.map(([k, n]) => {
      const w = (Sc.days || {})[k]?.[0] || (has ? ['', ''] : k === 0 || k === 6 ? ['08:00', '21:30'] : ['07:00', '21:00']);
      return `<div class="row"><b>${n}</b><input type="time" data-from="${k}" value="${w[0]}"><span>→</span><input type="time" data-to="${k}" value="${w[1]}"></div>`;
    }).join('');
  }
  const [locked, at] = schedState(Sc, S.now || Date.now());
  const extra = Sc.extra_until && Sc.extra_until > (S.now || Date.now());
  const open = openToday(Sc, S.now || Date.now());
  $('schedState').textContent = open ? `${PARENT[Sc.open_by] || 'Bố'} đã mở máy cả hôm nay (đến 0:00).`
    : !Sc.on ? 'Chưa bật: máy dùng được cả ngày.'
    : extra ? `${PARENT[Sc.extra_by] || 'Bố'} cho thêm giờ đến ${when(Sc.extra_until)}.`
    : locked ? `Bây giờ ngoài giờ dùng máy: máy khóa${at ? ' đến ' + when(at) : ''}.` : 'Bây giờ trong giờ dùng máy.';
  $('btnExtraOff').classList.toggle('hide', !extra);
  $('btnOpenToday').classList.toggle('hide', open);
  $('btnOpenTodayOff').classList.toggle('hide', !open);
}
$('btnSchedCopy').onclick = () => {
  for (const k of [2, 3, 4, 5]) {
    $('schedDays').querySelector(`[data-from="${k}"]`).value = $('schedDays').querySelector('[data-from="1"]').value;
    $('schedDays').querySelector(`[data-to="${k}"]`).value = $('schedDays').querySelector('[data-to="1"]').value;
  }
};
$('btnSched').onclick = async () => {
  const days = {};
  for (const [k, n] of SDAYS) {
    const a = $('schedDays').querySelector(`[data-from="${k}"]`).value, b = $('schedDays').querySelector(`[data-to="${k}"]`).value;
    if (a && b && a >= b) return alertBox(`${n}: giờ bắt đầu phải trước giờ kết thúc`);
    days[k] = a && b ? [[a, b]] : [];
  }
  try {
    await api('/api/schedule', { on: $('schedOn').checked, days, devices: [pcDev()] });
    $('schedDays').dataset.tag = '';
    document.activeElement?.blur();
    poll();
  } catch (e) { alertBox(e.message); }
};
$('btnExtra').onclick = async () => {
  try { await api('/api/schedule/extra', { device: pcDev(), minutes: Number($('extraMin').value) }); poll(); } catch (e) { alertBox(e.message); }
};
$('btnExtraOff').onclick = async () => {
  try { await api('/api/schedule/extra', { device: pcDev(), minutes: 0 }); poll(); } catch (e) { alertBox(e.message); }
};
$('btnOpenToday').onclick = async () => {
  try { await api('/api/open-today', { device: pcDev(), on: true, day: ymd(new Date()) }); poll(); } catch (e) { alertBox(e.message); }
};
$('btnOpenTodayOff').onclick = async () => {
  try { await api('/api/open-today', { device: pcDev(), on: false }); poll(); } catch (e) { alertBox(e.message); }
};
// ---- apps on a child's Android phone that runs as Device Owner (the phone applies the rules itself)
const APPMIN = [['', 'Cho dùng'], ['block', '⛔ Chặn'], ['15', '15 phút/ngày'], ['30', '30 phút/ngày'], ['60', '1 giờ/ngày'],
  ['120', '2 giờ/ngày'], ['180', '3 giờ/ngày']];
let APPS = { dev: null, at: null, rules: null, dirty: false };   // the parents' draft for the shown phone
function renderApps() {
  const D = devObj(pcDev()) || {};
  const ph = D.status?.phone;
  $('appsCard').classList.toggle('hide', !ph?.owner);
  if (!ph?.owner || $('appsCard').contains(document.activeElement)) return;
  const R = D.policy?.rules || {};
  if (APPS.dev !== D.id || (!APPS.dirty && APPS.at !== (D.policy?.at || 0))) {
    APPS = { dev: D.id, at: D.policy?.at || 0, rules: JSON.parse(JSON.stringify({ apps: {}, ...R, release: false })), dirty: false };
  }
  $('polNoInstall').checked = !!APPS.rules.no_install;
  $('polNoDebug').checked = !!APPS.rules.no_debug;
  const apps = (D.status.apps || []).filter((a) => !a.keep);
  $('appsList').innerHTML = apps.length ? '<table>' + apps.map((a) => {
    const r = APPS.rules.apps[a.pkg] || {};
    const v = r.block ? 'block' : r.min ? String(r.min) : '';
    const opts = APPMIN.some(([k]) => k === v) ? APPMIN : [...APPMIN, [v, `${v} phút/ngày`]];
    return `<tr><td>${a.off ? '⏸ ' : ''}${esc(a.app)}<div class="mute">${a.sec ? 'hôm nay ' + dur(a.sec) : ''}</div></td>
      <td class="n"><select data-pkg="${esc(a.pkg)}">${opts.map(([k, n]) => `<option value="${k}"${k === v ? ' selected' : ''}>${n}</option>`).join('')}</select></td></tr>`;
  }).join('') + '</table>' : '<div class="mute">Chưa có danh sách ứng dụng.</div>';
}
$('appsList').addEventListener('change', (e) => {
  const pkg = e.target.dataset?.pkg;
  if (!pkg) return;
  const v = e.target.value;
  if (!v) delete APPS.rules.apps[pkg];
  else APPS.rules.apps[pkg] = v === 'block' ? { block: true } : { min: Number(v) };
  APPS.dirty = true;
});
$('polNoInstall').onchange = () => { APPS.rules.no_install = $('polNoInstall').checked; APPS.dirty = true; };
$('polNoDebug').onchange = () => { APPS.rules.no_debug = $('polNoDebug').checked; APPS.dirty = true; };
async function savePolicy(rules) {
  if (needKey()) return;
  await api('/api/policy', { device: APPS.dev, p: await KT.encText(JSON.stringify(rules)) });
  APPS.dirty = false;
  document.activeElement?.blur();
  poll();
}
$('btnPolicy').onclick = () => savePolicy(APPS.rules).catch((e) => alertBox(e.message));
// Ending the management needs a second press within 5 s (no browser dialogs here).
$('btnRelease').onclick = async () => {
  const b = $('btnRelease');
  if (!b.dataset.sure) {
    b.dataset.sure = '1';
    b.textContent = 'Bấm lần nữa: gỡ hết quy định, con gỡ được ứng dụng';
    setTimeout(() => { delete b.dataset.sure; b.textContent = 'Thôi quản lý điện thoại'; }, 5000);
    return;
  }
  delete b.dataset.sure;
  b.textContent = 'Thôi quản lý điện thoại';
  try { await savePolicy({ release: true }); } catch (e) { alertBox(e.message); }
};
function renderLock() {
  const D = devObj(pcDev()) || {};
  const L = D.lock, A = D.status?.lock;   // L: what we asked for; A: what the laptop reports
  const want = !!(L?.on && (!L.until || L.until > S.now));
  const by = L?.by ? PARENT[L.by] : '';
  let st;
  if (want) {
    st = `Đã khóa${by ? ' bởi ' + by : ''}${L.until ? ' đến ' + when(L.until) : ' (đến khi mở)'}`;
    st += online(D) ? (A?.on ? ' · máy đã khóa ✓' : ' · đang chờ máy…') : ' · máy đang tắt, sẽ khóa khi bật';
    if (L.msg) st += ` · “${L.msg}”`;
  } else {
    const [sl, sat] = schedState(D.sched, S.now);
    st = sl ? `Ngoài giờ dùng máy: máy khóa${sat ? ' đến ' + when(sat) : ''}${online(D) ? (A?.on ? ' ✓' : ' · đang chờ máy…') : ''}`
      : A?.on && online(D) ? 'Đang mở khóa…' : 'Máy đang mở.';
  }
  if (A?.pass && online(D)) st += ' · đang có cuộc gọi, khóa tạm mở';
  const ph = D.status?.phone;
  if (ph?.platform === 'Android' && !ph.admin && (want || A?.on || schedState(D.sched, S.now)[0])) {
    st += ' · ⚠ điện thoại chưa bật "Cho phép khóa máy": chỉ ứng dụng bị khóa, điện thoại vẫn dùng được';
  }
  $('lockState').textContent = st;
  $('lockForm').classList.toggle('hide', want);
  $('unlockRow').classList.toggle('hide', !want);
}
$('btnLock').onclick = async () => {
  if (needKey()) return;
  try { await api('/api/lock', { on: true, minutes: Number($('lockMin').value), msg: await KT.encText($('lockMsg').value.trim()), devices: [pcDev()] }); $('lockMsg').value = ''; poll(); }
  catch (e) { alertBox(e.message); }
};
$('btnUnlock').onclick = async () => {
  try { await api('/api/lock', { on: false, devices: [pcDev()] }); poll(); } catch (e) { alertBox(e.message); }
};
$('btnShot').onclick = async () => {
  try { await api('/api/command', { kind: 'shot', device: pcDev() }); poll(); } catch (e) { alertBox(e.message); }
};

// ---------- settings ----------
async function loadSettings() {
  const perm = 'Notification' in window ? Notification.permission : 'không hỗ trợ';
  const sub = await navigator.serviceWorker?.ready.then((r) => r.pushManager.getSubscription()).catch(() => null);
  $('pushState').textContent = sub ? 'Đã bật trên máy này.' : `Chưa bật (quyền: ${perm}).`;
  try {
    const { passkeys } = await api('/api/passkeys');
    $('pkList').innerHTML = 'Passkey: ' + passkeys.map((p) => `${esc(p.name)} (${PARENT[p.who] || 'Bố'})`).join(', ');
  } catch {}
}
function keyBytes(b64) {
  const s = atob(b64.replace(/-/g, '+').replace(/_/g, '/') + '==='.slice((b64.length + 3) % 4));
  return Uint8Array.from(s, (c) => c.charCodeAt(0));
}
$('btnPush').onclick = async () => {
  try {
    if (!('serviceWorker' in navigator) || !('PushManager' in window)) throw new Error('Trình duyệt không hỗ trợ (iPhone: mở từ màn hình chính)');
    if ((await Notification.requestPermission()) !== 'granted') throw new Error('Chưa cho phép thông báo');
    const { key } = await api('/api/push/key');
    if (!key) throw new Error('Máy chủ chưa có khoá VAPID');
    const reg = await navigator.serviceWorker.ready;
    const sub = (await reg.pushManager.getSubscription()) || (await reg.pushManager.subscribe({ userVisibleOnly: true, applicationServerKey: keyBytes(key) }));
    await api('/api/push/subscribe', { endpoint: sub.endpoint });
    loadSettings();
  } catch (e) { $('pushState').textContent = e.message; }
};
$('btnPushTest').onclick = () => api('/api/push/test', {}).catch((e) => ($('pushState').textContent = e.message));
$('btnInvite').onclick = async () => {
  try {
    const { code } = await api('/api/invite', {});
    const k = KT.exportKey();
    const link = `${location.origin}/#i=${code}` + (k ? `&k=${k}` : '');
    $('invite').innerHTML = `Mã mời: ${code}<div class="mute" style="font-weight:normal;word-break:break-all;margin-top:6px">Gửi link này cho mẹ qua kênh riêng (link có khóa gia đình): <a href="${esc(link)}">${esc(link)}</a></div>`;
    if (navigator.share) navigator.share({ title: 'Gọi điện - Nhắn tin con', url: link }).catch(() => {});
  } catch (e) { $('invite').textContent = e.message; }
};
// ---------- settings: encryption + pairing a child's computer ----------
async function renderE2e() {
  const fp = await KT.fp();
  const show = (fpx) => (fpx || '').replace(/(.{4})/g, '$1 ').trim();
  let st;
  if (KT.has() && fp === S.keyFp) st = `Đang bật ✓ Dấu khóa: ${show(fp)} (phải giống nhau trên mọi điện thoại)`;
  else if (KT.has() && !S.keyFp) st = 'Điện thoại có khóa nhưng gia đình chưa bật. Bấm "Bật mã hóa".';
  else if (KT.has()) st = `⚠ Khóa trên điện thoại này (${show(fp)}) KHÁC khóa của gia đình (${show(S.keyFp)}). Dán đúng khóa.`;
  else if (S.keyFp) st = 'Gia đình đã bật mã hóa, nhưng điện thoại này chưa có khóa: mở link mời hoặc dán khóa bên dưới.';
  else st = 'Chưa bật. Tin nhắn, ghi âm, ảnh màn hình đang lưu dạng đọc được trên relay.';
  $('e2eState').textContent = st;
  $('btnE2eOn').classList.toggle('hide', !!S.keyFp && KT.has() && fp === S.keyFp);
}
$('btnE2eOn').onclick = async () => {
  try {
    if (S.keyFp && !KT.has()) throw new Error('Gia đình đã có khóa: dán khóa đó, đừng tạo khóa mới');
    if (!KT.has()) await KT.create();
    await api('/api/key', { fp: await KT.fp() });
    await poll(); renderE2e();
    $('e2eKey').textContent = 'Nhớ cài khóa này lên máy của các con (Thêm máy của con) và cất một bản ở nơi an toàn: ' + KT.exportKey();
  } catch (e) { $('e2eState').textContent = e.message; }
};
$('btnE2eShow').onclick = () => {
  $('e2eKey').textContent = KT.has() ? `Khóa gia đình (giữ kín, ai có khóa này đọc được mọi tin): ${KT.exportKey()}` : 'Chưa có khóa.';
};
$('btnE2eSet').onclick = async () => {
  try { await KT.set($('e2eIn').value); $('e2eIn').value = ''; PLAIN.clear(); lastId = 0; await poll(); renderE2e(); }
  catch (e) { $('e2eState').textContent = e.message; }
};
const slug = (s) => s.normalize('NFD').replace(/[\u0300-\u036f]/g, '').replace(/đ/gi, 'd').toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/^-|-$/g, '').slice(0, 20);
$('btnDevAdd').onclick = async () => {
  const name = $('devName').value.trim();
  if (!name) return;
  try {
    const id = slug(name) || 'may-' + Math.random().toString(36).slice(2, 6);
    const tok = btoa(String.fromCharCode(...crypto.getRandomValues(new Uint8Array(32)))).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
    const hash = [...new Uint8Array(await crypto.subtle.digest('SHA-256', new TextEncoder().encode(tok)))].map((b) => b.toString(16).padStart(2, '0')).join('');
    await api('/api/device', { id, name, token_hash: hash });
    const k = KT.exportKey();
    // Phone: one QR with everything (relay, token, family key). Shown here only, never sent to the relay.
    const pair = 'kidstalk:' + btoa(unescape(encodeURIComponent(JSON.stringify({ u: location.origin, t: tok, k: k || undefined, n: name }))))
      .replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
    try {
      const { renderSVG } = await import('/qr.mjs');
      $('devQrImg').innerHTML = renderSVG(pair, { ecc: 'M', border: 0 });
      $('devQrImg').querySelector('svg')?.setAttribute('width', '240');
      $('devQrImg').querySelector('svg')?.setAttribute('height', '240');
      $('devQr').classList.remove('hide');
    } catch (e) { console.log('qr', e); }
    $('devCmd').textContent = `Máy của ${name} (mã này chỉ hiện một lần, giữ kín):\n\n`
      + `Điện thoại (nếu không quét được, dán mã này vào ứng dụng):\n${pair}\n\n`
      + `Ubuntu:\nsudo ./install.sh ${location.origin} ${tok} <tài-khoản-của-con>${k ? ' ' + k : ''}\n\n`
      + `Windows (PowerShell quản trị):\n.\\install.ps1 -Url ${location.origin} -Token ${tok} -Kid <tài-khoản-của-con>${k ? ' -Key ' + k : ''}`;
    $('devName').value = '';
    poll();
  } catch (e) { $('devCmd').textContent = e.message; }
};
// ---------- settings: the parents' own phone app (agent-mobile in parent mode) ----------
// The children's devices, each with ✕ (tap twice): removes a device paired by mistake, with its messages.
function renderDevList() {
  $('devList').innerHTML = S.devices.length ? 'Máy của các con: ' + S.devices.map((d) =>
    `${esc(d.name)} <button class="x" data-devdel="${esc(d.id)}" title="Xoá máy này (cả tin nhắn và việc của máy)">✕</button>`).join(' · ') : '';
}
document.addEventListener('click', async (e) => {
  const b = e.target.closest('[data-devdel]');
  if (!b || !confirmDel(b)) return;
  try {
    await api('/api/device/delete', { id: b.dataset.devdel });
    S.devices = S.devices.filter((d) => d.id !== b.dataset.devdel);
    if (DEV === b.dataset.devdel) setDev('all');
    renderDevList();
    poll();
  } catch (err) { alertBox(err.message); }
});
async function renderApps() {
  try {
    const { apps } = await api('/api/app-tokens');
    $('appList').innerHTML = apps.length ? 'Đã ghép: ' + apps.map((a) =>
      `${esc(a.name)} (${PARENT[a.who] || 'Bố'}, ${when(a.at)}) <button class="x" data-revoke="${esc(a.id)}" title="Gỡ">✕</button>`).join(' · ') : '';
  } catch {}
}
document.addEventListener('click', async (e) => {
  const b = e.target.closest('[data-revoke]');
  if (!b || !confirmDel(b)) return;
  try { await api('/api/app-token/revoke', { id: b.dataset.revoke }); renderApps(); } catch (err) { alertBox(err.message); }
});
const qrInto = async (box, text) => {
  const { renderSVG } = await import('/qr.mjs');
  box.innerHTML = renderSVG(text, { ecc: 'M', border: 0 });
  box.querySelector('svg')?.setAttribute('width', '240');
  box.querySelector('svg')?.setAttribute('height', '240');
};
$('btnAppTok').onclick = async () => {
  try {
    const { token, who } = await api('/api/app-token', { name: $('appName').value.trim(), who: $('appWho').value });
    const k = KT.exportKey();
    const pair = 'kidstalk:' + btoa(unescape(encodeURIComponent(JSON.stringify({ u: location.origin, t: token, k: k || undefined, r: 'p', w: who, n: PARENT[who] }))))
      .replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
    await qrInto($('appQrImg'), pair);
    $('appCmd').textContent = `💻 Máy tính Linux của ${PARENT[who]} (đổ chuông khi con gọi, kể cả khi không mở trang này):\ncd kids-talk/agent-parent && ./install.sh ${pair}`;
    $('appQr').classList.remove('hide');
    $('appName').value = '';
    renderApps();
  } catch (e) { alertBox(e.message); }
};
$('btnLogout').onclick = async () => { await api('/auth/logout', {}); location.reload(); };

// ---------- live call (WebRTC voice; the relay only passes the SDP) ----------
// ---------------------------------------------------------------- video (the same code in every call page)
// Every call has a video slot both ways from the start (no camera on = no video traffic), so either side turns
// its camera on or off at any time without a new offer; a small data channel tells the other side. The
// camera captures 720p; a call that goes direct (device to device) sends HD (720p, up to 2 Mbps), one through
// the TURN relay (or not known yet) 360p at most 600 kbps, light on the relay. The camera only ever starts
// from a button press, never by itself (not for a call that answers by itself either).
const KTV = {
  Q: { width: { ideal: 1280 }, height: { ideal: 720 }, frameRate: { ideal: 30, max: 30 } },
  BPS: 600000,
  BPS_HD: 2000000,
  cam: null,   // our camera stream, shared by every leg of the call
  // The caller: before createOffer. The answerer: after setRemoteDescription(offer), before createAnswer.
  slot(pc, stream, offerer) {
    if (offerer) pc.addTransceiver('video', { direction: 'sendrecv', streams: [stream] });
    else {
      const t = KTV.tx(pc);
      if (t) { t.direction = 'sendrecv'; try { t.sender.setStreams?.(stream); } catch {} }
    }
    return pc.createDataChannel('kt', { negotiated: true, id: 0 });
  },
  tx: (pc) => pc?.getTransceivers().find((x) => x.receiver.track?.kind === 'video' && !x.stopped) || null,
  // The other side can take video (an older app may have refused the slot).
  can(pc) { const t = KTV.tx(pc); return !!t && (!t.currentDirection || /send/.test(t.currentDirection)); },
  async set(on, legs) {   // legs: [{ pc, dc }]
    if (on && !KTV.cam) KTV.cam = await navigator.mediaDevices.getUserMedia({ video: KTV.Q });
    const track = on ? KTV.cam.getVideoTracks()[0] : null;
    if (!on) KTV.stop();   // before telling the other side (it reads KTV.cam)
    for (const l of legs) {
      const t = KTV.tx(l.pc);
      if (!t) continue;
      await t.sender.replaceTrack(track).catch(() => {});
      if (track) KTV.cap(l.pc);
      KTV.say(l.dc);
    }
    return !!KTV.cam;
  },
  // HD only on a direct path (pc.ktVia, see path()); else scaled down to 360p.
  cap(pc) {
    try {
      const s = KTV.tx(pc)?.sender;
      if (!s?.track) return;
      const p = s.getParameters();
      if (!p.encodings?.length) return;   // not negotiated yet: again once connected
      const hd = pc.ktVia === 'direct';
      const st = s.track.getSettings?.() || {};
      const short = Math.min(st.width || 720, st.height || 720);
      p.encodings[0].maxBitrate = hd ? KTV.BPS_HD : KTV.BPS;
      p.encodings[0].scaleResolutionDownBy = hd ? 1 : Math.max(1, short / 360);
      s.setParameters(p).catch(() => {});
    } catch {}
  },
  connected(pc) { KTV.cap(pc); },
  // How this call goes, once connected: 'direct' → HD.
  path(pc, via) { pc.ktVia = via; KTV.cap(pc); },
  say(dc) { if (dc?.readyState === 'open') dc.send(JSON.stringify({ cam: !!KTV.cam })); },
  listen(dc, onCam) {
    dc.onopen = () => KTV.say(dc);
    dc.onmessage = (e) => { try { const j = JSON.parse(e.data); if ('cam' in j) onCam(!!j.cam); } catch {} };
  },
  stop() { KTV.cam?.getTracks().forEach((t) => t.stop()); KTV.cam = null; },
  // 'direct' (device to device) or 'turn' (through the TURN relay): the relay counts them to size TURN.
  async via(pc) {
    try {
      const st = await pc.getStats();
      let pair;
      st.forEach((r) => { if (r.type === 'transport' && r.selectedCandidatePairId) pair = st.get(r.selectedCandidatePairId); });
      if (!pair) st.forEach((r) => { if (r.type === 'candidate-pair' && r.nominated && r.state === 'succeeded') pair = r; });
      if (!pair) return undefined;
      const a = st.get(pair.localCandidateId), b = st.get(pair.remoteCandidateId);
      return a?.candidateType === 'relay' || b?.candidateType === 'relay' ? 'turn' : 'direct';
    } catch { return undefined; }
  },
};

// C: the call on this phone. dir 'down' = we call (one child or all of them: one leg per computer),
// 'up' = a child calls us (one leg). All legs share one mic stream.
let C = null;
const dismissed = new Set();
// This device, for the relay: only the device that answered a child's call can end it (others still ringing can't).
const LEG = 'w' + Math.random().toString(36).slice(2, 12);
const MIC = { audio: { echoCancellation: true, noiseSuppression: true, autoGainControl: true } };
function cv(title, sub, mode) {
  $('callView').classList.remove('hide');
  $('callView').classList.toggle('ringing', mode === 'ringing' || mode === 'calling');
  $('cvTitle').textContent = title;
  $('cvSub').textContent = sub || '';
  $('cvAnswer').classList.toggle('hide', mode !== 'ringing');
  $('cvAnswerCam').classList.toggle('hide', !(mode === 'ringing' && navigator.mediaDevices));
  $('cvMute').classList.toggle('hide', mode !== 'talking');
  $('cvCam').classList.toggle('hide', !((mode === 'talking' || mode === 'calling') && C && !C.auto && navigator.mediaDevices
    && C.legs.some((l) => !l.over && KTV.can(l.pc))));
  $('cvEnd').classList.toggle('hide', mode === 'over');
  $('cvEnd').querySelector('span').textContent = mode === 'ringing' ? 'Từ chối' : mode === 'calling' ? 'Hủy' : 'Kết thúc';
}
function hideCv() { $('callView').classList.add('hide'); }
// Ringing tone made with WebAudio (no file); silent where the browser blocks it.
let ringer = null;
function ring(on, kind) {
  if (ringer) { clearInterval(ringer.t); ringer.ctx.close().catch(() => {}); ringer = null; }
  if (navigator.vibrate) navigator.vibrate(0);
  if (!on) return;
  try {
    const ctx = new (window.AudioContext || window.webkitAudioContext)();
    const beep = () => {
      const tones = kind === 'in' ? [[880, 0, .35], [660, .4, .35]] : [[440, 0, 1]];
      for (const [f, at, len] of tones) {
        const o = ctx.createOscillator(), g = ctx.createGain();
        o.frequency.value = f; g.gain.value = kind === 'in' ? .25 : .08;
        o.connect(g); g.connect(ctx.destination);
        o.start(ctx.currentTime + at); o.stop(ctx.currentTime + at + len);
      }
      if (kind === 'in' && navigator.vibrate) navigator.vibrate([400, 200, 400]);
    };
    beep();
    ringer = { ctx, t: setInterval(beep, kind === 'in' ? 2000 : 3000) };
  } catch {}
}
// The SDP goes out with every ICE candidate in it (no trickle). Waiting for gathering to complete can take
// seconds (one STUN/TURN address or network interface that does not answer holds it up to the time limit), so it
// is enough once there is a way through the TURN relay (or, with no TURN, a public address), plus a moment for
// the others. The same rule in the call pages (agent*/call.html) and the phone app (gatheredSdp).
function gather(pc, ms = 4000) {
  const turn = (pc.getConfiguration().iceServers || []).some((s) => [].concat(s.urls || []).some((u) => /^turns?:/.test(u)));
  const good = turn ? / typ relay/ : / typ srflx/;
  return new Promise((res) => {
    const t0 = Date.now();
    let seen = 0;
    const iv = setInterval(() => {
      const now = Date.now();
      if (!seen && good.test(pc.localDescription?.sdp || '')) seen = now;
      if (pc.iceGatheringState === 'complete' || pc.signalingState === 'closed' || (seen && now - seen >= 300) || now - t0 >= ms) {
        clearInterval(iv); res();
      }
    }, 50);
  });
}
// ---------------------------------------------------------------- trickle ICE (the same code in every call page)
// The relay keeps one SDP per side. The caller sends its offer at once (trickle: true) and each side sends its
// whole SDP again as ICE candidates come (TRK.out); the other side adds the candidates it has not had (TRK.add).
// A side that does not know trickle reads the SDP when it answers or connects, with the candidates of that time.
const TRK = {
  // Our SDP to the relay again whenever it has gained candidates (at most every 250 ms).
  out(pc, sent, send) {
    let busy = false, t = null;
    const kick = () => { if (!t && pc.signalingState !== 'closed') t = setTimeout(go, 250); };
    const go = async () => {
      t = null;
      const sdp = pc.localDescription?.sdp;
      if (busy || !sdp || sdp === sent || pc.signalingState === 'closed') return;
      busy = true;
      try { await send(sdp); sent = sdp; busy = false; kick(); } catch { busy = false; }   // failed: next candidate
    };
    pc.addEventListener('icecandidate', kick);
    kick();
  },
  seen: (sdp) => new Set(cands(sdp || '').map((c) => c.candidate)),
  // The other side's SDP: add its candidates not added yet (seen: those already in, see TRK.seen).
  add(pc, sdp, seen) {
    if (!sdp || !pc?.remoteDescription || pc.signalingState === 'closed') return;
    for (const c of cands(sdp)) if (!seen.has(c.candidate)) { seen.add(c.candidate); pc.addIceCandidate(c).catch(() => {}); }
  },
};
// The SDP's ICE candidates, one per line (Chrome puts a=mid after the candidates of its m= section).
function cands(sdp) {
  const secs = sdp.split(/\r?\n(?=m=)/).slice(1);
  return secs.flatMap((sec, i) => {
    const mid = (sec.match(/^a=mid:(\S+)/m) || [])[1] ?? null;
    return [...sec.matchAll(/^a=(candidate:.+?)\r?$/gm)].map((m) => ({ candidate: m[1].trim(), sdpMid: mid, sdpMLineIndex: i }));
  });
}
// Until the SDP has a first ICE candidate (a network path exists at all): milliseconds with trickle.
function firstCand(p, ms = 15000) {
  return new Promise((res) => {
    const t0 = Date.now();
    const iv = setInterval(() => {
      if (/a=candidate/.test(p.localDescription?.sdp || '') || p.iceGatheringState === 'complete' || p.signalingState === 'closed' || Date.now() - t0 >= ms) { clearInterval(iv); res(); }
    }, 20);
  });
}
let iceCache = null;
async function iceServers() {
  if (!iceCache || Date.now() - iceCache.at > 3600_000) {
    const p = api('/api/ice').then((j) => j.iceServers);
    iceCache = { at: Date.now(), p };
    p.catch(() => { if (iceCache?.p === p) iceCache = null; });
  }
  return iceCache.p;
}
async function makeLeg(leg, offerer) {
  const pc = new RTCPeerConnection({ iceServers: await iceServers() });
  for (const t of C.stream.getTracks()) pc.addTrack(t, C.stream);
  const a = document.createElement('audio');
  a.autoplay = true; a.setAttribute('playsinline', ''); $('callView').appendChild(a);
  const v = document.createElement('video');
  v.autoplay = true; v.muted = true; v.className = 'off'; v.setAttribute('playsinline', ''); $('cvVids').appendChild(v);
  pc.ontrack = (e) => {
    if (e.track.kind === 'video') { v.srcObject = new MediaStream([e.track]); return; }
    a.srcObject = e.streams[0] || new MediaStream([e.track]); a.play().catch(() => {});
  };
  pc.onconnectionstatechange = () => {
    if (!C || !C.legs.includes(leg)) return;
    if (pc.connectionState === 'connected') {
      leg.up = true;
      KTV.connected(pc);
      setTimeout(async () => { if (!leg.over) { leg.via = await KTV.via(pc) || leg.via; KTV.path(pc, leg.via); } }, 1500);
      talking();
    }
    if (pc.connectionState === 'failed') endLeg(leg, 'Không kết nối được');
  };
  Object.assign(leg, { pc, audio: a, video: v });
  if (offerer) useDc(leg, KTV.slot(pc, C.stream, true));
}
// Camera: ours only from a button press (📹 or 📷); a child's picture shows when the child turns the camera on.
function useDc(leg, dc) {
  leg.dc = dc;
  KTV.listen(dc, (on) => { leg.cam = on; leg.video.classList.toggle('off', !on); if (on) leg.video.play().catch(() => {}); vidShown(); });
}
function vidShown() {
  $('callView').classList.toggle('video', !!C && C.legs.some((l) => l.cam && !l.over));
  $('cvSelf').srcObject = KTV.cam; $('cvSelf').classList.toggle('hide', !KTV.cam);
  $('cvCam').classList.toggle('on', !!KTV.cam);
  $('cvCam').querySelector('span').textContent = KTV.cam ? 'Tắt camera' : 'Bật camera';
}
async function camSet(on) {
  try { await KTV.set(on, C ? C.legs.filter((l) => l.pc && !l.over) : []); }
  catch (e) { $('cvSub').textContent = /NotAllowed|Permission/i.test(e.name + e.message) ? 'Chưa cho phép dùng camera' : 'Không bật được camera'; }
  vidShown();
}
$('cvCam').onclick = () => { if (C) camSet(!KTV.cam); };
const clock = (ms) => { const s = Math.floor(ms / 1000); return `${Math.floor(s / 60)}:${pad(s % 60)}`; };
const legNames = (f) => C.legs.filter(f).map((l) => devName(l.dev)).join(', ');
function talking() {
  if (!C) return;
  ring(false);
  if (!C.t0) { C.t0 = Date.now(); C.clock = setInterval(talking, 1000); }
  const waiting = C.legs.filter((l) => !l.up && !l.over).map((l) => `${devName(l.dev)}: đang chờ`).join(' · ');
  cv(`Đang nói chuyện với ${legNames((l) => l.up && !l.over) || devName(C.legs[0]?.dev)}`, clock(Date.now() - C.t0) + (waiting ? ' · ' + waiting : ''), 'talking');
}
function closeLeg(l) {
  l.over = true;
  try { l.pc?.close(); } catch {}
  if (l.audio) { l.audio.srcObject = null; l.audio.remove(); }
  if (l.video) { l.video.srcObject = null; l.video.remove(); }
  l.cam = false;
  dismissed.add(l.id);
}
function cleanup() {
  if (!C) return;
  ring(false);
  clearInterval(C.poll); clearInterval(C.clock);
  C.stream?.getTracks().forEach((t) => t.stop());
  C.legs.forEach(closeLeg);
  C = null;
  KTV.stop(); vidShown();
  $('cvMute').classList.remove('on');
}
function over(text) { cleanup(); cv(text, '', 'over'); setTimeout(() => { if (!C) hideCv(); }, 2500); poll(); }
// One computer's leg ended: the call goes on while another leg is still there.
function endLeg(l, text) {
  if (!C || l.over) return;
  closeLeg(l);
  if (C.legs.every((x) => x.over)) return over(C.legs.length > 1 ? 'Đã kết thúc' : text);
  if (C.t0) talking();
}
function hangup(text) {
  if (!C) return;
  for (const l of C.legs) if (l.id && !l.over) api(`/api/call/${l.id}/end`, { via: l.via, from: LEG }).catch(() => {});
  over(text || 'Đã kết thúc');
}
// Every second while ringing / connecting; every 5 s once talking (the relay's lost-call timeout is 20 s). Also
// at once when the relay wakes us (callNow): the child's answer then connects without waiting for the next tick.
function startPolling() { C.poll = setInterval(pollCall, 1000); }
function callNow() { if (C?.poll && !C.t0) pollCall(true); }
async function pollCall(now) {
  const c = C;
  if (!c || c.polling) return;
  if (!now && c.t0 && Date.now() - (c.polled || 0) < 5000) return;
  c.polled = Date.now();
  c.polling = true;
  try {
    for (const l of c.legs) {
      if (!l.id || l.over) continue;
      try {
        const x = await api(`/api/call/${l.id}`);
        if (c !== C) return;
        if (x.state === 'ended') { endLeg(l, endText(x)); continue; }
        // The other side's SDP again with more ICE candidates (trickle): add the new ones.
        const more = async (enc) => { if (enc && enc !== l.got) { l.got = enc; TRK.add(l.pc, await openSdp(enc), l.seen); } };
        if (c.dir === 'down' && x.state === 'active' && x.answer && !l.remote) {
          l.remote = true;
          ring(false);
          if (!c.t0) cv('Đang kết nối…', legNames((y) => y.remote), 'calling');
          const sdp = await openSdp(x.answer);
          await l.pc.setRemoteDescription({ type: 'answer', sdp });
          Object.assign(l, { got: x.answer, seen: TRK.seen(sdp) });
        } else if (l.seen) await more(c.dir === 'down' ? x.answer : x.offer);
      } catch (e) {
        if (e.message === 'Không thấy cuộc gọi') endLeg(l, 'Đã kết thúc');
        else if (/mã hoá|giải mã/.test(e.message)) { api(`/api/call/${l.id}/end`, {}).catch(() => {}); endLeg(l, e.message); }
      }
    }
  } finally { c.polling = false; }
}
function endText(x) {
  const n = devName(x.device);
  const m = { declined: `${n} từ chối cuộc gọi`, missed: `${n} không nghe máy`, locked: `Máy của ${n} đang khóa`,
    nologin: `${n} chưa đăng nhập máy`, lost: 'Mất kết nối', cancelled: 'Cuộc gọi đã hủy' };
  if (x.auto && !x.answered_at && x.reason !== 'cancelled') return `Máy của ${n} không tự nghe máy được`;
  if (x.dir === 'up' && x.reason === 'cancelled') return `${n} đã tắt máy`;
  if (x.reason === 'hangup') return 'Đã kết thúc' + (x.answered_at ? ' · ' + clock(x.ended_at - x.answered_at) : '');
  return m[x.reason] || 'Đã kết thúc';
}
async function startCall(auto, video) {
  if (C || needKey()) return;
  const targets = DEV === 'all' ? S.devices.filter(online) : S.devices.filter((d) => d.id === DEV);
  if (!targets.length) return alertBox(DEV === 'all' ? 'Không có máy nào đang bật' : `Máy của ${devName(DEV)} đang tắt`);
  const names = targets.map((d) => d.name).join(', ');
  C = { dir: 'down', auto, legs: targets.map((d) => ({ dev: d.id })) };
  cv(auto ? `Đang gọi ${names} (máy tự trả lời)…` : `Đang gọi ${names}…`, 'Đang bật micro', 'calling');
  try {
    C.stream = await navigator.mediaDevices.getUserMedia(MIC);
    if (video) await camSet(true);
    $('cvSub').textContent = 'Đang chuẩn bị…';
    const errs = [];
    await Promise.all(C.legs.map(async (l) => {
      try {
        await makeLeg(l, true);
        if (KTV.cam) await KTV.set(true, [l]);
        await l.pc.setLocalDescription(await l.pc.createOffer());
        await firstCand(l.pc, 1000);   // trickle: the rest of the candidates follow (TRK.out)
        if (!C) return;
        const sent = l.pc.localDescription.sdp;
        l.id = (await api('/api/call', { offer: await KT.encText(sent), auto: !!auto, video: !!KTV.cam, device: l.dev, trickle: true })).id;
        TRK.out(l.pc, sent, async (sdp) => api(`/api/call/${l.id}/sdp`, { sdp: await KT.encText(sdp), from: LEG }));
      } catch (e) { errs.push(e.message); closeLeg(l); }
    }));
    if (!C) return;
    if (C.legs.every((l) => l.over)) throw new Error(errs[0] || 'Không gọi được');
    ring(true, 'out');
    $('cvSub').textContent = (auto ? 'Đang chờ máy tự nghe máy' : 'Đang đổ chuông') + (errs.length ? ' · ' + errs.join(' · ') : '');
    startPolling();
  } catch (e) {
    const msg = /Permission|NotAllowed/i.test(e.name + e.message) ? 'Chưa cho phép dùng micro' : e.message;
    cleanup(); cv('Không gọi được', msg, 'over'); setTimeout(() => { if (!C) hideCv(); }, 3500);
  }
}
$('btnCall').onclick = () => startCall(false);
$('btnVideo').onclick = () => startCall(false, true);
$('btnAuto').onclick = () => startCall(true);
// Incoming: the poll sees a child's call ringing.
function watchCall() {
  const calls = S.calls || [];
  if (C && C.dir === 'up' && !C.answering) {
    const k = calls.find((x) => x.id === C.legs[0].id);
    if (!k) return over(`${devName(C.legs[0].dev)} đã tắt máy`);
    if (k.state === 'active') return over(k.answerer === S.me ? 'Đã nghe máy trên thiết bị khác' : `${PARENT[k.answerer] || 'Người khác'} đã nghe máy`);
  }
  const k = calls.find((x) => x.dir === 'up' && x.state === 'ringing' && !dismissed.has(x.id));
  if (C || !k) return;
  C = { dir: 'up', legs: [{ id: k.id, dev: k.device }] };
  cv(`${devName(k.device)} đang gọi`, 'Bấm Nghe để nói chuyện', 'ringing');
  ring(true, 'in');
}
$('cvAnswer').onclick = () => answerCall(false);
$('cvAnswerCam').onclick = () => answerCall(true);
async function answerCall(cam) {
  if (!C || C.dir !== 'up' || C.answering) return;
  C.answering = true;
  ring(false);
  const l = C.legs[0];
  cv('Đang kết nối…', '', 'calling');
  try {
    const x = await api(`/api/call/${l.id}`);
    if (x.state !== 'ringing') return over(x.state !== 'active' ? `${devName(l.dev)} đã tắt máy`
      : x.answerer === S.me ? 'Đã nghe máy trên thiết bị khác' : `${PARENT[x.answerer] || 'Người khác'} đã nghe máy`);
    C.stream = await navigator.mediaDevices.getUserMedia(MIC);
    await makeLeg(l, false);
    const offer = await openSdp(x.offer);
    await l.pc.setRemoteDescription({ type: 'offer', sdp: offer });
    Object.assign(l, { got: x.offer, seen: TRK.seen(offer) });
    useDc(l, KTV.slot(l.pc, C.stream, false));
    if (cam) await camSet(true);
    await l.pc.setLocalDescription(await l.pc.createAnswer());
    await (x.trickle ? firstCand(l.pc, 1000) : gather(l.pc));   // the child's device trickles: answer at once
    const sent = l.pc.localDescription.sdp;
    await api(`/api/call/${l.id}/answer`, { answer: await KT.encText(sent), from: LEG });
    TRK.out(l.pc, sent, async (sdp) => api(`/api/call/${l.id}/sdp`, { sdp: await KT.encText(sdp), from: LEG }));
    startPolling();
  } catch (e) { cleanup(); cv('Không nghe được', e.message, 'over'); setTimeout(() => { if (!C) hideCv(); }, 3500); }
}
$('cvEnd').onclick = () => { if (C) hangup(C.dir === 'up' && !C.answering ? 'Đã từ chối' : 'Đã kết thúc'); else hideCv(); };
$('cvMute').onclick = () => {
  const t = C?.stream?.getAudioTracks()[0];
  if (!t) return;
  t.enabled = !t.enabled;
  $('cvMute').classList.toggle('on', !t.enabled);
  $('cvMute').querySelector('span').textContent = t.enabled ? 'Tắt tiếng' : 'Bật tiếng';
};
window.addEventListener('pagehide', () => {
  for (const l of C?.legs || []) if (l.id && !l.over)
    fetch(`/api/call/${l.id}/end`, { method: 'POST', credentials: 'same-origin', keepalive: true, headers: { 'content-type': 'application/json' }, body: JSON.stringify({ via: l.via, from: LEG }) });
});

if ('serviceWorker' in navigator) navigator.serviceWorker.register('/sw.js').catch(() => {});
boot().catch((e) => { $('login').classList.remove('hide'); $('loginErr').textContent = e.message; });
