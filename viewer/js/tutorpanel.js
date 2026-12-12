// The Tutor panel: the running tutor's session, the notes it keeps while teaching,
// study notes, transcripts, earlier sessions, and its model and effort. Talks to the
// tutor (tools/tutor) through the server: POST /tutor out, {"op":"tutor"} events back.
import { markdown, typeset } from './markdown.js';

const MODEL_NAMES = { 'claude-opus-5-5': 'Opus 5.5', 'claude-sonnet-5-5': 'Sonnet 5.5', 'claude-haiku-5-5': 'Haiku 5.5' };
const DOC_NAMES = { transcript: 'Transcript', notes: 'Notes', summary: 'Study notes', outline: 'Outline', progress: 'Progress' };
const TAG_NAMES = { revisit: 'revisit', misconception: 'misconception', next: 'next', solid: 'solid', note: 'note' };

export class TutorPanel {
  /** `base()`: the server's http base URL, or null when not connected. */
  constructor({ base, log }) {
    this.base = base;
    this.log = log;
    this.state = null;
    this.el = document.querySelector('#tutor');
    this.btn = document.querySelector('#tutor-btn');
    this.doc = document.querySelector('#doc');
    const $ = (s) => this.el.querySelector(s);
    this.q = $;

    this.btn.onclick = (e) => { e.stopPropagation(); this.show(this.el.hidden); };
    document.addEventListener('pointerdown', (e) => {
      if (!this.el.hidden && !this.el.contains(e.target) && !this.btn.contains(e.target) && !this.doc.contains(e.target)) this.show(false);
    });
    document.addEventListener('keydown', (e) => {
      if (e.key !== 'Escape') return;
      if (!this.doc.hidden) this.doc.hidden = true; else this.show(false);
    });

    $('#t-new').onclick = () => { if (confirm('Start a new session? The current one stays saved and can be resumed.')) this.send({ cmd: 'new' }); };
    $('#t-earlier').onclick = () => {
      const list = $('#t-sessions');
      list.hidden = !list.hidden;
      if (!list.hidden) { list.innerHTML = '<li class="muted">Loading…</li>'; this.send({ cmd: 'sessions' }); }
    };
    $('#t-summary').onclick = () => { this.waitingSummary = true; $('#t-summary').disabled = true; $('#t-summary').textContent = 'Writing…'; this.send({ cmd: 'summary' }); };
    for (const what of ['transcript', 'notes', 'summary']) $(`#t-open-${what}`).onclick = () => this.send({ cmd: 'get', what });
    $('#t-keep').onclick = () => {
      const id = $('#t-keep-id').value, name = $('#t-keep-name').value.trim();
      if (!id) return this.log('warning', 'nothing on the board to keep yet');
      if (!/^[A-Za-z_]\w*$/.test(name)) return this.log('warning', 'give it a plain name: letters, digits, _');
      this.send({ cmd: 'keep', id, name });
      $('#t-keep-name').value = '';
    };
    $('#t-courses').onclick = () => {
      const box = $('#t-course-list');
      box.hidden = !box.hidden;
      if (!box.hidden) { $('#t-course-items').innerHTML = '<li class="muted">Loading…</li>'; this.send({ cmd: 'courses' }); }
    };
    for (const what of ['outline', 'progress']) $(`#t-open-${what}`).onclick = () => this.send({ cmd: 'get', what });
    $('#t-course-new').onsubmit = (e) => {
      e.preventDefault();
      const f = e.target, title = f.title.value.trim(), material = f.material.value.trim();
      const name = slug(title).slice(0, 40);
      if (!title || !material) return;
      this.send({ cmd: 'newcourse', name, title, material: [material], start: true });
      f.reset();
      $('#t-course-list').hidden = true;
    };
    $('#t-read-add').onsubmit = (e) => {
      e.preventDefault();
      const dir = e.target.dir.value.trim();
      if (!dir || !this.state) return;
      this.send({ cmd: 'read', dirs: [...this.ownRead(), dir] });
      e.target.reset();
    };
    $('#t-model').onchange = (e) => this.send({ cmd: 'set', model: e.target.value });
    $('#t-effort').onchange = (e) => this.send({ cmd: 'set', effort: e.target.value });

    this.doc.querySelector('#doc-source').onclick = () => { this.docSource = !this.docSource; this.renderDoc(); };
    this.doc.querySelector('#doc-close').onclick = () => { this.doc.hidden = true; };
    this.doc.onclick = (e) => { if (e.target === this.doc) this.doc.hidden = true; };
    this.doc.querySelector('#doc-copy').onclick = () => navigator.clipboard?.writeText(this.docText ?? '').then(() => this.log('info', 'copied'));
    this.doc.querySelector('#doc-save').onclick = () => {
      const a = document.createElement('a');
      a.href = URL.createObjectURL(new Blob([this.docText ?? ''], { type: 'text/markdown' }));
      a.download = this.docFile ?? 'notes.md';
      a.click();
      setTimeout(() => URL.revokeObjectURL(a.href), 1000);
    };
    this.render();
  }

