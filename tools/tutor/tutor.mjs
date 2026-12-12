#!/usr/bin/env node
// The tutor: connects Claude to a running `vcl serve`.
//
//   learner question (viewer Ask box, voice, or this terminal) ──POST /ask──▶ server
//   server ──{"op":"ask"}──▶ tutor ──▶ Claude (streaming) ──text deltas──▶ server (mixed mode)
//   server ──diagnostics──▶ tutor ──▶ one automatic repair turn for lines that failed
//   viewer's Tutor panel ◀──POST /tutor, {"op":"tutor"}──▶ tutor (sessions, notes, settings)
//
//   node tools/tutor/tutor.mjs [--server http://127.0.0.1:8080] [--model claude-opus-5-5]
//                              [--effort low|medium|high|xhigh|max] [--via api|claude]
//                              [--data DIR] [--resume ID|last] [--from-session CLAUDE_ID]
//                              [--read DIR]… [--course NAME [--title T] [--material PATH]…]
//
// --read: folders the teacher may read (read-only: Claude Code's Read, Grep and Glob,
// limited to them; nothing else on the machine, no editing, no shell). Repeatable.
//
// --course: sessions follow a course: DIR/courses/NAME/ holds course.json (its title and
// material: folders or files, which the teacher may read), outline.md (written by the
// teacher from the material on the first session) and progress.md (kept up to date as
// you go). A new course needs --material (and optionally --title).
//
// --from-session: start from an existing Claude Code session (an ID, or its first
// characters): the tutor works on a copy of it (the original is untouched), so the
// teacher knows what that conversation knew. Claude Code only.
//
// Two ways to reach Claude:
//   --via api     the Messages API; credentials from ANTHROPIC_API_KEY or an `ant auth login` profile
//   --via claude  your local Claude Code (`claude -p`, logged in with your Claude plan; no API key)
// The default is api when ANTHROPIC_API_KEY is set, else claude.
//
// Every conversation is a session, saved under DIR/sessions/<date>-<id>/ (DIR defaults to
// ~/.local/share/vcl/tutor): session.json, transcript.md (questions, answers and replies),
// notes.md (what the teacher noted while teaching: things to revisit, misconceptions, …)
// and summary.md (study notes written on request). Sessions can be resumed with their memory.
// Type a question at the prompt (or /help), or use the viewer's Ask box and Tutor panel.
import Anthropic from '@anthropic-ai/sdk';
import { spawn } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import { appendFileSync, existsSync, mkdirSync, readdirSync, readFileSync, rmSync, statSync, writeFileSync } from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import readline from 'node:readline';
import { fileURLToPath } from 'node:url';
import { fileTools } from './files.mjs';

const here = path.dirname(fileURLToPath(import.meta.url));
const argv = process.argv.slice(2);
const opt = (name, def) => { const i = argv.indexOf(name); return i >= 0 ? argv[i + 1] : def; };
const optAll = (name) => argv.flatMap((a, i) => (a === name && argv[i + 1] != null ? [argv[i + 1]] : []));
const expand = (p) => path.resolve(p.replace(/^~(?=$|\/)/, os.homedir()));
const SERVER = opt('--server', 'http://127.0.0.1:8080').replace(/\/$/, '');
const VIA = opt('--via', process.env.ANTHROPIC_API_KEY ? 'api' : 'claude');
const CLAUDE_BIN = opt('--claude-bin', process.env.VCL_CLAUDE_BIN || 'claude');
const DATA = path.resolve(opt('--data', path.join(process.env.XDG_DATA_HOME || path.join(os.homedir(), '.local/share'), 'vcl/tutor')));
const INTERACTIVE = process.stdin.isTTY && !argv.includes('--no-repl');
if (VIA !== 'api' && VIA !== 'claude') { console.error(`--via must be api or claude, not ${VIA}`); process.exit(2); }
const WS = SERVER.replace(/^http/, 'ws') + '/ws';
const settings = { model: opt('--model', 'claude-opus-5-5'), effort: opt('--effort', 'medium'), read: optAll('--read').map(expand) };
const MODELS = ['claude-opus-5-5', 'claude-sonnet-5-5', 'claude-haiku-5-5'];
const EFFORTS = ['low', 'medium', 'high', 'xhigh', 'max'];

const PERSONA = `You are a patient, friendly teacher. The learner sees you as a small robot standing beside a board in a shared 3D space (often in VR). Everything you write outside \`\`\`vcl fences is spoken aloud and shown as subtitles; everything inside fences is drawn on the board as it arrives.

How to teach here:
- Speak in plain sentences. No markdown, lists, headings, emoji, or LaTeX outside fences: subtitles show them literally. Put formulas on the board with \`tex\`.
- One or two short sentences, then show what you just said; alternate prose and fences. Use \`point\` and \`hl\` when you say "this" or "here".
- This is a conversation, not a lecture: cover one idea per reply, keep it brief, and when it helps, end by checking understanding or offering where to go next.
- Build on what is already on the board. \`clear\` when you change topic.
- A user message may begin with a [board] line listing the names currently on the board. Only those exist.
- An [assets] line lists files you can show with \`svg\` or \`model\` (use the paths as given).
- A [viewer] message lists VCL lines that failed. Reply with only a \`\`\`vcl fence that redoes them correctly, with no prose.

Keeping the learner's study notes:
- When you notice something worth coming back to, add a \`\`\`notes fence (anywhere in a reply, usually at the end) with one short line per item, each starting with a tag: \`revisit:\` (shaky or half-understood; say what to practise), \`misconception:\` (what they believed and what is true), \`next:\` (a topic they want or should meet next), \`solid:\` (clearly mastered). A notes fence is neither spoken nor drawn; it is saved to their notes for later review.
- Note what the learner's questions and answers reveal, not what you taught. Most replies need no note; a wrong or unsure answer usually does.
- A [library] line lists drawings kept from earlier sessions: they are already defined, so place one with \`use NAME x,y\` (size= and color= to adjust) instead of drawing it again.
- When you have drawn something worth reusing in later lessons (a sketch, a diagram), keep it: a \`\`\`keep fence with one line per drawing, \`NAME ID what it shows\` (NAME: a new plain name for the library; ID: its name on the board), e.g. \`flower f a five-petal flower with stem and leaf\`. Neither spoken nor drawn. Keep only what you would want again, not every drawing. Only drawings placed at one point can be kept (a sketch, svg, text, tex, node, code, table, nn, grid, block…); to keep loose shapes, draw them as one sketch.
- A [study notes] message asks for the full write-up of the session so far. Reply with Markdown only (headings, lists, $…$ maths are fine there): it is saved to a file, not spoken or drawn.

Reading the learner's files (only when a [files] line lists folders):
- You can read files in those folders with your file tools (read, search, list); nothing else on their computer, and you cannot change anything. When the learner mentions their own project, notes or code, or your course material, look it up rather than guessing.
- Search or list first, then read only the part you need. Before a long look, say in a few words what you are checking ("Let me open your parser."): the learner waits in silence while you read.
- Teach from what you found: put the few relevant lines on the board (a \`code\` block, with the file name in its label), not the whole file.

Courses (only when a [course] message is present):
- A [course] message gives the course: its material (which you can read), its outline and the learner's progress. Follow the outline in order, teach in the material's notation, use its examples and adapt its exercises into questions, and say where each idea is in the material (chapter, section, page) so the learner can read along.
- With no outline yet, first look through the material (tables of contents, chapter headings), then write one in an \`\`\`outline fence: Markdown, numbered units with their sections, each with where it is (file, pages), following the material's own structure. Neither spoken nor drawn; it replaces the outline file. Then begin, with a sentence on how the course will go.
- Keep the progress current: when the learner finishes a section, or you learn where they stand, write a \`\`\`progress fence with the whole progress (it replaces the old one), in short Markdown lines: **Where we are** (unit and section), **Done**, **Shaky** (what to revisit), **Next**.`;

const PRIMER = readFileSync(path.join(here, '../../docs/PRIMER.md'), 'utf8');
// How to teach so it is remembered (retrieval, spacing, prediction, …), after how to draw.
const DESIGN = readFileSync(path.join(here, '../../docs/LESSON-DESIGN.md'), 'utf8');
const SYSTEM = `${PERSONA}\n\n${PRIMER}\n\n${DESIGN}`;

