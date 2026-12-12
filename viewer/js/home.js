// The home page: lessons, the tutor's state and sessions, the review queue (what the
// teacher noted to come back to, across sessions), documents and tools. Talks to the
// tutor through the server like the board's Tutor panel (POST /tutor; {"op":"tutor"} back).
import { markdown, typeset } from './markdown.js';
import { registerApp } from './pwa.js';

const $ = (s) => document.querySelector(s);
const el = (tag, props = {}, ...kids) => { const e = Object.assign(document.createElement(tag), props); e.append(...kids); return e; };
const MODEL_NAMES = { 'claude-opus-5-5': 'Opus 5.5', 'claude-sonnet-5-5': 'Sonnet 5.5', 'claude-haiku-5-5': 'Haiku 5.5' };
const plural = (n, w) => `${n} ${w}${n === 1 ? '' : 's'}`;
const when = (iso) => (iso ? new Date(iso).toLocaleString([], { dateStyle: 'medium', timeStyle: 'short' }) : '');
const isStatic = document.documentElement.hasAttribute('data-static');

let state = null, sessions = [], review = [], live = false, filter = 'todo';

// ── lessons ──
async function lessons() {
  try {
    const list = await (await fetch('lessons/index.json')).json();
    $('#lesson-count').textContent = list.length;
    $('#lessons').replaceChildren(...list.map((l) => {
      const [name, detail] = l.title.split(/\s*\((.*)\)\s*$/);
      return el('a', { className: 'lesson', href: `./?lesson=${encodeURIComponent(l.file.replace(/\.vcl$/, ''))}` }, el('b', { textContent: name }), el('small', { textContent: detail ?? l.file }));
    }));
  } catch { $('#lessons').append(el('p', { className: 'empty', textContent: "Couldn't load the lesson list." })); }
  if (isStatic) return;
  try {
    const r = await fetch('library/index.json');
    if (!r.ok) return;
    const lib = (await r.json()).lessons ?? [];
    const groups = new Map();
    for (const l of lib) {
      const dir = l.file.includes('/') ? l.file.slice(0, l.file.lastIndexOf('/')) : 'Library';
      if (!groups.has(dir)) groups.set(dir, []);
      groups.get(dir).push(l);
    }
    $('#library').replaceChildren(...[...groups].flatMap(([dir, ls]) => [
      el('div', { className: 'group', textContent: `${dir} · ${plural(ls.length, 'lesson')}` }),
      el('div', { className: 'lessons' }, ...ls.map((l) => el('a', { className: 'lesson', href: `./?lesson=${encodeURIComponent(`library/${l.file}`)}` }, el('b', { textContent: l.title }), el('small', { textContent: l.file })))),
    ]));
  } catch {}
}

// ── server link ──
const base = location.origin;
function send(msg) {
  if (!live) return;
  fetch(`${base}/tutor`, { method: 'POST', body: JSON.stringify({ from: 'viewer', ...msg }) }).catch(() => {});
}
let helloTimer = null, fresh = false;
function hello() {
  fresh = false;
  send({ cmd: 'hello' });
  clearTimeout(helloTimer);
  helloTimer = setTimeout(() => { if (!fresh) { state = null; renderTutor(); } }, 1500);
}
function connect() {
  if (isStatic || !location.protocol.startsWith('http')) return setServer(false);
  const ws = new WebSocket(`${location.protocol === 'https:' ? 'wss' : 'ws'}://${location.host}/ws`);
  ws.onopen = () => {
    setServer(true);
    hello();
    send({ cmd: 'sessions' });
    send({ cmd: 'review' });
    send({ cmd: 'library' });
  };
  ws.onmessage = (e) => {
    for (const line of String(e.data).split('\n')) {
      if (!line.startsWith('{"op":"tutor"')) continue;
      try { receive(JSON.parse(line)); } catch {}
    }
  };
  ws.onclose = () => { setServer(false); setTimeout(connect, 2000); };
}
setInterval(() => { if (live) hello(); }, 15000);

function setServer(on) {
  live = on;
  $('#server').dataset.state = on ? 'live' : 'offline';
  $('#server span').textContent = on ? 'server live' : isStatic ? 'published copy' : 'server offline';
  if (!on) { state = null; renderTutor(); }
}