  show(on) {
    this.el.hidden = !on;
    this.btn.setAttribute('aria-expanded', String(on));
    if (on) { this.hello(); this.send({ cmd: 'library' }); }
  }

  /** Server connection changed. */
  connected(live) {
    this.btn.hidden = !live;
    clearInterval(this.beat);
    if (!live) { this.state = null; this.render(); return; }
    this.hello();
    // Ask again now and then: a tutor that stopped answers no more, and the dot goes grey.
    this.beat = setInterval(() => this.hello(), 15000);
  }

  /** Ask the tutor for its state; with no answer soon, it isn't running. */
  hello() {
    this.send({ cmd: 'hello' });
    clearTimeout(this.helloTimer);
    this.helloTimer = setTimeout(() => { if (!this.fresh) { this.state = null; this.render(); } }, 1500);
    this.fresh = false;
  }

  send(msg) {
    const base = this.base();
    if (!base) return;
    fetch(`${base}/tutor`, { method: 'POST', body: JSON.stringify({ from: 'viewer', ...msg }) })
      .catch((e) => this.log('warning', `tutor: ${e.message}`));
  }

  /** An {"op":"tutor"} event. */
  receive(m) {
    if (m.from !== 'tutor') return;
    if (m.kind === 'state') {
      this.fresh = true;
      if (this.state?.busy && !m.busy && !this.el.hidden) this.send({ cmd: 'library' }); // a turn ended: new drawings
      this.state = m;
      this.render();
    } else if (m.kind === 'note' && this.state) {
      this.state.notes.push(m.note);
      this.renderNotes();
      this.btn.classList.add('ping');
      setTimeout(() => this.btn.classList.remove('ping'), 1200);
    } else if (m.kind === 'library') {
      this.renderLibrary(m);
    } else if (m.kind === 'kept') {
      this.log('info', `kept ${m.id} as ${m.name}: later sessions can place it with use ${m.name}`);
      this.send({ cmd: 'library' });
    } else if (m.kind === 'courses') {
      this.renderCourses(m.list, m.current);
    } else if (m.kind === 'course') {
      this.hello(); // its outline or progress changed
    } else if (m.kind === 'reading') {
      this.reading = m.text;
      this.renderLive();
    } else if (m.kind === 'sessions') {
      this.renderSessions(m.list, m.current);
    } else if (m.kind === 'doc') {
      if (m.what === 'summary' && this.waitingSummary) this.resetSummaryButton();
      this.openDoc(m);
    } else if (m.kind === 'error') {
      if (this.waitingSummary) this.resetSummaryButton();
      this.log('warning', `tutor: ${m.text}`);
    }
  }

  resetSummaryButton() {
    this.waitingSummary = false;
    const b = this.q('#t-summary');
    b.disabled = false;
    b.textContent = 'Write study notes';
  }

  /** off: no tutor; idle: tutor up, Claude Code not started yet; ready; thinking. */
  liveState() {
    const s = this.state;
    if (!s) return 'off';
    if (s.busy) return 'thinking';
    if (s.via === 'claude' && !s.claude?.running) return 'idle';
    return 'ready';
  }

  render() {
    const s = this.state, $ = this.q, live = this.liveState();
    this.btn.dataset.state = live;
    this.btn.title = {
      off: 'No tutor connected: start one with tools/live.sh',
      idle: 'Tutor connected; Claude starts on your next question',
      ready: 'Tutor active and ready',
      thinking: 'The teacher is thinking…',
    }[live] + (s?.session.title ? ` · ${s.session.title}` : '');
    $('#t-off').hidden = !!s;
    $('#t-on').hidden = !s;
    if (!s) return;
    if (!s.busy) this.reading = null;
    this.renderLive();
    this.renderOrigin();
    this.renderCourse();
    this.renderRead();
    $('#t-via').textContent = `${s.via === 'api' ? 'Claude API' : 'Claude Code'} · ${MODEL_NAMES[s.model] ?? s.model}${s.busy ? ' · thinking…' : ''}${s.waiting ? ` · sends your answers after ${s.waiting} more` : ''}`;
    $('#t-title').textContent = s.session.title || 'New session';
    $('#t-meta').textContent = s.session.title
      ? `${new Date(s.session.started).toLocaleString([], { dateStyle: 'medium', timeStyle: 'short' })} · ${plural(s.session.turns, 'turn')}`
      : 'Ask something to start it; it is saved as you go.';
    fill($('#t-model'), s.models, s.model, (m) => MODEL_NAMES[m] ?? m);
    fill($('#t-effort'), s.efforts, s.effort, (e) => e);
    for (const what of ['transcript', 'notes', 'summary']) $(`#t-open-${what}`).disabled = !s.session.title;
    if (!this.waitingSummary) $('#t-summary').disabled = !s.session.title;
    this.renderNotes();
    if (!$('#t-sessions').hidden) this.send({ cmd: 'sessions' });
  }