const SUMMARY_PROMPT = `[study notes] Write the learner's study notes for this session so far, in Markdown, for them to read later. Sections:
## Covered: the key ideas and results, briefly, with formulas in $…$.
## Revisit: what to come back to, why, and one question to test it with.
## Misconceptions: what they believed, and what is true.
## Next: what to learn next, in order.
Draw on the notes you kept and the answers they gave. Leave out a section that would be empty.`;

const client = VIA === 'api' ? new Anthropic() : null;
const log = (...a) => console.error('[tutor]', ...a);

// ───────────── sessions ─────────────
// A session is a conversation with its files. Its directory is made on the first
// question, so starting (or restarting) the tutor leaves no empty sessions behind.

const SESSIONS = path.join(DATA, 'sessions');
/** Where this tutor runs, so a session can be found again later. */
/** A Claude Code session's transcript, by ID or ID prefix, in any project. */
function findClaudeSession(ref) {
  const root = path.join(os.homedir(), '.claude', 'projects');
  if (!ref || !existsSync(root)) return null;
  const hits = [];
  for (const proj of readdirSync(root)) {
    let files = [];
    try { files = readdirSync(path.join(root, proj)); } catch { continue; }
    for (const f of files) if (f.endsWith('.jsonl') && f.startsWith(ref)) hits.push({ id: f.slice(0, -6), file: path.join(root, proj, f), project: proj });
  }
  return hits.length === 1 ? hits[0] : hits.length > 1 ? { ambiguous: hits.length } : null;
}
const FROM = opt('--from-session', null);
const ORIGIN = { host: os.hostname(), user: os.userInfo().username, pid: process.pid, cwd: process.cwd(), server: SERVER, since: new Date().toISOString() };
let session = null;

function newSession(from = null, course = null) {
  const id = randomUUID();
  const now = new Date();
  const pad = (n) => String(n).padStart(2, '0');
  const stamp = `${now.getFullYear()}-${pad(now.getMonth() + 1)}-${pad(now.getDate())}-${pad(now.getHours())}${pad(now.getMinutes())}`;
  session = {
    id, title: '', started: now.toISOString(), updated: now.toISOString(), turns: 0, via: VIA,
    dir: path.join(SESSIONS, `${stamp}-${id.slice(0, 8)}`),
    started_claude: false, // a claude session with this id exists (to --resume, not --session-id)
    from, // a Claude Code session this one copies (its history), or null
    course, // the course it follows (DATA/courses/NAME), or null
    course_told: false, // the [course] brief went to Claude in this conversation
    notes: [], messages: [], // messages: the API conversation (api only)
    board: [], // the board's commands since its last clear (board.vcl), to rebuild it on resume
  };
  return session;
}

function sessionDirs() {
  if (!existsSync(SESSIONS)) return [];
  return readdirSync(SESSIONS).filter((d) => existsSync(path.join(SESSIONS, d, 'session.json'))).sort().reverse();
}

function loadSession(ref) {
  const dirs = sessionDirs();
  const d = ref === 'last' ? dirs[0] : dirs.find((x) => x.endsWith(ref.slice(0, 8)) || x === ref);
  if (!d) return null;
  const dir = path.join(SESSIONS, d);
  const meta = JSON.parse(readFileSync(path.join(dir, 'session.json'), 'utf8'));
  const read = (f, def) => { try { return JSON.parse(readFileSync(path.join(dir, f), 'utf8')); } catch { return def; } };
  let board = [];
  try { board = splitCommands(readFileSync(path.join(dir, 'board.vcl'), 'utf8')); } catch { /* none saved */ }
  return { ...meta, dir, notes: read('notes.json', []), messages: read('messages.json', []), board };
}

function listSessions() {
  return sessionDirs().slice(0, 50).map((d) => {
    try {
      const m = JSON.parse(readFileSync(path.join(SESSIONS, d, 'session.json'), 'utf8'));
      const has = (f) => existsSync(path.join(SESSIONS, d, f));
      return { id: m.id, title: m.title, started: m.started, updated: m.updated, turns: m.turns, via: m.via, notes: m.note_count ?? 0, summary: has('summary.md'), course: m.course ?? null, dir: path.join(SESSIONS, d) };
    } catch { return null; }
  }).filter(Boolean);
}

const file = (name) => path.join(session.dir, name);
function saveSession() {
  if (!session.title) return; // nothing asked yet
  mkdirSync(session.dir, { recursive: true });
  session.updated = new Date().toISOString();
  const { dir, notes, messages, board, ...meta } = session;
  writeFileSync(file('board.vcl'), board.length ? `# The board as it stood (rebuilt on resume)\n${board.join('\n')}\n` : '');
  writeFileSync(file('session.json'), JSON.stringify({ ...meta, note_count: notes.length, model: settings.model, effort: settings.effort, origin: { host: ORIGIN.host, user: ORIGIN.user, cwd: ORIGIN.cwd, server: ORIGIN.server } }, null, 2));
  writeFileSync(file('notes.json'), JSON.stringify(notes));
  if (VIA === 'api' || messages.length) writeFileSync(file('messages.json'), JSON.stringify(messages));
}

const hhmm = () => new Date().toTimeString().slice(0, 5);
function transcript(heading, body) {
  if (!session.title) return;
  mkdirSync(session.dir, { recursive: true });
  if (!existsSync(file('transcript.md'))) {
    appendFileSync(file('transcript.md'), `# ${session.title}\n\nStarted ${new Date(session.started).toLocaleString()} · session ${session.id}\n`);
  }
  appendFileSync(file('transcript.md'), `\n## ${hhmm()} · ${heading}\n\n${body.trim()}\n`);
}

const NOTE_TAGS = ['revisit', 'misconception', 'next', 'solid'];
function addNote(line, about) {
  let text = line.replace(/^\s*[-*]\s*/, '').trim();
  if (!text) return;
  const m = /^(\w+)\s*:\s*/.exec(text);
  const tag = m && NOTE_TAGS.includes(m[1].toLowerCase()) ? m[1].toLowerCase() : 'note';
  if (tag !== 'note') text = text.slice(m[0].length);
  const note = { tag, text, about, at: new Date().toISOString() };
  session.notes.push(note);
  mkdirSync(session.dir, { recursive: true });
  if (!existsSync(file('notes.md'))) appendFileSync(file('notes.md'), `# Notes: ${session.title}\n\n`);
  appendFileSync(file('notes.md'), `- **${tag}:** ${text}${about ? `  \n  _while on: ${about}_` : ''}\n`);
  tell({ kind: 'note', note });
  log(`note (${tag}): ${text}`);
}

// ───────────── the board, per session ─────────────
// What Claude drew (its ```vcl fences), minus speech, pointing and questions, from
// the last `clear` on (`board` and `def` lines always kept): replayed at once on resume.

/** VCL text → commands, each a line or a line with its <<TAG block. */
function splitCommands(text) {
  const out = [];
  const lines = text.split('\n');
  for (let i = 0; i < lines.length; i++) {
    const line = lines[i];
    if (!line.trim() || line.trim().startsWith('#')) continue;
    const open = /\s<<([A-Za-z_]\w*)\s*$/.exec(line);
    if (!open) { out.push(line); continue; }
    const block = [line];
    while (++i < lines.length) { block.push(lines[i]); if (lines[i].trim() === open[1]) break; }
    out.push(block.join('\n'));
  }
  return out;
}

/** A command's parts: name, op, position, the arguments after it, and its block. */
function parseCommand(cmd) {
  const [head, ...body] = cmd.split('\n');
  let t = head.trim().replace(/^&\s*/, '');
  let name = null;
  const m = /^([A-Za-z_]\w*)\s*:\s*/.exec(t);
  if (m && !/^\w+\s*:\s*$/.test(t)) { name = m[1]; t = t.slice(m[0].length); }
  const op = t.split(/\s/, 1)[0];
  const rest = t.slice(op.length).trim();
  const pos = rest.split(/\s/, 1)[0] ?? '';
  return { name, op, pos, after: rest.slice(pos.length).trim(), body: body.length ? body : null, head };
}