function receive(m) {
  if (m.from !== 'tutor') return;
  if (m.kind === 'state') {
    const was = state?.session.id;
    fresh = true;
    state = m;
    renderTutor();
    if (was !== m.session.id || m.busy === false) { send({ cmd: 'sessions' }); send({ cmd: 'review' }); send({ cmd: 'library' }); send({ cmd: 'courses' }); }
  } else if (m.kind === 'note') {
    if (state) state.notes.push(m.note);
    review.unshift({ ...m.note, session: state?.session.id, title: state?.session.title });
    renderTutor();
    renderReview();
  } else if (m.kind === 'sessions') { sessions = m.list; renderSessions(); }
  else if (m.kind === 'review') { review = m.notes; renderReview(); }
  else if (m.kind === 'library') renderLibrary(m.items);
  else if (m.kind === 'courses') renderCourses(m.list, m.current);
  else if (m.kind === 'course') send({ cmd: 'courses' });
  else if (m.kind === 'kept') send({ cmd: 'library' });
  else if (m.kind === 'doc') { openDoc(m); if (m.what === 'summary') resetSummary(); }
  else if (m.kind === 'error') { resetSummary(); alert(m.text); }
}

// ── the tutor card ──
function liveState() {
  if (!state) return 'off';
  if (state.busy) return 'thinking';
  if (state.via === 'claude' && !state.claude?.running) return 'idle';
  return 'ready';
}

function renderTutor() {
  const s = state, ls = liveState();
  $('#tutor-pill').dataset.state = ls;
  $('#tutor-pill span').textContent = { off: 'no tutor', idle: 'tutor connected', ready: 'tutor active', thinking: 'tutor thinking…' }[ls];
  $('#tutor-off').hidden = !!s;
  $('#tutor-on').hidden = !s;
  if (!s) return;
  const who = s.via === 'api' ? 'Claude API' : 'Claude Code';
  $('#t-via').textContent = `${who} · ${MODEL_NAMES[s.model] ?? s.model} · effort ${s.effort}${ls === 'thinking' ? ' · thinking…' : ls === 'idle' ? ' · starts on your next question' : ''}`;
  $('#t-title').textContent = s.session.title || 'New session';
  $('#t-meta').textContent = s.session.title ? `Started ${when(s.session.started)}` : 'Ask something to start it; it is saved as you go.';
  $('#st-turns').textContent = s.session.turns;
  $('#st-notes').textContent = s.notes.length;
  for (const b of document.querySelectorAll('[data-doc]')) b.disabled = !s.session.title;
  if (!waitingSummary) $('#t-summary').disabled = !s.session.title;
  const o = s.origin ?? {};
  const rows = [
    ['Session', s.session.id],
    ['Folder', s.session.dir ?? `${s.data}/sessions/ (made on the first question)`],
    ...(s.claude?.resume ? [['In Claude Code', s.claude.resume]] : []),
    ['Tutor', `${o.user ?? ''}@${o.host ?? '?'} · pid ${o.pid ?? '?'} · since ${when(o.since)}`],
    ['Started in', o.cwd ?? '?'],
  ];
  $('#t-origin').replaceChildren(...rows.flatMap(([k, v]) => [el('dt', { className: 'muted', textContent: k }), el('dd', { style: 'margin:0;overflow-wrap:anywhere' }, el('code', { textContent: v }))]));
}

let waitingSummary = false;
function resetSummary() { waitingSummary = false; $('#t-summary').textContent = 'Write study notes'; $('#t-summary').disabled = !state?.session.title; }
$('#t-summary').onclick = () => { waitingSummary = true; $('#t-summary').disabled = true; $('#t-summary').textContent = 'Writing…'; send({ cmd: 'summary' }); };
$('#t-new').onclick = () => { if (confirm('Start a new session? The current one stays saved and can be resumed.')) send({ cmd: 'new' }); };
for (const b of document.querySelectorAll('[data-doc]')) b.onclick = () => send({ cmd: 'get', what: b.dataset.doc });
$('#ask').onsubmit = async (e) => {
  e.preventDefault();
  const q = $('#ask-text').value.trim();
  if (!q || !live) return;
  await fetch(`${base}/ask`, { method: 'POST', body: q }).catch(() => {});
  location.href = './'; // the answer is drawn on the board
};