  renderLive() {
    const s = this.state, live = this.liveState();
    if (!s) return;
    this.q('#t-live').dataset.state = live;
    const who = s.via === 'api' ? 'Claude API' : 'Claude Code';
    this.q('#t-live-text').textContent = {
      idle: `Tutor connected · ${who} starts on your next question`,
      ready: `Active · ${who}${s.claude?.pid ? ` running (pid ${s.claude.pid})` : ''}`,
      thinking: this.reading ? `Reading · ${this.reading.replace(/^read /, '')}` : `Thinking · ${who}`,
    }[live];
  }

  /** The course this session follows: its progress, outline and progress documents. */
  renderCourse() {
    const c = this.state.course, $ = this.q;
    $('#t-course-title').textContent = c ? c.title : 'No course';
    $('#t-course-meta').textContent = c
      ? (c.outline ? 'Following its outline' : 'The teacher writes the outline from the material on the first question')
      : 'Free conversation. Pick a course to follow a book or syllabus.';
    $('#t-course-docs').hidden = !c;
    const prog = $('#t-course-progress');
    prog.hidden = !c?.progress?.trim();
    if (!prog.hidden) prog.innerHTML = markdown(c.progress);
  }

  renderCourses(list, current) {
    const ul = this.q('#t-course-items');
    const item = (label, sub, disabled, onclick) => {
      const li = document.createElement('li');
      const b = document.createElement('button');
      b.className = 'ghost session';
      b.disabled = disabled;
      b.innerHTML = '<span></span><small></small>';
      b.firstChild.textContent = label;
      b.lastChild.textContent = sub;
      b.onclick = onclick;
      li.append(b);
      return li;
    };
    const start = (course) => () => {
      if (!confirm(course ? 'Start a new session in this course? The current one stays saved.' : 'Start a new session without a course? The current one stays saved.')) return;
      this.send({ cmd: 'new', course });
      this.q('#t-course-list').hidden = true;
    };
    ul.replaceChildren(
      ...list.map((c) => item(c.title, `${plural(c.sessions, 'session')}${c.outline ? '' : ' · no outline yet'}${c.name === current ? ' · this session' : ''} · ${c.material.join(', ')}`, false, start(c.name))),
      ...(current ? [item('No course', 'A free conversation', false, start(null))] : []),
    );
    if (!list.length) ul.innerHTML = '<li class="muted">No courses yet: make one below.</li>';
  }

  /** The folders given with --read or added here (a course's material is added by itself). */
  ownRead() { return this.state?.read_own ?? []; }

  renderRead() {
    const ul = this.q('#t-read'), s = this.state, own = new Set(this.ownRead());
    if (!s.read?.length) { ul.innerHTML = '<li class="muted">None: the teacher can\'t see your files. Add a folder to let it read (and search) it.</li>'; return; }
    ul.replaceChildren(...s.read.map((d) => {
      const li = document.createElement('li');
      const code = document.createElement('code');
      code.textContent = d;
      li.append(code);
      if (own.has(d)) {
        const b = document.createElement('button');
        b.className = 'ghost';
        b.textContent = 'Remove';
        b.onclick = () => this.send({ cmd: 'read', dirs: this.ownRead().filter((x) => x !== d) });
        li.append(b);
      } else {
        const tag = document.createElement('small');
        tag.className = 'muted';
        tag.textContent = 'course';
        li.append(tag);
      }
      return li;
    }));
  }

  /** The drawings that can be kept, and those already kept. */
  renderLibrary(m) {
    const sel = this.q('#t-keep-id');
    const was = sel.value;
    sel.replaceChildren(...(m.keepable.length ? m.keepable.map((k) => new Option(`${k.id} (${k.op})`, k.id)) : [new Option('nothing named on the board', '')]));
    if (m.keepable.some((k) => k.id === was)) sel.value = was;
    this.q('#t-library').textContent = m.items.length
      ? `In the library: ${m.items.map((i) => i.name).join(', ')}. Claude can place them with use NAME; the Home page shows them.`
      : 'Nothing kept yet. Keep a drawing to reuse it in later lessons, or ask the teacher to keep one.';
  }