const NOT_KEPT = new Set(['say', 'point', 'wait', 'hl', 'par', 'end', 'quiz', 'pick', 'estimate', 'recall', 'match', 'order', 'fill']);

/** Add the drawing commands of a reply's ```vcl fences to the session's board. */
function recordBoard(text) {
  const fences = [];
  let inside = false;
  for (const line of text.split('\n')) {
    if (line.trim().startsWith('```')) { inside = !inside && line.trim() === '```vcl'; continue; }
    if (inside) fences.push(line);
  }
  for (const cmd of splitCommands(fences.join('\n'))) {
    const c = parseCommand(cmd);
    if (NOT_KEPT.has(c.op)) continue;
    if (c.op === 'clear') { session.board = session.board.filter((x) => ['board', 'def'].includes(parseCommand(x).op)); continue; }
    session.board.push(cmd);
  }
}

/** Put a session's board back, at once. */
async function restoreBoard() {
  const text = `clear\nboard\n${session.board.join('\n')}\n`;
  try { await fetch(`${SERVER}/vcl?instant=1`, { method: 'POST', body: text }); } catch (e) { log(`couldn't restore the board: ${e.message}`); }
}

// ───────────── the library: drawings kept for later sessions ─────────────
// DATA/library/NAME.vcl, each a `def`: loaded into the server (definitions outlive
// `clear`), listed to Claude as [library], placed with `use NAME x,y`.

const LIBRARY = path.join(DATA, 'library');
const KEEPABLE = new Set(['sketch', 'svg', 'text', 'tex', 'node', 'code', 'table', 'nn', 'grid', 'bits', 'block', 'img', 'model', 'wave', 'part']);

function libraryItems() {
  if (!existsSync(LIBRARY)) return [];
  return readdirSync(LIBRARY).filter((f) => f.endsWith('.vcl')).sort().map((f) => {
    const text = readFileSync(path.join(LIBRARY, f), 'utf8');
    const def = splitCommands(text).map(parseCommand).find((c) => c.op === 'def');
    if (!def) return null;
    const name = def.pos, op = def.after.split(/\s/, 1)[0];
    const about = /^#\s*(.*)$/m.exec(text)?.[1] ?? '';
    const src = def.body ? def.body.slice(0, -1).join('\n') : null;
    return { name, op, about, file: path.join(LIBRARY, f), text, src: op === 'sketch' || op === 'svg' ? src : null };
  }).filter(Boolean);
}

/** Load every kept drawing into the server, so `use NAME` works. */
async function loadLibrary() {
  const items = libraryItems();
  if (!items.length) return;
  try {
    const res = await fetch(`${SERVER}/vcl`, { method: 'POST', body: items.map((i) => i.text).join('\n') + '\n' });
    const report = await res.text();
    if (!/ 0 errors/.test(report)) log(`library: ${report.trim()}`);
  } catch (e) { log(`couldn't load the library: ${e.message}`); }
}

/** The drawings on the board that can be kept: named, of a kind that can be defined. */
function keepables() {
  const seen = new Map();
  for (const cmd of session.board) {
    const c = parseCommand(cmd);
    if (c.name && (KEEPABLE.has(c.op) || c.op === 'use')) seen.set(c.name, { id: c.name, op: c.op === 'use' ? `use ${c.pos}` : c.op });
  }
  return [...seen.values()];
}

/** Keep the board's drawing `id` as library drawing `name` (a def). */
function keep(id, name, about = '') {
  if (!/^[A-Za-z_]\w*$/.test(name ?? '')) return `"${name}" isn't a plain name (letters, digits, _)`;
  const cmd = [...session.board].reverse().find((x) => parseCommand(x).name === id);
  if (!cmd) return `nothing called ${id} is on the board`;
  let c = parseCommand(cmd);
  if (c.op === 'use') { // a copy of a definition: keep that definition, with this copy's changes
    const base = [...session.board, ...libraryItems().map((i) => i.text)].flatMap(splitCommands).map(parseCommand)
      .reverse().find((d) => d.op === 'def' && d.pos === c.pos);
    if (!base) return `${id} is a copy of ${c.pos}, whose definition I can't find`;
    const op = base.after.split(/\s/, 1)[0];
    c = { ...c, op, after: `${base.after.slice(op.length).trim()} ${c.after}`.trim(), body: base.body };
  }
  if (!KEEPABLE.has(c.op)) return `${id} is a ${c.op}, which can't be kept`;
  const after = c.after.replace(/\s*<<[A-Za-z_]\w*/, '').replace(/\s*label="[^"]*"/, '').trim();
  const text = `# ${about || `${c.op} kept from "${session.title}"`}\ndef ${name} ${c.op} ${after}${c.body ? ` <<END\n${c.body.slice(0, -1).join('\n')}\nEND` : ''}\n`;
  mkdirSync(LIBRARY, { recursive: true });
  writeFileSync(path.join(LIBRARY, `${name}.vcl`), text);
  log(`kept ${id} as ${name} (${path.join(LIBRARY, `${name}.vcl`)})`);
  loadLibrary();
  return null;
}

// ───────────── courses ─────────────
// DATA/courses/NAME/: course.json ({title, material: [paths], created}), outline.md and
// progress.md (both written by the teacher, in ```outline and ```progress fences).

const COURSES = path.join(DATA, 'courses');
const COURSE_NAME = /^[a-z0-9][a-z0-9-]{0,47}$/;
const readOr = (f, def = '') => { try { return readFileSync(f, 'utf8'); } catch { return def; } };

function loadCourse(name) {
  if (!name || !COURSE_NAME.test(name)) return null;
  const dir = path.join(COURSES, name);
  try {
    const c = JSON.parse(readFileSync(path.join(dir, 'course.json'), 'utf8'));
    return { ...c, name, dir, outline: readOr(path.join(dir, 'outline.md')), progress: readOr(path.join(dir, 'progress.md')) };
  } catch { return null; }
}

function listCourses() {
  if (!existsSync(COURSES)) return [];
  const all = sessionDirs().map((d) => { try { return JSON.parse(readFileSync(path.join(SESSIONS, d, 'session.json'), 'utf8')); } catch { return null; } }).filter(Boolean);
  return readdirSync(COURSES).sort().map(loadCourse).filter(Boolean).map((c) => {
    const mine = all.filter((x) => x.course === c.name);
    return { name: c.name, title: c.title, material: c.material, dir: c.dir, outline: !!c.outline.trim(), progress: c.progress, sessions: mine.length, updated: mine[0]?.updated ?? c.created };
  });
}

/** A new course. Returns an error message, or null. */
function createCourse({ name, title, material }) {
  if (!COURSE_NAME.test(name ?? '')) return `"${name}" isn't a course name (lowercase letters, digits and -)`;
  if (loadCourse(name)) return `there is already a course called ${name}`;
  const paths = (material ?? []).map((m) => String(m).trim()).filter(Boolean).map(expand);
  if (!paths.length) return 'a course needs its material: a folder (or file) of the book, notes or syllabus';
  const missing = paths.filter((m) => !existsSync(m));
  if (missing.length) return `not found: ${missing.join(', ')}`;
  mkdirSync(path.join(COURSES, name), { recursive: true });
  writeFileSync(path.join(COURSES, name, 'course.json'), JSON.stringify({ title: title?.trim() || name, material: paths, created: new Date().toISOString() }, null, 2));
  log(`new course ${name}: ${paths.join(', ')}`);
  return null;
}

/** Folders the teacher may read now: --read ones and the course's material. */
function readDirs() {
  const dirs = [...settings.read];
  const c = loadCourse(session?.course);
  for (const m of c?.material ?? []) {
    try { dirs.push(statSync(m).isDirectory() ? m : path.dirname(m)); } catch { /* gone */ }
  }
  return [...new Set(dirs)].filter((d) => existsSync(d));
}