// ── review queue ──
const TODO = new Set(['revisit', 'misconception', 'note']);
function renderReview() {
  const shown = review.filter((n) => (filter === 'todo' ? TODO.has(n.tag) : n.tag === filter));
  $('#st-review').textContent = review.filter((n) => TODO.has(n.tag)).length;
  $('#review-count').textContent = shown.length ? shown.length : '';
  if (!shown.length) {
    $('#review').replaceChildren(el('li', { className: 'empty', textContent: live ? (state || review.length ? 'Nothing here yet.' : 'Start the tutor to see its notes.') : 'Connect to the server to see the notes.' }));
    return;
  }
  $('#review').replaceChildren(...shown.slice(0, 200).map((n) => {
    const ask = el('button', { className: 'btn small', textContent: 'Revisit ▸', title: 'Ask the teacher to go over this again (in its session)' });
    ask.onclick = () => revisit(n);
    return el('li', {},
      el('span', { className: `tag ${n.tag}`, textContent: n.tag }),
      el('div', { className: 'main' }, el('span', { textContent: n.text }), el('small', { textContent: `${n.title ?? ''}${n.at ? ` · ${when(n.at)}` : ''}` })),
      el('div', { className: 'side' }, ask));
  }));
}
for (const b of document.querySelectorAll('#review-filters button')) b.onclick = () => {
  filter = b.dataset.tag;
  for (const x of document.querySelectorAll('#review-filters button')) x.setAttribute('aria-pressed', String(x === b));
  renderReview();
};

/** Go over a note again: in its own session (it remembers the context), on the board. */
async function revisit(n) {
  if (!state) return alert('Start the tutor first (tools/live.sh).');
  if (n.session && n.session !== state.session.id) send({ cmd: 'resume', id: n.session });
  const q = n.tag === 'misconception'
    ? `Let's revisit a misconception you noted: ${n.text}. Check whether I still hold it, with a quick question first.`
    : n.tag === 'next' ? `Let's go on to this, as you suggested: ${n.text}.`
      : `Let's revisit something you noted: ${n.text}. Start with a quick question to see where I am.`;
  await new Promise((r) => setTimeout(r, 300));
  await fetch(`${base}/ask`, { method: 'POST', body: q }).catch(() => {});
  location.href = './';
}

// ── sessions ──
function renderSessions() {
  $('#session-count').textContent = sessions.length || '';
  $('#st-sessions').textContent = sessions.length;
  if (!sessions.length) { $('#sessions').replaceChildren(el('li', { className: 'empty', textContent: live ? 'No saved sessions yet.' : 'Connect to the server to see them.' })); return; }
  $('#sessions').replaceChildren(...sessions.map((s) => {
    const current = s.id === state?.session.id;
    const resume = el('button', { className: 'btn small', textContent: current ? 'Open' : 'Resume', title: current ? 'Open the board' : 'Continue this conversation, with its memory' });
    resume.onclick = () => { if (!current) send({ cmd: 'resume', id: s.id }); setTimeout(() => { location.href = './'; }, current ? 0 : 300); };
    const notes = el('button', { className: 'btn small', textContent: s.summary ? 'Study notes' : 'Transcript' });
    notes.onclick = () => send({ cmd: 'get', what: s.summary ? 'summary' : 'transcript', id: s.id });
    return el('li', {},
      el('div', { className: 'main' }, el('span', { textContent: s.title || 'Untitled' }),
        el('small', { textContent: `${when(s.updated || s.started)} · ${plural(s.turns, 'turn')} · ${plural(s.notes, 'note')}${current ? ' · open now' : ''}` })),
      el('div', { className: 'side' }, resume, notes));
  }));
}