  /** Where the session lives and how to open it again. */
  renderOrigin() {
    const s = this.state, o = s.origin ?? {};
    const rows = [
      ['Session', s.session.id],
      ['Folder', s.session.dir ?? `${s.data}/sessions/ (made on the first question)`],
      ...(s.claude?.resume ? [['In Claude Code', s.claude.resume]] : s.via === 'claude' ? [['In Claude Code', 'resumable after the first question']] : []),
      ['Tutor', `${o.user ?? ''}@${o.host ?? '?'} · pid ${o.pid ?? '?'} · since ${o.since ? new Date(o.since).toLocaleString([], { dateStyle: 'short', timeStyle: 'short' }) : '?'}`],
      ['Started in', o.cwd ?? '?'],
      ['Server', o.server ?? '?'],
    ];
    const copyable = new Set(['Session', 'Folder', 'In Claude Code', 'Started in']);
    this.q('#t-origin-list').replaceChildren(...rows.flatMap(([k, v]) => {
      const dt = document.createElement('dt');
      dt.textContent = k;
      const dd = document.createElement('dd');
      const code = document.createElement('code');
      code.textContent = v;
      dd.append(code);
      if (copyable.has(k) && !/^resumable|made on/.test(v)) {
        const b = document.createElement('button');
        b.className = 'ghost';
        b.textContent = 'Copy';
        b.onclick = () => navigator.clipboard?.writeText(v).then(() => { b.textContent = 'Copied'; setTimeout(() => (b.textContent = 'Copy'), 1200); });
        dd.append(b);
      }
      return [dt, dd];
    }));
  }

  renderNotes() {
    const ul = this.q('#t-notes'), notes = this.state?.notes ?? [];
    ul.replaceChildren(...notes.slice().reverse().map((n) => {
      const li = document.createElement('li');
      const tag = document.createElement('b');
      tag.className = `tag ${n.tag}`;
      tag.textContent = TAG_NAMES[n.tag] ?? n.tag;
      li.append(tag, ` ${n.text}`);
      if (n.about) li.title = `While on: ${n.about}`;
      return li;
    }));
    this.q('#t-notes-empty').hidden = notes.length > 0;
  }

  renderSessions(list, current) {
    const ul = this.q('#t-sessions');
    if (!list.length) { ul.innerHTML = '<li class="muted">No saved sessions yet.</li>'; return; }
    ul.replaceChildren(...list.map((s) => {
      const li = document.createElement('li');
      const b = document.createElement('button');
      b.className = 'ghost session';
      b.disabled = s.id === current;
      const when = new Date(s.updated || s.started).toLocaleString([], { dateStyle: 'short', timeStyle: 'short' });
      b.innerHTML = '<span></span><small></small>';
      b.firstChild.textContent = s.title || 'Untitled';
      b.lastChild.textContent = `${when} · ${plural(s.turns, 'turn')} · ${plural(s.notes, 'note')}${s.id === current ? ' · open now' : ''}`;
      b.onclick = () => { this.send({ cmd: 'resume', id: s.id }); this.q('#t-sessions').hidden = true; };
      li.append(b);
      return li;
    }));
  }

  openDoc(m) {
    const name = DOC_NAMES[m.what] ?? m.what;
    this.docText = m.text || '';
    this.docFile = `${slug(m.title || 'session')}-${m.what}.md`;
    if (m.what === 'outline' || m.what === 'progress') this.docEmpty = m.what === 'outline' ? 'No outline yet: the teacher writes it from the material on the first question.' : 'No progress yet.';
    this.doc.querySelector('#doc-title').textContent = `${name}: ${m.title || 'this session'}`;
    this.doc.querySelector('#doc-path').textContent = m.path ?? '';
    if (m.what !== 'outline' && m.what !== 'progress') this.docEmpty = `No ${name.toLowerCase()} yet.`;
    this.renderDoc();
    this.doc.hidden = false;
  }

  /** The open document: rendered Markdown with typeset maths, or its source. */
  renderDoc() {
    const body = this.doc.querySelector('#doc-body');
    this.doc.querySelector('#doc-source').textContent = this.docSource ? 'Rendered' : 'Source';
    body.classList.toggle('source', !!this.docSource);
    if (!this.docText) { body.textContent = this.docEmpty; return; }
    if (this.docSource) { body.textContent = this.docText; return; }
    body.innerHTML = markdown(this.docText);
    typeset(body);
  }
}

function fill(select, values, current, label) {
  if (select.dataset.values !== values.join()) {
    select.replaceChildren(...values.map((v) => new Option(label(v), v)));
    select.dataset.values = values.join();
  }
  select.value = current;
}

const plural = (n, word) => `${n} ${word}${n === 1 ? '' : 's'}`;
const slug = (s) => s.toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/^-|-$/g, '').slice(0, 40) || 'session';