/** The [course] message for a session's first turn (or after its memory was lost). */
function courseBrief(c) {
  const material = c.material.map((m) => `- ${m}`).join('\n');
  const outline = c.outline.trim()
    ? `Outline:\n${c.outline.trim()}`
    : 'Outline: none yet. Look through the material first and write one (an ```outline fence), then begin.';
  const progress = c.progress.trim() ? `Progress so far:\n${c.progress.trim()}` : 'Progress: this is the first session.';
  return `[course] "${c.title}"\nMaterial:\n${material}\n\n${outline}\n\n${progress}\n\nPick up where the progress says (unless the learner asks for something else), with a short recap question if it has been a while.`;
}

/** Save a course document the teacher wrote. */
function writeCourseDoc(what, lines) {
  const c = loadCourse(session.course);
  const text = lines.join('\n').replace(/^\n+|\s+$/g, '');
  if (!text) return;
  if (!c) { log(`a \`\`\`${what} fence, but this session has no course; ignored`); return; }
  writeFileSync(path.join(c.dir, `${what}.md`), `${text}\n`);
  log(`${what} of ${c.name} updated (${path.join(c.dir, `${what}.md`)})`);
  tell({ kind: 'course', what, name: c.name });
}

// ───────────── server links ─────────────

/** A WebSocket that reconnects forever and queues sends while down. */
function link(url, { onMessage = () => {}, onOpen = () => {} } = {}) {
  let ws = null, queue = [], delay = 500;
  const connect = () => {
    ws = new WebSocket(url);
    ws.onopen = () => { delay = 500; onOpen(); for (const m of queue) ws.send(m); queue = []; };
    ws.onmessage = (e) => {
      for (const line of String(e.data).split('\n')) if (line.trim()) {
        try { onMessage(JSON.parse(line)); } catch { /* not JSON */ }
      }
    };
    ws.onclose = () => { setTimeout(connect, delay); delay = Math.min(delay * 2, 8000); };
    ws.onerror = () => {};
  };
  connect();
  return { send: (m) => (ws?.readyState === WebSocket.OPEN ? ws.send(m) : queue.push(m)) };
}

async function post(route, body) {
  try { await fetch(SERVER + route, { method: 'POST', body }); } catch (e) { log(`POST ${route} failed: ${e.message}`); }
}

/** A message to the viewers' Tutor panels, in order (a later state must not overtake an earlier one). */
let telling = Promise.resolve();
function tell(msg) {
  const body = JSON.stringify({ from: 'tutor', ...msg });
  telling = telling.then(() => post('/tutor', body));
}

function state() {
  return {
    kind: 'state', via: VIA, model: settings.model, effort: settings.effort, models: MODELS, efforts: EFFORTS,
    busy, data: DATA, origin: ORIGIN,
    // Answers held back until the rest of their reply's questions are answered: how many are still open.
    waiting: held.length ? stillOpen(new Set(held.map((h) => h.reply))) : 0,
    // Claude Code: is the `claude` process for this session up (it starts on the first question)?
    claude: VIA === 'claude' ? { running: !!cc, pid: cc?.proc.pid ?? null, work: WORK, resume: session.started_claude ? `cd ${shq(WORK)} && claude --resume ${session.id}` : null } : null,
    session: { id: session.id, title: session.title, started: session.started, turns: session.turns, dir: session.title ? session.dir : null, from: session.from ?? null },
    notes: session.notes,
    course: (() => { const c = loadCourse(session.course); return c ? { name: c.name, title: c.title, material: c.material, outline: !!c.outline.trim(), progress: c.progress } : null; })(),
    read: readDirs(), // folders the teacher may read: these (--read, or added in the panel) and the course's material
    read_own: settings.read,
  };
}
const shq = (s) => (/^[\w./~-]+$/.test(s) ? s : `'${s.replace(/'/g, `'\\''`)}'`);

/** Files the teacher can show (the server's assets directory). */
async function assetFiles() {
  try { return (await (await fetch(SERVER + '/assets/index.json')).json()).files ?? []; } catch { return []; }
}

/** Names that exist on the board now (from the server's replay log). */
async function boardNames() {
  try {
    const { cmds } = await (await fetch(SERVER + '/scene')).json();
    const names = new Set();
    for (const c of cmds) {
      if (c.op === 'del') c.ids.forEach((id) => names.delete(id));
      else if (c.id && !c.id.startsWith('_')) names.add(c.id);
    }
    return [...names];
  } catch { return null; }
}

// Producer link: our text goes in here (mixed mode); diagnostics for our lines come back.
// The server numbers lines per connection, so we keep our own copy to quote them.
let lineNo = 0, partial = '', inFence = false, blockTag = null;
const sentLines = new Map();
let turnErrors = [];
const producer = link(`${WS}?listen=0&mode=mixed`, {
  // (Re)connected: the server may be new, so give it the library's definitions again.
  onOpen: () => { lineNo = 0; partial = ''; inFence = false; blockTag = null; sentLines.clear(); loadLibrary(); },
  onMessage: (m) => {
    if (m.op !== 'diag') return;
    const text = sentLines.get(m.line) ?? '';
    log(`${m.level}: ${m.msg}  ← ${text}`);
    if (m.level === 'error') turnErrors.push({ text, msg: m.msg });
  },
});

function emit(chunk) {
  producer.send(chunk);
  partial += chunk;
  let nl;
  while ((nl = partial.indexOf('\n')) >= 0) {
    const line = partial.slice(0, nl);
    partial = partial.slice(nl + 1);
    sentLines.set(++lineNo, line);
    if (sentLines.size > 2000) sentLines.delete(lineNo - 2000);
    // Mirror the server's parser: inside a <<TAG block nothing is a fence.
    if (blockTag) { if (line.trim() === blockTag) blockTag = null; continue; }
    // Questions we ask: their answers come back to us (and only theirs).
    const asked = inFence && /^\s*(?:&\s*)?(?:\w+:\s*)?(quiz|pick|estimate|recall|match|order|fill)\s+"((?:[^"\\]|\\.)*)"/.exec(line);
    if (asked) questions.set(asked[2].replace(/\\(.)/g, '$1'), { reply: replyNo, answered: false, alone: false });
    const open = inFence && /\s<<([A-Za-z_]\w*)\s*$/.exec(line);
    if (open) blockTag = open[1];
    else if (line.trim().startsWith('```')) inFence = !inFence;
  }
}

/** Finish the turn's text cleanly: flush the last line, close a dangling block and fence. */
function endText() {
  if (partial) emit('\n');
  if (blockTag) emit(`${blockTag}\n`);
  if (inFence) emit('```\n');
}

/** Splits a streamed reply: ```notes, ```keep, ```outline and ```progress fences go to
 *  `onFence(kind, line)` line by line, as written (neither spoken nor drawn), everything
 *  else to `out`. A line that might open one is held back until it is known not to. */
function replyFilter(out, onFence) {
  const KINDS = ['notes', 'keep', 'outline', 'progress'];
  let held = '', holding = false, inside = null, lineStart = true;
  const couldOpen = (str) => {
    const t = str.trimStart();
    return KINDS.some((k) => `\`\`\`${k}`.startsWith(t) || new RegExp(`^\`\`\`${k}[ \t\r]*$`).test(t));
  };
  const opens = (line) => KINDS.find((k) => line.trim() === `\`\`\`${k}`) ?? null;
  return {
    push(text) {
      for (const c of text) {
        if (inside) {
          if (c !== '\n') { held += c; continue; }
          const line = held.replace(/\r$/, ''); held = '';
          if (line.trim().startsWith('```')) { inside = null; lineStart = true; } else onFence(inside, line);
          continue;
        }
        if (holding) {
          held += c;
          if (c === '\n') {
            const k = opens(held);
            if (k) inside = k; else out(held);
            held = ''; holding = false; lineStart = true;
          } else if (!couldOpen(held)) { out(held); held = ''; holding = false; lineStart = false; }
          continue;
        }
        if (lineStart && (c === '`' || c === ' ')) { holding = true; held = c; continue; }
        out(c);
        lineStart = c === '\n';
      }
    },
    end() {
      if (inside && held.trim() && !held.trim().startsWith('```')) onFence(inside, held);
      else if (holding) out(held);
      held = ''; holding = false; inside = null; lineStart = true;
    },
  };
}