// ── courses ──
function renderCourses(list, current) {
  $('#course-count').textContent = list.length || '';
  if (!list.length) { $('#courses').replaceChildren(el('p', { className: 'empty', textContent: 'No courses yet.' })); return; }
  $('#courses').replaceChildren(...list.map((c) => {
    const go = el('button', { className: 'btn small primary', textContent: c.name === current ? 'Open the board' : 'Continue', title: 'A new session in this course, picking up from its progress' });
    go.onclick = () => {
      if (c.name !== current) send({ cmd: 'new', course: c.name });
      setTimeout(() => { location.href = './'; }, c.name === current ? 0 : 300);
    };
    const outline = el('button', { className: 'btn small', textContent: 'Outline', disabled: !c.outline });
    outline.onclick = () => send({ cmd: 'get', what: 'outline', id: c.name });
    const progress = el('button', { className: 'btn small', textContent: 'Progress', disabled: !c.progress?.trim() });
    progress.onclick = () => send({ cmd: 'get', what: 'progress', id: c.name });
    const prog = el('div', { className: 'prog' });
    if (c.progress?.trim()) prog.innerHTML = markdown(c.progress); else prog.textContent = c.outline ? 'No progress noted yet.' : 'Not started: the teacher writes the outline on the first question.';
    return el('div', { className: `course${c.name === current ? ' current' : ''}` },
      el('b', { textContent: c.title }),
      el('small', { textContent: `${plural(c.sessions, 'session')}${c.updated ? ` · ${when(c.updated)}` : ''} · ${c.material.join(', ')}` }),
      prog, el('div', { className: 'row' }, go, outline, progress));
  }));
}

// ── the drawing library ──
function renderLibrary(items) {
  $('#library-count').textContent = items.length || '';
  if (!items.length) { $('#drawings').replaceChildren(el('p', { className: 'empty', textContent: live && state ? 'Nothing kept yet: keep a drawing from the Tutor panel on the board, or ask the teacher to keep one.' : 'Start the tutor to see the library.' })); return; }
  $('#drawings').replaceChildren(...items.map((i) => {
    // SVG shown as an image (no scripts run in an <img>).
    const pic = el('div', { className: 'pic' }, i.src
      ? el('img', { alt: i.name, src: `data:image/svg+xml;charset=utf-8,${encodeURIComponent(/xmlns=/.test(i.src) ? i.src : i.src.replace(/<svg\b/, '<svg xmlns="http://www.w3.org/2000/svg"'))}` })
      : el('span', { textContent: i.op }));
    const place = el('button', { className: 'btn small', textContent: 'Show on board', title: `Place it on the board (use ${i.name} 0,0)` });
    place.onclick = async () => {
      await fetch(`${base}/vcl`, { method: 'POST', body: `${i.name}_${Date.now() % 1000}: use ${i.name} 0,0\n` }).catch(() => {});
      location.href = './';
    };
    const remove = el('button', { className: 'btn small', textContent: 'Remove' });
    remove.onclick = () => { if (confirm(`Remove "${i.name}" from the library? (Lessons that use it will need it defined again.)`)) send({ cmd: 'unkeep', name: i.name }); };
    return el('div', { className: 'drawing' }, pic, el('b', { textContent: i.name }), el('small', { textContent: i.about || i.op }),
      el('div', { className: 'row' }, place, remove));
  }));
}

// ── documents ──
let doc = { text: '', file: 'notes.md', source: false };
function openDoc(m) {
  const names = { transcript: 'Transcript', notes: 'Notes', summary: 'Study notes', outline: 'Outline', progress: 'Progress' };
  doc = { text: m.text || '', file: `${(m.title || 'session').toLowerCase().replace(/[^a-z0-9]+/g, '-').slice(0, 40)}-${m.what}.md`, source: false, empty: `No ${names[m.what].toLowerCase()} yet.` };
  $('#doc-title').textContent = `${names[m.what]}: ${m.title || 'this session'}`;
  $('#doc-path').textContent = m.path ?? '';
  renderDoc();
  $('#doc').hidden = false;
}
function renderDoc() {
  const body = $('#doc-body');
  $('#doc-source').textContent = doc.source ? 'Rendered' : 'Source';
  if (!doc.text) { body.textContent = doc.empty; return; }
  if (doc.source) { body.replaceChildren(el('pre', { textContent: doc.text, style: 'white-space:pre-wrap;font:13px/1.55 ui-monospace,monospace' })); return; }
  body.innerHTML = markdown(doc.text);
  typeset(body);
}
$('#doc-source').onclick = () => { doc.source = !doc.source; renderDoc(); };
$('#doc-close').onclick = () => { $('#doc').hidden = true; };
$('#doc').onclick = (e) => { if (e.target === $('#doc')) $('#doc').hidden = true; };
addEventListener('keydown', (e) => { if (e.key === 'Escape') $('#doc').hidden = true; });
$('#doc-copy').onclick = () => navigator.clipboard?.writeText(doc.text);
$('#doc-save').onclick = () => {
  const a = el('a', { href: URL.createObjectURL(new Blob([doc.text], { type: 'text/markdown' })), download: doc.file });
  a.click();
  setTimeout(() => URL.revokeObjectURL(a.href), 1000);
};

