// The Tutor panel: the running tutor's session, the notes it keeps while teaching,
// study notes, transcripts, earlier sessions, and its model and effort. Talks to the
// tutor (tools/tutor) through the server: POST /tutor out, {"op":"tutor"} events back.
import { loadMathJax } from './text.js';

const MODEL_NAMES = { 'claude-opus-5-5': 'Opus 5.5', 'claude-sonnet-5-5': 'Sonnet 5.5', 'claude-haiku-5-5': 'Haiku 5.5' };
const DOC_NAMES = { transcript: 'Transcript', notes: 'Notes', summary: 'Study notes' };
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
    if (on) this.hello();
  }

  /** Server connection changed. */
  connected(live) {
    this.btn.hidden = !live;
    if (!live) { this.state = null; this.render(); return; }
    this.hello();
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
      this.state = m;
      this.render();
    } else if (m.kind === 'note' && this.state) {
      this.state.notes.push(m.note);
      this.renderNotes();
      this.btn.classList.add('ping');
      setTimeout(() => this.btn.classList.remove('ping'), 1200);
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

  render() {
    const s = this.state, $ = this.q;
    this.btn.classList.toggle('off', !s);
    $('#t-off').hidden = !!s;
    $('#t-on').hidden = !s;
    if (!s) return;
    $('#t-via').textContent = `${s.via === 'api' ? 'Claude API' : 'Claude Code'} · ${MODEL_NAMES[s.model] ?? s.model}${s.busy ? ' · thinking…' : ''}`;
    $('#t-title').textContent = s.session.title || 'New session';
    $('#t-meta').textContent = s.session.title
      ? `${new Date(s.session.started).toLocaleString([], { dateStyle: 'medium', timeStyle: 'short' })} · ${plural(s.session.turns, 'turn')}`
      : 'Ask something to start it; it is saved as you go.';
    $('#t-path').textContent = s.session.dir ?? '';
    $('#t-path').hidden = !s.session.dir;
    fill($('#t-model'), s.models, s.model, (m) => MODEL_NAMES[m] ?? m);
    fill($('#t-effort'), s.efforts, s.effort, (e) => e);
    for (const what of ['transcript', 'notes', 'summary']) $(`#t-open-${what}`).disabled = !s.session.title;
    if (!this.waitingSummary) $('#t-summary').disabled = !s.session.title;
    this.renderNotes();
    if (!$('#t-sessions').hidden) this.send({ cmd: 'sessions' });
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
    this.doc.querySelector('#doc-title').textContent = `${name}: ${m.title || 'this session'}`;
    this.doc.querySelector('#doc-path').textContent = m.path ?? '';
    this.docEmpty = `No ${name.toLowerCase()} yet.`;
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
    const maths = body.querySelectorAll('.math');
    if (!maths.length) return;
    loadMathJax().then(() => {
      for (const el of maths) {
        // Just the SVG: MathJax's hidden MathML copy would show without its stylesheet.
        try { el.replaceChildren(window.MathJax.tex2svg(el.dataset.tex, { display: el.classList.contains('display') }).querySelector('svg')); } catch { /* left as source */ }
      }
    }).catch(() => {});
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

// ───────────── a small Markdown renderer (headings, lists, emphasis, code, maths) ─────────────

const esc = (t) => t.replace(/[&<>"]/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' })[c]);

function inline(text) {
  const keep = [];
  const put = (html) => `\u0000${keep.push(html) - 1}\u0000`;
  text = text
    .replace(/`([^`]+)`/g, (_, c) => put(`<code>${esc(c)}</code>`))
    .replace(/\$\$([^$]+)\$\$/g, (_, t) => put(`<span class="math display" data-tex="${esc(t)}">${esc(t)}</span>`))
    .replace(/(^|[^\\$])\$([^$\n]+?)\$/g, (_, pre, t) => pre + put(`<span class="math" data-tex="${esc(t)}">${esc(t)}</span>`));
  text = esc(text)
    .replace(/\*\*(.+?)\*\*/g, '<strong>$1</strong>')
    .replace(/(^|[\s(])[*_]([^*_\s][^*_]*?)[*_](?=[\s).,;:!?]|$)/g, '$1<em>$2</em>');
  return text.replace(/\u0000(\d+)\u0000/g, (_, i) => keep[i]);
}

export function markdown(src) {
  const out = [];
  const lines = src.replace(/\r/g, '').split('\n');
  let para = [], lists = []; // lists: stack of { tag, indent }
  const flushPara = () => { if (para.length) out.push(`<p>${inline(para.join(' '))}</p>`); para = []; };
  const closeLists = (indent = -1) => { while (lists.length && lists.at(-1).indent > indent) out.push(`</li></${lists.pop().tag}>`); };
  for (let i = 0; i < lines.length; i++) {
    const line = lines[i];
    const fence = /^\s*```\s*(\S*)/.exec(line);
    if (fence) {
      flushPara(); closeLists();
      const code = [];
      while (++i < lines.length && !/^\s*```\s*$/.test(lines[i])) code.push(lines[i]);
      out.push(`<pre class="code"${fence[1] ? ` data-lang="${esc(fence[1])}"` : ''}><code>${esc(code.join('\n'))}</code></pre>`);
      continue;
    }
    const h = /^(#{1,6})\s+(.*)$/.exec(line);
    if (h) { flushPara(); closeLists(); out.push(`<h${h[1].length}>${inline(h[2])}</h${h[1].length}>`); continue; }
    const li = /^(\s*)([-*+]|\d+[.)])\s+(.*)$/.exec(line);
    if (li) {
      flushPara();
      const indent = li[1].length, tag = /\d/.test(li[2]) ? 'ol' : 'ul';
      if (!lists.length || indent > lists.at(-1).indent) { out.push(`<${tag}><li>`); lists.push({ tag, indent }); }
      else { closeLists(indent); if (lists.length && lists.at(-1).indent === indent) out.push('</li><li>'); else { out.push(`<${tag}><li>`); lists.push({ tag, indent }); } }
      out.push(inline(li[3]));
      continue;
    }
    if (!line.trim()) { flushPara(); continue; }
    if (lists.length && /^\s+\S/.test(line)) { out.push(` ${inline(line.trim())}`); continue; } // continues a list item
    closeLists();
    para.push(line.trim());
  }
  flushPara(); closeLists();
  return out.join('\n');
}