// Listener link: questions from any viewer (or from our own terminal via POST /ask),
// the learner's answers to the questions we asked, and the Tutor panel's requests.
link(WS, {
  onOpen: () => tell(state()),
  onMessage: (m) => {
    if (m.op === 'ask') learnerAsks(m.text);
    if (m.op === 'answer') answered(m);
    if (m.op === 'tutor' && m.from === 'viewer') panel(m);
  },
});

// Answers. Each question we asked counts once: answering it again (after rewinding, the
// question shows again) is the learner's own practice, not news for the teacher. The
// questions one reply asks are answered together: their answers wait until the last of
// them is in (and the reply has finished), then go as one turn. A question the learner
// leaves open doesn't hold the others forever: asking something sends what's waiting.
const questions = new Map(); // text → { reply, answered, alone }
let replyNo = 0, replying = false;
const held = []; // { reply, text }

function answered(m) {
  const q = questions.get(m.q);
  if (!q) return; // not ours (a lesson's own question, or one from before a restart)
  if (q.answered) { log(`"${m.q}" was answered already; not sent again`); return; }
  q.answered = true;
  held.push({ reply: q.alone ? -1 : q.reply, text: describeAnswer(m) });
  flushAnswers();
}

/** Questions from these replies still waiting for an answer. */
function stillOpen(replies) {
  return [...questions.values()].filter((q) => !q.answered && !q.alone && replies.has(q.reply)).length;
}

function flushAnswers() {
  if (!held.length) return;
  const replies = new Set(held.map((h) => h.reply));
  if ((replying && replies.has(replyNo)) || stillOpen(replies)) { tell(state()); return; }
  const texts = held.splice(0).map((h) => h.text);
  // Not taken up yet (the teacher is busy)? Then these join the answers already queued.
  const queued = queue.find((i) => i.kind === 'answer');
  if (queued) queued.answers.push(...texts); else enqueue({ kind: 'answer', answers: texts });
  tell(state());
}

function learnerAsks(text) {
  // They moved on: what they've answered goes with the question; what they haven't won't hold anything up.
  for (const q of questions.values()) if (!q.answered) q.alone = true;
  enqueue({ kind: 'ask', text, answers: held.splice(0).map((h) => h.text) });
}

/** An answer event as a sentence (for the transcript, and the model). */
function describeAnswer(a) {
  const pick = (ns, names) => (ns ?? []).map((n) => `"${names?.[n - 1] ?? n}"`).join(' and ');
  let what;
  if (a.skipped) what = 'skipped it';
  else if (a.kind === 'quiz') what = `chose ${pick(a.given, a.options)} (${a.correct ? 'right' : `wrong; right: ${pick(a.answer, a.options)}`})`;
  else if (a.kind === 'pick') what = `pointed at ${pick(a.given, a.ids)} (${a.correct ? 'right' : `wrong; right: ${pick(a.answer, a.ids)}`})`;
  else if (a.kind === 'estimate') what = `said ${a.given}${a.unit ? ` ${a.unit}` : ''} (${a.correct ? 'close enough' : 'off'}; the answer is ${a.answer})`;
  else if (a.kind === 'match') {
    const rights = [...a.pairs.map((p) => p[1]), ...(a.extra ?? [])];
    const wrong = a.pairs.map((p, i) => [p, a.given[i]]).filter(([, g], i) => g !== i + 1)
      .map(([p, g]) => `"${p[0]}" with "${rights[g - 1]}" (right: "${p[1]}")`);
    what = wrong.length ? `matched ${wrong.join(', ')}; the other ${a.pairs.length - wrong.length} of ${a.pairs.length} pairs were right` : 'matched every pair right';
  } else if (a.kind === 'order') {
    const seq = (ns) => ns.map((n) => `"${a.items[n - 1]}"`).join(' → ');
    what = a.correct ? `put the steps in the right order` : `put the steps as ${seq(a.given)} (right: ${seq(a.items.map((_, i) => i + 1))})`;
  } else if (a.kind === 'fill') {
    const filled = (pick) => a.parts.map((p, i) => p + (i < a.blanks.length ? `[${a.blanks[i][pick(i) - 1]}]` : '')).join('');
    what = a.correct ? `filled every blank right: "${filled(() => 1)}"` : `wrote "${filled((i) => a.given[i])}" (right: "${filled(() => 1)}")`;
  }
  else what = a.correct ? 'says they knew it' : "says they didn't know it";
  const notes = [
    a.predict ? 'it was a prediction before teaching (a wrong guess is fine)' : '',
    a.confidence ? `they said they were ${{ guess: 'guessing', fairly: 'fairly sure', sure: 'sure' }[a.confidence]}` : '',
    a.from ? `it reviewed lesson ${a.from}` : '',
  ].filter(Boolean).join('; ');
  const why = a.reason && !a.skipped ? ` Their reasoning, in their words: "${a.reason.replace(/\s+/g, ' ').trim()}"` : '';
  return `To your ${a.kind} "${a.q}", the learner ${what}${notes ? ` (${notes})` : ''}.${why}`;
}

// ───────────── the Tutor panel (and terminal commands) ─────────────

function panel(m) {
  switch (m.cmd) {
    case 'hello': tell(state()); break;
    case 'sessions': tell({ kind: 'sessions', list: listSessions(), current: session.id }); break;
    case 'get': sendDoc(m.what, m.id); break;
    case 'review': tell({ kind: 'review', notes: reviewNotes() }); break;
    case 'courses': tell({ kind: 'courses', list: listCourses(), current: session.course ?? null }); break;
    case 'newcourse': { // {name, title, material: [paths], start}
      const err = createCourse(m);
      if (err) { tell({ kind: 'error', text: `Couldn't make the course: ${err}.` }); break; }
      tell({ kind: 'courses', list: listCourses(), current: session.course ?? null });
      if (m.start) enqueue({ kind: 'control', run: () => startNew(null, m.name) });
      break;
    }
    case 'read': // {dirs}: the folders the teacher may read (besides a course's material)
      enqueue({ kind: 'control', run: () => setReadDirs(m.dirs) });
      break;
    case 'library': tell({ kind: 'library', items: libraryItems().map(({ text, ...i }) => i), keepable: keepables() }); break;
    case 'keep': {
      const err = keep(m.id, m.name, m.about ?? '');
      tell(err ? { kind: 'error', text: `Couldn't keep it: ${err}.` } : { kind: 'kept', name: m.name, id: m.id });
      tell({ kind: 'library', items: libraryItems().map(({ text, ...i }) => i), keepable: keepables() });
      break;
    }
    case 'unkeep': {
      const item = libraryItems().find((i) => i.name === m.name);
      if (item) { rmSync(item.file); log(`removed ${m.name} from the library`); }
      tell({ kind: 'library', items: libraryItems().map(({ text, ...i }) => i), keepable: keepables() });
      break;
    }
    case 'new': { // {course}: a course to follow (null for none; left out: the current one)
      if (m.course && !loadCourse(m.course)) { tell({ kind: 'error', text: `No course ${m.course}.` }); break; }
      enqueue({ kind: 'control', run: () => startNew(null, m.course) });
      break;
    }
    case 'fork': { // a new session copying a Claude Code session
      const found = VIA === 'claude' ? findClaudeSession(m.from) : null;
      if (!found?.id) { tell({ kind: 'error', text: VIA !== 'claude' ? 'Starting from a Claude Code session needs --via claude.' : found?.ambiguous ? `${m.from} matches ${found.ambiguous} sessions; give more of its ID.` : `No Claude Code session ${m.from}.` }); break; }
      enqueue({ kind: 'control', run: () => startNew(found.id) });
      break;
    }
    case 'resume': enqueue({ kind: 'control', run: () => resume(m.id) }); break;
    case 'summary': enqueue({ kind: 'summary' }); break;
    case 'set': enqueue({ kind: 'control', run: () => applySettings(m) }); break;
    default: log(`unknown panel request: ${JSON.stringify(m.cmd)}`);
  }
}