// ── tools ──
if (/^(localhost|127\.0\.0\.1|\[::1\])$/.test(location.hostname) && location.port) $('#headset').hidden = false;
else $('#tool-headset').hidden = true;
fetch('assets/index.json').then((r) => (r.ok ? r.json() : null)).then((a) => {
  const n = a?.files?.length ?? 0;
  if (n) $('#assets-count').textContent = `${plural(n, 'file')} to show with svg and model`;
  else $('#tool-assets').hidden = true;
}).catch(() => { $('#tool-assets').hidden = true; });

// ── phones ──
const QR_SRC = 'https://cdn.jsdelivr.net/npm/qrcode-generator@1.4.4/qrcode.js';
let qrLib = null;
function loadQr() {
  qrLib ??= new Promise((ok, fail) => {
    const s = el('script', { src: QR_SRC, onload: () => ok(window.qrcode), onerror: () => fail(new Error('no QR library')) });
    document.head.append(s);
  });
  return qrLib;
}

/** On the computer running the server: how a phone opens this, with QR codes to scan. */
async function phoneCard() {
  if (isStatic || !/^(localhost|127\.0\.0\.1|\[::1\])$/.test(location.hostname)) return;
  let info;
  try { info = await (await fetch(`${base}/info`)).json(); } catch { return; }
  $('#phone').hidden = false;
  const body = $('#phone-body');
  if (!info.reachable) {
    body.replaceChildren(el('p', { className: 'muted', style: 'margin:0', innerHTML: 'Only this computer can open the board now. To open it on your phone, let the server be reached from other devices: in VCL Desktop tick <b>Reachable from the headset and phone</b>, or start it with <code>tools/live.sh --host 0.0.0.0</code>.' }));
    return;
  }
  const ways = [];
  if (info.tailscale) ways.push(['Anywhere, with Tailscale', info.tailscale, 'Your phone needs the Tailscale app on the same tailnet. Works away from home too.']);
  if (info.lan) ways.push(['On the same Wi-Fi', info.lan, `This computer's firewall must let devices in on port ${info.port}.`]);
  if (!ways.length) { body.replaceChildren(el('p', { className: 'muted', textContent: "Couldn't find this computer's network address." })); return; }
  let qrcode = null;
  try { qrcode = await loadQr(); } catch {}
  body.replaceChildren(...ways.map(([title, ip, note]) => {
    const url = `http://${ip}:${info.port}/home.html`;
    const qr = el('div', { className: 'qr', title: url });
    if (qrcode) { const q = qrcode(0, 'M'); q.addData(url); q.make(); qr.innerHTML = q.createSvgTag({ cellSize: 4, margin: 2, scalable: true }); } else qr.hidden = true;
    return el('div', { className: 'way' }, qr, el('div', {}, el('b', { textContent: title }), el('code', { textContent: url }), el('small', { textContent: `Scan it with the phone's camera, or type the address. ${note}` })));
  }));
}

/** In the installed app (the published copy): open the live server on your computer. */
function connectForm() {
  if (!isStatic) return;
  const form = $('#connect'), input = $('#connect-addr');
  $('#off-title').textContent = 'The live teacher runs on your computer';
  $('#off-local').hidden = true;
  form.hidden = false;
  $('#connect-hint').hidden = false;
  try { input.value = localStorage.getItem('vcl.computer') ?? ''; } catch {}
  form.onsubmit = (e) => {
    e.preventDefault();
    let a = input.value.trim().replace(/^https?:\/\//, '').replace(/\/.*$/, '');
    if (!a) return;
    if (!/:\d+$/.test(a)) a += ':8080';
    try { localStorage.setItem('vcl.computer', a); } catch {}
    location.href = `http://${a}/home.html`;
  };
}

lessons();
phoneCard();
connectForm();
renderReview();
renderSessions();
connect();
registerApp();