/** A session's document (this session's, or an earlier one's by id). */
function sendDoc(what, id) {
  if (what === 'outline' || what === 'progress') { // a course's: by name (id), or this session's course
    const c = loadCourse(id ?? session.course);
    if (!c) { tell({ kind: 'error', text: id ? `no course ${id}` : 'This session follows no course.' }); return; }
    tell({ kind: 'doc', what, id: c.name, title: c.title, path: path.join(c.dir, `${what}.md`), text: c[what] });
    return;
  }
  const name = { transcript: 'transcript.md', notes: 'notes.md', summary: 'summary.md' }[what];
  if (!name) return;
  const s = id && id !== session.id ? loadSession(id) : session;
  if (!s) { tell({ kind: 'error', text: `no session ${id}` }); return; }
  const where = path.join(s.dir, name);
  let text = '';
  try { text = readFileSync(where, 'utf8'); } catch { /* not written yet */ }
  tell({ kind: 'doc', what, id: s.id, title: s.title, path: s.title ? where : null, text });
}

/** Everything noted to come back to, across sessions, newest first. */
function reviewNotes() {
  const out = [];
  for (const d of sessionDirs().slice(0, 100)) {
    const dir = path.join(SESSIONS, d);
    let meta, notes;
    try { meta = JSON.parse(readFileSync(path.join(dir, 'session.json'), 'utf8')); notes = JSON.parse(readFileSync(path.join(dir, 'notes.json'), 'utf8')); } catch { continue; }
    for (const n of notes) out.push({ ...n, session: meta.id, title: meta.title });
  }
  // The current session's notes may not be saved yet.
  if (session.title && !out.some((n) => n.session === session.id)) for (const n of session.notes) out.push({ ...n, session: session.id, title: session.title });
  return out.sort((a, b) => (b.at ?? '').localeCompare(a.at ?? ''));
}

function startNew(from = null, course = undefined) {
  stopClaude();
  newSession(from, course === undefined ? session?.course ?? null : course);
  const c = loadCourse(session.course);
  log(`new session${from ? `, from Claude Code session ${from}` : ''}${c ? `, in the course "${c.title}"` : ''}`);
  post('/vcl', 'clear\nboard\n'); // a fresh board for a fresh conversation
  tell(state());
}

function resume(ref) {
  const s = loadSession(ref);
  if (!s) { tell({ kind: 'error', text: `no session ${ref}` }); log(`no session ${ref}`); return; }
  stopClaude();
  if (s.via !== VIA) log(`note: session ${s.id.slice(0, 8)} was held ${s.via === 'api' ? 'through the API' : 'in Claude Code'}; resuming it ${VIA === 'api' ? 'through the API' : 'in Claude Code'} starts its memory afresh (its files continue)`);
  if (s.via !== VIA) { s.started_claude = false; s.messages = []; s.via = VIA; s.course_told = false; }
  session = s;
  log(`resumed "${s.title}" (${s.turns} turns, ${s.notes.length} notes, ${s.board.length} board commands)`);
  restoreBoard();
  tell(state());
}

function setReadDirs(dirs) {
  const next = [...new Set((Array.isArray(dirs) ? dirs : []).map((d) => String(d).trim()).filter(Boolean).map(expand))];
  const missing = next.filter((d) => !existsSync(d));
  if (missing.length) tell({ kind: 'error', text: `Not found (left out): ${missing.join(', ')}` });
  const ok = next.filter((d) => existsSync(d));
  if (ok.join('\n') !== settings.read.join('\n')) {
    settings.read = ok;
    stopClaude(); // the next turn restarts it with these folders, resuming the conversation
    log(ok.length ? `may read: ${ok.join(', ')}` : 'reads no files');
  }
  tell(state());
}

function applySettings(m) {
  const changed = [];
  if (m.model && MODELS.includes(m.model) && m.model !== settings.model) { settings.model = m.model; changed.push(`model ${m.model}`); }
  if (m.effort && EFFORTS.includes(m.effort) && m.effort !== settings.effort) { settings.effort = m.effort; changed.push(`effort ${m.effort}`); }
  if (changed.length) {
    stopClaude(); // the next turn restarts it with the new settings, resuming the conversation
    log(changed.join(', '));
    saveSession();
  }
  tell(state());
}

// ───────────── turns ─────────────

const queue = [];
let busy = false;
function enqueue(item) {
  queue.push(item);
  if (!busy) pump();
}
async function pump() {
  busy = true;
  tell(state());
  while (queue.length) {
    const item = queue.shift();
    try {
      if (item.kind === 'control') { item.run(); continue; }
      if (item.kind === 'summary') { await summarize(); continue; }
      const q = item.text ?? '', answers = item.answers ?? [];
      if (INTERACTIVE) for (const a of answers) process.stdout.write(`\n\x1b[2manswer:\x1b[0m ${a}\n`);
      if (INTERACTIVE && item.kind === 'ask') process.stdout.write(`\n\x1b[2mlearner:\x1b[0m ${q}\n`);
      if (!session.title) session.title = item.kind === 'ask' ? (q.length > 70 ? `${q.slice(0, 67)}…` : q) : 'Untitled';
      if (answers.length) transcript(answers.length > 1 ? 'Your answers' : 'Your answer', answers.map((a) => `_${a}_`).join('\n\n'));
      if (item.kind === 'ask') transcript('You', q);
      const content = [];
      const names = await boardNames();
      if (names) content.push({ type: 'text', text: `[board] ${names.length ? names.join(', ') : '(empty)'}` });
      const files = await assetFiles();
      if (files.length) content.push({ type: 'text', text: `[assets] ${files.map((f) => `assets/${f}`).join(', ')}` });
      const dirs = readDirs();
      if (dirs.length) content.push({ type: 'text', text: `[files] You can read: ${dirs.join(', ')}` });
      const course = loadCourse(session.course);
      if (course && !session.course_told) { content.push({ type: 'text', text: courseBrief(course) }); session.course_told = true; }
      const lib = libraryItems();
      if (lib.length) content.push({ type: 'text', text: `[library] ${lib.map((i) => `${i.name} (${i.op}${i.about ? `: ${i.about}` : ''})`).join(', ')}` });
      if (session.from && session.turns === 0 && item.kind === 'ask')
        content.push({ type: 'text', text: '[tutor] This conversation continues an earlier Claude Code session. From here on you are the teacher at the board, as your instructions describe: no tools, speech and ```vcl fences. Draw on what we discussed before when it helps.' });
      if (answers.length) {
        const all = answers.join('\n');
        const howTo = answers.length > 1
          ? `React to these ${answers.length} answers together, in a few sentences: confirm what's right, clear up what isn't (draw if it helps), then go on.`
          : 'React in a sentence or two: confirm, or clear up the misunderstanding (draw if it helps), then go on.';
        const reasoning = /Their reasoning/.test(all) ? ' Respond to their reasoning itself: say what in it is sound, and name the step where it goes wrong, if it does.' : '';
        const then = item.kind === 'ask' ? ' Then they asked the question below: answer it.' : '';
        content.push({ type: 'text', text: `[answer] ${all}\n${howTo}${reasoning}${then}` });
      }
      if (item.kind === 'ask') content.push({ type: 'text', text: q });
      const about = item.kind === 'ask' ? q : session.title;
      replyNo++;
      replying = true;
      looked = [];
      const { text, errors } = await turn(content, { about });
      if (looked.length) transcript('Tutor looked at', looked.map((l) => `- ${l}`).join('\n'));
      if (text.trim()) transcript('Tutor', text);
      if (errors.length) {
        log(`repairing ${errors.length} line(s)`);
        const list = errors.map((e) => `${e.text}\n  → ${e.msg}`).join('\n');
        const fix = await turn(`[viewer] These lines failed and were skipped:\n${list}\nReply with only a \`\`\`vcl fence that redoes them correctly.`, { about });
        if (fix.text.trim()) transcript('Tutor (redrawn)', fix.text);
      }
      session.turns++;
      saveSession();
    } catch (e) {
      log(`error: ${e.stack ?? e.message}`);
    }
    if (replying) { replying = false; flushAnswers(); } // answers that waited for this reply to end
  }
  busy = false;
  tell(state());
  if (INTERACTIVE) rl?.prompt();
}

async function summarize() {
  if (!session.title) { tell({ kind: 'error', text: 'Nothing to summarize yet: ask something first.' }); return; }
  log('writing study notes…');
  const { text } = await turn(SUMMARY_PROMPT, { silent: true });
  if (!text.trim()) { tell({ kind: 'error', text: "Couldn't write the study notes; try again." }); return; }
  mkdirSync(session.dir, { recursive: true });
  // Claude's own top heading, if it wrote one, names the notes better than the first question.
  let body = text.trim(), heading = `Study notes: ${session.title}`;
  const h1 = /^# +(.+)\n+/.exec(body);
  if (h1) { heading = h1[1].trim(); body = body.slice(h1[0].length); }
  const turns = `${session.turns} ${session.turns === 1 ? 'turn' : 'turns'}`;
  writeFileSync(file('summary.md'), `# ${heading}\n\n_${new Date().toLocaleString()} · after ${turns} · session ${session.id}_\n\n${body}\n`);
  saveSession();
  log(`study notes saved: ${file('summary.md')}`);
  sendDoc('summary');
}

/** One exchange. Spoken/drawn text streams to the server (unless `silent`); notes
 *  fences go to the notes. Returns the reply's visible text and the failed lines. */
async function turn(userContent, { silent = false, about = '' } = {}) {
  turnErrors = [];
  await post('/status', 'thinking');
  let text = '';
  const keeps = []; // ```keep lines: "NAME ID [what it is]"
  const docs = { outline: null, progress: null }; // ```outline / ```progress: the whole document
  const filter = replyFilter((s) => { text += s; emit(s); if (INTERACTIVE) process.stdout.write(s); }, (kind, line) => {
    if (kind === 'notes') { if (line.trim()) addNote(line.trim(), about); } else if (kind === 'keep') { if (line.trim()) keeps.push(line.trim()); } else (docs[kind] ??= []).push(line);
  });
  const onText = silent ? (s) => { text += s; } : (s) => filter.push(s);
  const ok = await (VIA === 'api' ? apiTurn : claudeTurn)(userContent, onText, onTool);
  if (!silent) { filter.end(); endText(); }
  if (!silent && ok) recordBoard(text);
  for (const what of ['outline', 'progress']) if (docs[what]) writeCourseDoc(what, docs[what]);
  for (const k of keeps) {
    const [name, id, ...about] = k.replace(/^[-*]\s*/, '').split(/\s+/);
    const err = keep(id, name, about.join(' '));
    if (err) log(`keep ${k}: ${err}`); else tell({ kind: 'kept', name, id });
  }
  if (!ok && !silent) emit("Sorry, I lost my train of thought. Could you ask that again?\n");
  await new Promise((r) => setTimeout(r, 250)); // let the last diagnostics arrive
  await post('/status', 'idle');
  return { text, errors: silent ? [] : turnErrors };
}

/** The teacher looked at a file: say so (log, Tutor panel, transcript). */
let looked = [];
function onTool(name, input = {}) {
  const what = describeTool(name, input);
  looked.push(what);
  log(what);
  tell({ kind: 'reading', text: what });
}
function describeTool(name, i) {
  const home = os.homedir();
  const p = (f) => (f ? (f.startsWith(home) ? `~${f.slice(home.length)}` : f) : '');
  const where = i.path ?? i.dir;
  if (/read/i.test(name)) return `read ${p(i.file_path ?? i.path)}${i.pages ? ` (pages ${i.pages})` : i.offset ? ` (from line ${i.offset})` : ''}`;
  if (/grep|search/i.test(name)) return `searched for "${i.pattern}"${where ? ` in ${p(where)}` : ''}`;
  if (/glob|list/i.test(name)) return `listed ${i.pattern ?? ''}${where ? ` in ${p(where)}` : ''}`;
  return name;
}

// ───────────── via the API ─────────────

/** Assistant content as it may be sent back: after a mid-output fallback, drop the
 *  declined attempt's non-text blocks that precede the last fallback marker. */
function echoable(content) {
  const last = content.findLastIndex((b) => b.type === 'fallback');
  if (last < 0) return content;
  return content.filter((b, i) => i > last || b.type === 'text');
}

const files = fileTools(readDirs);

async function apiTurn(userContent, onText, onTool = () => {}) {
  const messages = session.messages; // append-only conversation history
  const mark = messages.length;
  messages.push({ role: 'user', content: userContent });
  try {
    let msg, last = '\n';
    // Round trips while the teacher reads files (read-only tools over the allowed folders).
    for (let rounds = 0; ; rounds++) {
      const tools = readDirs().length && rounds < 25 ? files.definitions : undefined;
      const stream = client.beta.messages.stream({
        model: settings.model,
        max_tokens: 32000,
        betas: ['server-side-fallback-2026-07-01'],
        fallbacks: 'default', // on a safety-classifier decline, retry on Anthropic's recommended model
        cache_control: { type: 'ephemeral' },
        system: SYSTEM,
        output_config: { effort: settings.effort },
        ...(tools ? { tools } : {}),
        messages,
      });
      if (last !== '\n') { onText('\n'); last = '\n'; } // the reply's parts around a file read stay apart
      stream.on('text', (t) => { if (t) { onText(t); last = t.at(-1); } });
      msg = await stream.finalMessage();
      if (msg.content.length) messages.push({ role: 'assistant', content: echoable(msg.content) });
      if (msg.stop_reason !== 'tool_use') break;
      const results = msg.content.filter((b) => b.type === 'tool_use').map((b) => {
        onTool(b.name, b.input);
        const r = files.run(b.name, b.input);
        return { type: 'tool_result', tool_use_id: b.id, content: r.content, is_error: r.is_error };
      });
      messages.push({ role: 'user', content: results });
    }
    // (An empty refusal leaves the user turn unanswered; the next one merges with it.)
    if (msg.stop_reason === 'refusal') {
      log(`declined (${msg.stop_details?.category ?? 'no category'})`);
      onText("I'm sorry, I can't help with that one. Could we try a different question?\n");
    } else if (msg.stop_reason === 'max_tokens') {
      log('reply hit max_tokens and was cut off');
    }
    const u = msg.usage;
    log(`${msg.model}: ${u.input_tokens} in (+${u.cache_read_input_tokens ?? 0} cached), ${u.output_tokens} out`);
    return true;
  } catch (err) {
    if (err instanceof Anthropic.AuthenticationError) {
      log('no valid API credentials: run `ant auth login` or set ANTHROPIC_API_KEY (or use --via claude)');
    } else if (err instanceof Anthropic.RateLimitError) {
      log('rate limited; try again shortly');
    } else if (err instanceof Anthropic.APIError) {
      log(`API error ${err.status}: ${err.message}`);
    } else {
      log(`error: ${err.message}`);
    }
    messages.length = mark; // nothing was answered; keep the history valid for the next turn
    return false;
  }
}

// ───────────── via Claude Code ─────────────
// One long-lived `claude -p` process holds the conversation: each turn is a user
// message on its stdin (stream-json), its reply streams back as text deltas, and a
// `result` event ends the turn. No settings, hooks, MCP servers or skills, and no tools
// but reading the folders allowed (--read, a course's material): it only teaches. It runs in DIR/work (no CLAUDE.md there), and each session is a
// Claude Code session with the same id: `claude --resume ID` from DIR/work opens it.

const WORK = path.join(DATA, 'work');
let cc = null; // { proc, onEvent, stderr }
if (VIA === 'claude') {
  mkdirSync(WORK, { recursive: true });
  writeFileSync(path.join(WORK, 'system.md'), SYSTEM);
  process.on('exit', () => cc?.proc.kill());
  for (const sig of ['SIGINT', 'SIGTERM']) process.on(sig, () => process.exit(0));
}

function stopClaude() {
  if (!cc) return;
  const p = cc;
  cc = null;
  p.onEvent = () => {};
  p.proc.kill();
}

function claudeProcess() {
  if (cc) return cc;
  const args = ['-p', '--input-format', 'stream-json', '--output-format', 'stream-json',
    '--include-partial-messages', '--verbose', '--setting-sources', '',
    // Read-only file tools, and only for the folders allowed (Claude Code refuses the rest).
    ...(readDirs().length ? ['--tools', 'Read,Grep,Glob', ...readDirs().flatMap((d) => ['--add-dir', d])] : ['--tools', '']),
    '--strict-mcp-config', '--disable-slash-commands',
    '--model', settings.model, '--effort', settings.effort, '--system-prompt-file', path.join(WORK, 'system.md'),
    ...(session.started_claude ? ['--resume', session.id]
      : session.from ? ['--resume', session.from, '--fork-session', '--session-id', session.id] // a copy: the original is untouched
        : ['--session-id', session.id]),
    // A copied session would keep its own recorded system prompt; this one teaches.
    ...(session.from ? ['--system-prompt-snapshot', 'off'] : [])];
  const proc = spawn(CLAUDE_BIN, args, { cwd: WORK, stdio: ['pipe', 'pipe', 'pipe'] });
  const me = { proc, onEvent: () => {}, stderr: '' };
  let buf = '';
  proc.stdout.on('data', (d) => {
    buf += d;
    let nl;
    while ((nl = buf.indexOf('\n')) >= 0) {
      const line = buf.slice(0, nl); buf = buf.slice(nl + 1);
      if (!line.trim()) continue;
      let ev; try { ev = JSON.parse(line); } catch { continue; }
      me.onEvent(ev);
    }
  });
  proc.stderr.on('data', (d) => { me.stderr = (me.stderr + d).slice(-2000); });
  proc.stdin.on('error', () => {});
  proc.on('error', (e) => { log(`couldn't start ${CLAUDE_BIN}: ${e.message}`); });
  proc.on('close', (code) => {
    if (cc !== me) return; // stopped on purpose
    cc = null;
    tell(state());
    log(`claude exited (${code})${me.stderr.trim() ? `: ${me.stderr.trim()}` : ''}`);
    me.onEvent({ type: 'closed' });
  });
  log(`Claude Code: ${session.started_claude ? 'resuming' : session.from ? `copying ${session.from} as` : 'new'} session ${session.id} (${settings.model}, effort ${settings.effort})`);
  cc = me;
  setTimeout(() => tell(state()), 0);
  return me;
}

async function claudeTurn(userContent, onText, onTool = () => {}) {
  const content = typeof userContent === 'string' ? [{ type: 'text', text: userContent }] : userContent;
  const p = claudeProcess();
  let last = '\n'; // the last character streamed: a reply in several messages (around file reads) is kept apart by lines
  const done = new Promise((resolve) => {
    p.onEvent = (ev) => {
      if (ev.type === 'stream_event' && ev.event?.type === 'content_block_delta' && ev.event.delta?.type === 'text_delta') {
        const t = ev.event.delta.text;
        if (t) { onText(t); last = t.at(-1); }
      } else if (ev.type === 'stream_event' && ev.event?.type === 'message_start' && last !== '\n') { onText('\n'); last = '\n'; }
      else if (ev.type === 'assistant') for (const b of ev.message?.content ?? []) { if (b.type === 'tool_use') onTool(b.name, b.input); }
      else if (ev.type === 'result') resolve(ev);
      else if (ev.type === 'closed') resolve(null);
    };
  });
  p.proc.stdin.write(JSON.stringify({ type: 'user', message: { role: 'user', content } }) + '\n');
  const res = await done;
  p.onEvent = () => {};
  if (!res || res.is_error) {
    log(`turn failed: ${res ? (res.result ?? res.subtype) : 'claude exited'}`);
    return false;
  }
  session.started_claude = true;
  const u = res.usage ?? {};
  log(`claude code: ${u.input_tokens ?? 0} in (+${u.cache_read_input_tokens ?? 0} cached), ${u.output_tokens ?? 0} out, ${((res.duration_ms ?? 0) / 1000).toFixed(1)} s`);
  if (res.stop_reason === 'refusal') log('declined');
  if (res.stop_reason === 'max_tokens') log('reply hit max_tokens and was cut off');
  return true;
}

// ───────────── start ─────────────

const ref = opt('--resume', null);
let fromId = null;
if (FROM) {
  if (VIA !== 'claude') { console.error('--from-session needs --via claude (a Claude Code session)'); process.exit(2); }
  const found = findClaudeSession(FROM);
  if (!found?.id) { console.error(found?.ambiguous ? `--from-session ${FROM}: matches ${found.ambiguous} sessions; give more of its ID` : `--from-session ${FROM}: no such Claude Code session (in ~/.claude/projects)`); process.exit(2); }
  fromId = found.id;
  if (ref) log('--from-session given: starting a new session from it (not resuming)');
}
const COURSE = opt('--course', null);
if (COURSE && !loadCourse(COURSE)) {
  const err = createCourse({ name: COURSE, title: opt('--title', ''), material: optAll('--material') });
  if (err) { console.error(`--course ${COURSE}: ${err}`); process.exit(2); }
}
for (const d of settings.read) if (!existsSync(d)) log(`--read ${d}: not found; left out`);
settings.read = settings.read.filter((d) => existsSync(d));
newSession(fromId, COURSE);
if (ref && !fromId) {
  const s = loadSession(ref);
  if (s) { session = s; if (s.via !== VIA) { s.started_claude = false; s.messages = []; s.via = VIA; s.course_told = false; } log(`resumed "${s.title}"`); setTimeout(restoreBoard, 500); }
  else log(`no session ${ref}; starting a new one`);
}
log(`${settings.model} (effort ${settings.effort}) via ${VIA === 'api' ? 'the API' : 'Claude Code'}, server ${SERVER}; sessions in ${SESSIONS}`);
if (session.course) log(`course: ${loadCourse(session.course)?.title} (${path.join(COURSES, session.course)})`);
if (readDirs().length) log(`may read: ${readDirs().join(', ')}`);
if (VIA === 'claude') claudeProcess(); // start now: the first reply comes sooner

let rl = null;
const HELP = `/new  start a new session        /sessions  list saved sessions      /resume N|ID|last
/notes  write study notes (summary.md)   /files  where this session's files are
/model NAME   /effort low|medium|high|xhigh|max
/courses  list courses   /course NAME|none  a new session in that course (or none)
anything else is a question`;
if (INTERACTIVE) {
  rl = readline.createInterface({ input: process.stdin, output: process.stdout, prompt: '\nask> ' });
  rl.prompt();
  rl.on('line', (line) => {
    const q = line.trim();
    const [cmd, arg] = q.split(/\s+/, 2);
    if (!q) return rl.prompt();
    if (!cmd.startsWith('/')) return post('/ask', q);
    if (cmd === '/help') console.log(HELP);
    else if (cmd === '/new') panel({ cmd: 'new' });
    else if (cmd === '/sessions') listSessions().forEach((s, i) => console.log(`${String(i + 1).padStart(3)}  ${s.started.slice(0, 16).replace('T', ' ')}  ${s.id.slice(0, 8)}  ${s.title}  (${s.turns} turns, ${s.notes} notes)`));
    else if (cmd === '/resume' && arg) panel({ cmd: 'resume', id: /^\d+$/.test(arg) ? listSessions()[Number(arg) - 1]?.id ?? arg : arg });
    else if (cmd === '/notes') panel({ cmd: 'summary' });
    else if (cmd === '/courses') listCourses().forEach((c) => console.log(`  ${c.name.padEnd(20)} ${c.title}  (${c.sessions} sessions${c.outline ? '' : ', no outline yet'})  ${c.material.join(', ')}`));
    else if (cmd === '/course' && arg) panel({ cmd: 'new', course: arg === 'none' ? null : arg });
    else if (cmd === '/files') console.log(session.title ? session.dir : '(nothing saved yet: ask something first)');
    else if (cmd === '/model' && arg) panel({ cmd: 'set', model: MODELS.find((m) => m.includes(arg)) ?? arg });
    else if (cmd === '/effort' && arg) panel({ cmd: 'set', effort: arg });
    else console.log(HELP);
    rl.prompt();
  });
  rl.on('close', () => process.exit(0));
}
