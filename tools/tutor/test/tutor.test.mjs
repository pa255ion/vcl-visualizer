// End-to-end test of the tutor against a mock Messages API (no credentials,
// no cost): real `vcl serve`, real tutor process, scripted streamed replies.
//   cd tools/tutor && npm test      (needs `zig build` first)
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import os from 'node:os';
import http from 'node:http';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
const root = path.resolve(here, '../../..');
const vcl = path.join(root, 'zig-out/bin/vcl');
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

/** Mock /v1/messages: streams each scripted reply in small text deltas. */
function mockApi(replies) {
  const requests = [];
  const server = http.createServer((req, res) => {
    let body = '';
    req.on('data', (d) => (body += d));
    req.on('end', () => {
      requests.push({ headers: req.headers, body: JSON.parse(body) });
      // A reply is text, or {text, tool: {name, input}}: text, then a tool call (stop_reason tool_use).
      const reply = replies[requests.length - 1] ?? 'OK.';
      const text = typeof reply === 'string' ? reply : reply.text ?? '';
      res.writeHead(200, { 'content-type': 'text/event-stream' });
      const ev = (type, data) => res.write(`event: ${type}\ndata: ${JSON.stringify({ type, ...data })}\n\n`);
      ev('message_start', { message: { id: `msg_${requests.length}`, type: 'message', role: 'assistant', model: 'claude-opus-5-5', content: [], stop_reason: null, stop_sequence: null, usage: { input_tokens: 10, output_tokens: 0 } } });
      ev('content_block_start', { index: 0, content_block: { type: 'text', text: '' } });
      for (let i = 0; i < text.length; i += 7) ev('content_block_delta', { index: 0, delta: { type: 'text_delta', text: text.slice(i, i + 7) } });
      ev('content_block_stop', { index: 0 });
      if (reply.tool) {
        ev('content_block_start', { index: 1, content_block: { type: 'tool_use', id: `toolu_${requests.length}`, name: reply.tool.name, input: {} } });
        ev('content_block_delta', { index: 1, delta: { type: 'input_json_delta', partial_json: JSON.stringify(reply.tool.input) } });
        ev('content_block_stop', { index: 1 });
      }
      ev('message_delta', { delta: { stop_reason: reply.tool ? 'tool_use' : 'end_turn', stop_sequence: null }, usage: { output_tokens: 42 } });
      ev('message_stop', {});
      res.end();
    });
  });
  return new Promise((r) => server.listen(0, '127.0.0.1', () => r({ server, requests, port: server.address().port })));
}

async function until(pred, ms = 8000) {
  const t0 = Date.now();
  while (Date.now() - t0 < ms) { if (await pred()) return true; await sleep(50); }
  return false;
}

test('ask → streamed lesson → failed line repaired', { skip: !existsSync(vcl) && 'run `zig build` first' }, async (t) => {
  const port = 18000 + Math.floor(Math.random() * 1000);
  const base = `http://127.0.0.1:${port}`;
  const server = spawn(vcl, ['serve', '--port', String(port)], { cwd: root, stdio: 'ignore' });
  t.after(() => server.kill());
  assert.ok(await until(async () => (await fetch(base + '/scene').catch(() => null))?.ok), 'server up');

  const api = await mockApi([
    'A right triangle has one square corner.\n```vcl\nA: pt 0,0\nB: pt 3,0\nlien A B\n```\nSee the corner?\n',
    // The repair reply is cut off inside a <<END block (as if it hit max_tokens):
    // the tutor must close the block and the fence so the scene still gets it.
    '```vcl\nab: line A B\nk: code 3,0 lang=c <<END\nint x = 1;\n',
  ]);
  t.after(() => api.server.close());

  // Watch what a viewer would see.
  const seen = [];
  const viewer = new WebSocket(base.replace('http', 'ws') + '/ws');
  viewer.onmessage = (e) => seen.push(JSON.parse(e.data));
  t.after(() => viewer.close());

  const data = mkdtempSync(path.join(os.tmpdir(), 'tutor-data-'));
  t.after(() => rmSync(data, { recursive: true, force: true }));
  const tutor = spawn(process.execPath, [path.join(here, '../tutor.mjs'), '--server', base, '--no-repl', '--data', data], {
    env: { ...process.env, ANTHROPIC_BASE_URL: `http://127.0.0.1:${api.port}`, ANTHROPIC_API_KEY: 'test-key' },
    stdio: ['ignore', 'ignore', 'pipe'],
  });
  let stderr = '';
  tutor.stderr.on('data', (d) => (stderr += d));
  t.after(() => tutor.kill());
  await sleep(600); // tutor connects its two links

  await fetch(base + '/ask', { method: 'POST', body: 'What is a right triangle?' });

  const names = async () => (await (await fetch(base + '/scene')).json()).cmds.map((c) => c.id);
  assert.ok(await until(async () => (await names()).includes('ab')), `repaired line reached the scene\n${stderr}`);

  // First request: the right model, fallbacks, caching, effort, and a [board] note.
  const [first, second] = api.requests;
  assert.equal(first.body.model, 'claude-opus-5-5');
  assert.equal(first.body.fallbacks, 'default');
  assert.match(first.headers['anthropic-beta'], /server-side-fallback-2026-07-01/);
  assert.deepEqual(first.body.cache_control, { type: 'ephemeral' });
  assert.equal(first.body.output_config.effort, 'medium');
  assert.match(first.body.system, /VCL primer/);
  const intro = first.body.messages[0].content.map((b) => b.text);
  assert.equal(intro[0], '[board] (empty)');
  assert.match(intro[1], /^\[assets\] .*assets\/ne555\.svg/);
  assert.equal(intro.at(-1), 'What is a right triangle?');

  // Second request: append-only history, then the repair note quoting the bad line.
  assert.equal(second.body.messages.length, 3);
  assert.equal(second.body.messages[1].role, 'assistant');
  const note = second.body.messages[2].content;
  assert.match(note, /^\[viewer\]/);
  assert.match(note, /lien A B/);
  assert.match(note, /did you mean 'line'/);

  // The viewer saw the question, thinking/idle status, speech, and drawing.
  const ops = seen.map((m) => m.op);
  assert.ok(seen.some((m) => m.op === 'ask' && m.text === 'What is a right triangle?'));
  assert.ok(seen.some((m) => m.op === 'status' && m.text === 'thinking'));
  assert.ok(seen.some((m) => m.op === 'say' && m.text === 'A right triangle has one square corner.'));
  assert.ok(ops.includes('pt') && ops.includes('line'));
  assert.ok(await until(() => seen.some((m) => m.op === 'status' && m.text === 'idle')));
  assert.ok(await until(async () => (await names()).includes('k')), 'unclosed block was closed by the tutor');
  assert.deepEqual((await names()).filter((n) => !n.startsWith('_')), ['A', 'B', 'ab', 'k']);
});

test('via Claude Code: lesson, notes, transcript, panel, summary, resume', { skip: !existsSync(vcl) && 'run `zig build` first' }, async (t) => {
  const port = 18000 + Math.floor(Math.random() * 1000);
  const base = `http://127.0.0.1:${port}`;
  const server = spawn(vcl, ['serve', '--port', String(port)], { cwd: root, stdio: 'ignore' });
  t.after(() => server.kill());
  assert.ok(await until(async () => (await fetch(base + '/scene').catch(() => null))?.ok), 'server up');

  const data = mkdtempSync(path.join(os.tmpdir(), 'tutor-data-'));
  t.after(() => rmSync(data, { recursive: true, force: true }));
  const logFile = path.join(data, 'fake-claude.jsonl');
  const replies = [
    'A right triangle has one square corner.\n```vcl\nA: pt 0,0\nB: pt 3,0\nlien A B\n```\n```notes\n- revisit: which side is the hypotenuse\nmisconception: thinks any long side is the hypotenuse\n```\nSee the corner?\n',
    '```vcl\nab: line A B\n```\n',
    '## Covered\n- Right triangles have a $90°$ corner.\n',
    'Welcome back.\n',
  ];
  const env = { ...process.env, FAKE_CLAUDE_REPLIES: JSON.stringify(replies), FAKE_CLAUDE_LOG: logFile };
  delete env.ANTHROPIC_API_KEY; // the default is then Claude Code
  const start = () => {
    const tutor = spawn(process.execPath, [path.join(here, '../tutor.mjs'), '--server', base, '--no-repl', '--data', data,
      '--claude-bin', path.join(here, 'fake-claude.mjs'), '--effort', 'low'], { env, stdio: ['ignore', 'ignore', 'pipe'] });
    tutor.stderr.on('data', (d) => (stderr += d));
    t.after(() => tutor.kill());
    return tutor;
  };
  let stderr = '';
  const tutor = start();

  // Watch the tutor's panel messages and what the viewer sees.
  const seen = [];
  const viewer = new WebSocket(base.replace('http', 'ws') + '/ws');
  viewer.onmessage = (e) => seen.push(JSON.parse(e.data));
  t.after(() => viewer.close());
  const fromTutor = (kind) => seen.filter((m) => m.op === 'tutor' && m.from === 'tutor' && m.kind === kind);
  const toTutor = (msg) => fetch(base + '/tutor', { method: 'POST', body: JSON.stringify({ from: 'viewer', ...msg }) });
  await sleep(600);

  await toTutor({ cmd: 'hello' });
  assert.ok(await until(() => fromTutor('state').some((s) => s.via === 'claude' && s.effort === 'low')), `state\n${stderr}`);

  await fetch(base + '/ask', { method: 'POST', body: 'What is a right triangle?' });
  const names = async () => (await (await fetch(base + '/scene')).json()).cmds.map((c) => c.id);
  assert.ok(await until(async () => (await names()).includes('ab')), `repaired line reached the scene\n${stderr}`);
  assert.deepEqual((await names()).filter((n) => !n.startsWith('_')), ['A', 'B', 'ab']);

  // Notes: not spoken, not drawn; sent to the panel and saved.
  const says = seen.filter((m) => m.op === 'say').map((m) => m.text).join(' ');
  assert.match(says, /See the corner\?/);
  assert.doesNotMatch(says, /revisit|hypotenuse/);
  const notes = fromTutor('note').map((m) => m.note);
  assert.deepEqual(notes.map((n) => n.tag), ['revisit', 'misconception']);
  assert.equal(notes[0].text, 'which side is the hypotenuse');
  assert.equal(notes[0].about, 'What is a right triangle?');

  const sessionFile = () => { try { const [d] = readdirSync(path.join(data, 'sessions')); return path.join(data, 'sessions', d, 'session.json'); } catch { return null; } };
  assert.ok(await until(() => sessionFile() && existsSync(sessionFile()) && JSON.parse(readFileSync(sessionFile(), 'utf8')).turns === 1), `saved\n${stderr}`);
  const [dir] = readdirSync(path.join(data, 'sessions'));
  const sdir = path.join(data, 'sessions', dir);
  const meta = JSON.parse(readFileSync(path.join(sdir, 'session.json'), 'utf8'));
  assert.equal(meta.title, 'What is a right triangle?');
  assert.equal(meta.turns, 1);
  const tr = readFileSync(path.join(sdir, 'transcript.md'), 'utf8');
  assert.match(tr, /## \d\d:\d\d · You\n\nWhat is a right triangle\?/);
  assert.match(tr, /· Tutor\n\nA right triangle[\s\S]*lien A B[\s\S]*See the corner\?/);
  assert.doesNotMatch(tr, /```notes/);
  assert.match(tr, /Tutor \(redrawn\)[\s\S]*ab: line A B/);
  assert.match(readFileSync(path.join(sdir, 'notes.md'), 'utf8'), /\*\*misconception:\*\* thinks any long side/);

  // Study notes on request: silent (nothing spoken), saved, sent as a doc.
  const saysBefore = seen.filter((m) => m.op === 'say').length;
  await toTutor({ cmd: 'summary' });
  assert.ok(await until(() => fromTutor('doc').some((d) => d.what === 'summary')), `summary\n${stderr}`);
  assert.match(fromTutor('doc').find((d) => d.what === 'summary').text, /## Covered/);
  assert.match(readFileSync(path.join(sdir, 'summary.md'), 'utf8'), /# Study notes: What is a right triangle\?/);
  assert.equal(seen.filter((m) => m.op === 'say').length, saysBefore);

  await toTutor({ cmd: 'get', what: 'transcript' });
  assert.ok(await until(() => fromTutor('doc').some((d) => d.what === 'transcript' && /What is a right triangle/.test(d.text))));

  // A restarted tutor resumes the session: same id, `--resume`, its notes back.
  tutor.kill();
  await sleep(300);
  start();
  await sleep(600);
  await toTutor({ cmd: 'sessions' });
  assert.ok(await until(() => fromTutor('sessions').some((m) => m.list.length === 1)));
  const id = fromTutor('sessions').at(-1).list[0].id;
  assert.equal(id, meta.id);
  await toTutor({ cmd: 'resume', id });
  assert.ok(await until(() => fromTutor('state').some((s) => s.session.id === id && s.notes.length === 2)), `resumed\n${stderr}`);
  await fetch(base + '/ask', { method: 'POST', body: 'Again?' });
  assert.ok(await until(() => seen.some((m) => m.op === 'say' && m.text === 'Welcome back.')), `answered after resume\n${stderr}`);

  const runs = readFileSync(logFile, 'utf8').trim().split('\n').map((l) => JSON.parse(l)).filter((e) => e.argv);
  const flag = (argv, f) => argv[argv.indexOf(f) + 1];
  const first = runs[0].argv;
  assert.ok(first.includes('-p'));
  assert.equal(flag(first, '--input-format'), 'stream-json');
  assert.equal(flag(first, '--tools'), '');
  assert.equal(flag(first, '--setting-sources'), '');
  assert.equal(flag(first, '--model'), 'claude-opus-5-5');
  assert.equal(flag(first, '--effort'), 'low');
  assert.equal(flag(first, '--session-id'), id);
  assert.match(readFileSync(flag(first, '--system-prompt-file'), 'utf8'), /```notes[\s\S]*VCL primer/);
  assert.equal(runs[0].cwd, path.join(data, 'work'));
  assert.equal(flag(runs.at(-1).argv, '--resume'), id, 'the resumed session continues in Claude Code');
});

test('board saved per session and restored on resume; drawings kept in the library', { skip: !existsSync(vcl) && 'run `zig build` first' }, async (t) => {
  const port = 18000 + Math.floor(Math.random() * 1000);
  const base = `http://127.0.0.1:${port}`;
  const server = spawn(vcl, ['serve', '--port', String(port)], { cwd: root, stdio: 'ignore' });
  t.after(() => server.kill());
  assert.ok(await until(async () => (await fetch(base + '/scene').catch(() => null))?.ok), 'server up');

  const data = mkdtempSync(path.join(os.tmpdir(), 'tutor-data-'));
  t.after(() => rmSync(data, { recursive: true, force: true }));
  const logFile = path.join(data, 'fake-claude.jsonl');
  const svg = '<svg viewBox="0 0 100 100"><g id="petals"><circle cx="50" cy="35" r="15"/></g><path id="stem" d="M50 50 L50 100"/></svg>';
  const replies = [
    `Here is a flower.\n\`\`\`vcl\ntitle "Flowers"\nf: sketch 0,0 size=3 <<END\n${svg}\nEND\nhl f.petals\nq1: quiz "Petals?" "yes" "no" answer=1\n\`\`\`\n\`\`\`keep\nflower f a small flower\n\`\`\`\nNice?\n`,
    '```vcl\nclear\nt: text 0,2 "after the clear"\n```\nA fresh start.\n',
    '```vcl\ng: use flower 3,0 size=2\n```\nAnother one.\n',
  ];
  const env = { ...process.env, FAKE_CLAUDE_REPLIES: JSON.stringify(replies), FAKE_CLAUDE_LOG: logFile };
  delete env.ANTHROPIC_API_KEY;
  let stderr = '';
  const start = () => {
    const tutor = spawn(process.execPath, [path.join(here, '../tutor.mjs'), '--server', base, '--no-repl', '--data', data,
      '--claude-bin', path.join(here, 'fake-claude.mjs')], { env, stdio: ['ignore', 'ignore', 'pipe'] });
    tutor.stderr.on('data', (d) => (stderr += d));
    t.after(() => tutor.kill());
    return tutor;
  };
  const tutor = start();
  const seen = [];
  const viewer = new WebSocket(base.replace('http', 'ws') + '/ws');
  viewer.onmessage = (e) => { for (const l of String(e.data).split('\n')) if (l) seen.push(JSON.parse(l)); };
  t.after(() => viewer.close());
  await sleep(600);
  const names = async () => (await (await fetch(base + '/scene')).json()).cmds.map((c) => c.id).filter((n) => n && !n.startsWith('_'));
  const turns = async (n) => until(() => {
    try { const [d] = readdirSync(path.join(data, 'sessions')); return JSON.parse(readFileSync(path.join(data, 'sessions', d, 'session.json'), 'utf8')).turns >= n; } catch { return false; }
  }, 10000);

  await fetch(base + '/ask', { method: 'POST', body: 'Draw a flower' });
  assert.ok(await turns(1), `turn 1\n${stderr}`);
  const lib = path.join(data, 'library', 'flower.vcl');
  assert.ok(existsSync(lib), `kept\n${stderr}`);
  const kept = readFileSync(lib, 'utf8');
  assert.match(kept, /^# a small flower\ndef flower sketch size=3 <<END\n<svg/);
  const [dir] = readdirSync(path.join(data, 'sessions'));
  let board = readFileSync(path.join(data, 'sessions', dir, 'board.vcl'), 'utf8');
  assert.match(board, /title "Flowers"/);
  assert.match(board, /f: sketch 0,0 size=3 <<END/);
  assert.doesNotMatch(board, /hl f|quiz|keep/);

  await fetch(base + '/ask', { method: 'POST', body: 'Start again' });
  assert.ok(await turns(2), `turn 2\n${stderr}`);
  board = readFileSync(path.join(data, 'sessions', dir, 'board.vcl'), 'utf8');
  assert.doesNotMatch(board, /sketch/);
  assert.match(board, /t: text 0,2 "after the clear"/);

  // Restart, wipe the board, resume: it comes back as it stood, at once (a replay).
  tutor.kill();
  await sleep(300);
  await fetch(base + '/vcl', { method: 'POST', body: 'clear\n' });
  start();
  await sleep(800);
  const id = JSON.parse(readFileSync(path.join(data, 'sessions', dir, 'session.json'), 'utf8')).id;
  const replays = seen.filter((m) => m.op === 'replay').length;
  await fetch(base + '/tutor', { method: 'POST', body: JSON.stringify({ from: 'viewer', cmd: 'resume', id }) });
  assert.ok(await until(async () => (await names()).includes('t')), `restored\n${stderr}`);
  assert.deepEqual(await names(), ['t']);
  assert.ok(await until(() => seen.filter((m) => m.op === 'replay').length > replays), 'sent as a replay');

  // The library is listed to Claude, and `use` works (the tutor loaded the def).
  await fetch(base + '/ask', { method: 'POST', body: 'Another flower' });
  assert.ok(await until(async () => (await names()).includes('g')), `use from the library\n${stderr}`);
  const msgs = readFileSync(logFile, 'utf8').trim().split('\n').map((l) => JSON.parse(l)).filter((e) => e.message);
  assert.ok(msgs.at(-1).message.message.content.some((b) => /^\[library\] flower \(sketch: a small flower\)/.test(b.text)));
  assert.match(readFileSync(msgs.length ? path.join(data, 'work', 'system.md') : '', 'utf8'), /```keep fence/);
});

test('--from-session: a copy of a Claude Code session, with the teaching prompt', { skip: !existsSync(vcl) && 'run `zig build` first' }, async (t) => {
  const port = 18000 + Math.floor(Math.random() * 1000);
  const base = `http://127.0.0.1:${port}`;
  const server = spawn(vcl, ['serve', '--port', String(port)], { cwd: root, stdio: 'ignore' });
  t.after(() => server.kill());
  assert.ok(await until(async () => (await fetch(base + '/scene').catch(() => null))?.ok), 'server up');

  // A fake home with one Claude Code session in some project.
  const home = mkdtempSync(path.join(os.tmpdir(), 'tutor-home-'));
  t.after(() => rmSync(home, { recursive: true, force: true }));
  const src = '3f1c2b9a-1111-4222-8333-944455556666';
  mkdirSync(path.join(home, '.claude', 'projects', '-some-project'), { recursive: true });
  writeFileSync(path.join(home, '.claude', 'projects', '-some-project', `${src}.jsonl`), '{}\n');
  const data = path.join(home, 'data');
  const logFile = path.join(home, 'fake-claude.jsonl');
  const env = { ...process.env, HOME: home, FAKE_CLAUDE_REPLIES: JSON.stringify(['Hello again.\n']), FAKE_CLAUDE_LOG: logFile };
  delete env.ANTHROPIC_API_KEY;
  const run = (from) => spawn(process.execPath, [path.join(here, '../tutor.mjs'), '--server', base, '--no-repl', '--data', data,
    '--claude-bin', path.join(here, 'fake-claude.mjs'), '--from-session', from], { env, stdio: ['ignore', 'ignore', 'pipe'] });

  // Unknown: a clear error, exit 2.
  const bad = run('deadbeef');
  let badErr = '';
  bad.stderr.on('data', (d) => (badErr += d));
  const code = await new Promise((r) => bad.on('close', r));
  assert.equal(code, 2);
  assert.match(badErr, /no such Claude Code session/);

  const tutor = run(src.slice(0, 8)); // a prefix is enough
  let stderr = '';
  tutor.stderr.on('data', (d) => (stderr += d));
  t.after(() => tutor.kill());
  await sleep(700);
  await fetch(base + '/ask', { method: 'POST', body: 'Where were we?' });
  assert.ok(await until(() => existsSync(logFile) && readFileSync(logFile, 'utf8').includes('"message"')), `asked\n${stderr}`);
  const log = readFileSync(logFile, 'utf8').trim().split('\n').map((l) => JSON.parse(l));
  const argv = log.find((e) => e.argv).argv;
  const flag = (f) => argv[argv.indexOf(f) + 1];
  assert.equal(flag('--resume'), src);
  assert.ok(argv.includes('--fork-session'));
  assert.match(flag('--session-id'), /^[0-9a-f-]{36}$/);
  assert.notEqual(flag('--session-id'), src);
  assert.equal(flag('--system-prompt-snapshot'), 'off');
  assert.equal(flag('--tools'), '');
  const first = log.find((e) => e.message).message.message.content.map((b) => b.text);
  assert.ok(first.some((x) => /^\[tutor\] This conversation continues an earlier Claude Code session/.test(x)));
  assert.equal(first.at(-1), 'Where were we?');
});

test('answers: each question counts once; one reply\'s questions answered together', { skip: !existsSync(vcl) && 'run `zig build` first' }, async (t) => {
  const port = 18000 + Math.floor(Math.random() * 1000);
  const base = `http://127.0.0.1:${port}`;
  const server = spawn(vcl, ['serve', '--port', String(port)], { cwd: root, stdio: 'ignore' });
  t.after(() => server.kill());
  assert.ok(await until(async () => (await fetch(base + '/scene').catch(() => null))?.ok), 'server up');

  const data = mkdtempSync(path.join(os.tmpdir(), 'tutor-data-'));
  t.after(() => rmSync(data, { recursive: true, force: true }));
  const logFile = path.join(data, 'fake-claude.jsonl');
  const replies = [
    'Two questions.\n```vcl\nq1: quiz "One?" "a" "b" answer=1\nq2: quiz "Two?" "a" "b" answer=2\n```\n',
    'Both seen.\n',
    'A third.\n```vcl\nq3: quiz "Three?" "a" "b" answer=1\nq4: quiz "Four?" "a" "b" answer=1\n```\n',
    'Answered your question.\n',
  ];
  const env = { ...process.env, FAKE_CLAUDE_REPLIES: JSON.stringify(replies), FAKE_CLAUDE_LOG: logFile };
  delete env.ANTHROPIC_API_KEY;
  let stderr = '';
  const tutor = spawn(process.execPath, [path.join(here, '../tutor.mjs'), '--server', base, '--no-repl', '--data', data,
    '--claude-bin', path.join(here, 'fake-claude.mjs')], { env, stdio: ['ignore', 'ignore', 'pipe'] });
  tutor.stderr.on('data', (d) => (stderr += d));
  t.after(() => tutor.kill());
  await sleep(600);
  const sent = () => { try { return readFileSync(logFile, 'utf8').trim().split('\n').map((l) => JSON.parse(l)).filter((e) => e.message).map((e) => e.message.message.content.map((b) => b.text).join('\n')); } catch { return []; } };
  const right = { 'One?': 1, 'Two?': 2, 'Three?': 1, 'Four?': 1 };
  const answer = (q, given) => fetch(base + '/answer', { method: 'POST', body: JSON.stringify({ kind: 'quiz', q, given: [given], options: ['a', 'b'], answer: [right[q]], correct: given === right[q] }) });

  await fetch(base + '/ask', { method: 'POST', body: 'Quiz me' });
  assert.ok(await until(() => stderr.includes('turn') || sent().length === 1), `turn 1\n${stderr}`);
  await sleep(400);
  await answer('One?', 1);
  await answer('One?', 2); // rewound and answered again: not news
  await sleep(500);
  assert.equal(sent().length, 1, 'the first answer waits for the second');
  await answer('Two?', 1);
  assert.ok(await until(() => sent().length === 2), `both answers as one turn\n${stderr}`);
  assert.match(sent()[1], /"One\?", the learner chose "a" \(right\)[\s\S]*"Two\?", the learner chose "a" \(wrong/);
  assert.match(sent()[1], /React to these 2 answers together/);
  await sleep(400);
  await answer('Two?', 2); // again: ignored
  await sleep(500);
  assert.equal(sent().length, 2, 'a second answer to the same question is not sent');

  // A question left open doesn't hold the rest: asking something sends what's waiting with it.
  await fetch(base + '/ask', { method: 'POST', body: 'More' });
  assert.ok(await until(() => sent().length === 3), `turn 3\n${stderr}`);
  await sleep(400);
  await answer('Three?', 1);
  await sleep(400);
  assert.equal(sent().length, 3);
  await fetch(base + '/ask', { method: 'POST', body: 'What about b?' });
  assert.ok(await until(() => sent().length === 4), `turn 4\n${stderr}`);
  assert.match(sent()[3], /"Three\?", the learner chose "a" \(right\)[\s\S]*Then they asked[\s\S]*What about b\?/);
  const [dir] = readdirSync(path.join(data, 'sessions'));
  const tr = readFileSync(path.join(data, 'sessions', dir, 'transcript.md'), 'utf8');
  assert.match(tr, /Your answers/);
});

test('courses: brief, outline and progress fences, read-only tools on the material', { skip: !existsSync(vcl) && 'run `zig build` first' }, async (t) => {
  const port = 18000 + Math.floor(Math.random() * 1000);
  const base = `http://127.0.0.1:${port}`;
  const server = spawn(vcl, ['serve', '--port', String(port)], { cwd: root, stdio: 'ignore' });
  t.after(() => server.kill());
  assert.ok(await until(async () => (await fetch(base + '/scene').catch(() => null))?.ok), 'server up');

  const data = mkdtempSync(path.join(os.tmpdir(), 'tutor-data-'));
  t.after(() => rmSync(data, { recursive: true, force: true }));
  const book = path.join(data, 'book'), proj = path.join(data, 'proj');
  mkdirSync(book);
  mkdirSync(proj);
  writeFileSync(path.join(book, 'ch1.md'), '# Ohm\n');
  const logFile = path.join(data, 'fake-claude.jsonl');
  const replies = [
    { parts: ['Let me look at the book.', { tool: { name: 'Glob', input: { pattern: '**/*', path: book } } },
      { tool: { name: 'Read', input: { file_path: path.join(book, 'ch1.md') } } },
      'We start with Ohm\'s law.\n```outline\n# Circuits\n\n1. Ohm\'s law (ch1.md)\n   - resistance\n```\n```progress\n**Where we are:** unit 1\n```\nReady?\n'] },
    'Next part.\n```progress\n**Where we are:** unit 1, resistance\n**Done:** Ohm\n```\n',
    'A new sitting.\n',
  ];
  const env = { ...process.env, FAKE_CLAUDE_REPLIES: JSON.stringify(replies), FAKE_CLAUDE_LOG: logFile };
  delete env.ANTHROPIC_API_KEY;
  let stderr = '';
  const tutor = spawn(process.execPath, [path.join(here, '../tutor.mjs'), '--server', base, '--no-repl', '--data', data,
    '--claude-bin', path.join(here, 'fake-claude.mjs'), '--course', 'circuits', '--title', 'Circuits', '--material', book, '--read', proj],
  { env, stdio: ['ignore', 'ignore', 'pipe'] });
  tutor.stderr.on('data', (d) => (stderr += d));
  t.after(() => tutor.kill());
  const seen = [];
  const viewer = new WebSocket(base.replace('http', 'ws') + '/ws');
  viewer.onmessage = (e) => { for (const l of String(e.data).split('\n')) if (l) seen.push(JSON.parse(l)); };
  t.after(() => viewer.close());
  await sleep(600);
  const log = () => { try { return readFileSync(logFile, 'utf8').trim().split('\n').map((l) => JSON.parse(l)); } catch { return []; } };
  const sent = () => log().filter((e) => e.message).map((e) => e.message.message.content.map((b) => b.text).join('\n'));
  const cdir = path.join(data, 'courses', 'circuits');

  assert.deepEqual(JSON.parse(readFileSync(path.join(cdir, 'course.json'), 'utf8')).material, [book]);
  await fetch(base + '/ask', { method: 'POST', body: 'Teach me circuits' });
  assert.ok(await until(() => existsSync(path.join(cdir, 'outline.md'))), `outline written\n${stderr}`);
  const argv = log().find((e) => e.argv).argv;
  assert.equal(argv[argv.indexOf('--tools') + 1], 'Read,Grep,Glob');
  const added = argv.flatMap((a, i) => (a === '--add-dir' ? [argv[i + 1]] : []));
  assert.deepEqual(added.sort(), [book, proj].sort());
  assert.match(sent()[0], /\[files\] You can read: /);
  assert.match(sent()[0], /\[course\] "Circuits"[\s\S]*Outline: none yet/);
  // The outline keeps its blank lines and indentation; neither fence was spoken or drawn.
  assert.equal(readFileSync(path.join(cdir, 'outline.md'), 'utf8'), "# Circuits\n\n1. Ohm's law (ch1.md)\n   - resistance\n");
  assert.ok(await until(() => existsSync(path.join(cdir, 'progress.md'))));
  const said = seen.filter((m) => m.op === 'say').map((m) => m.text).join(' ');
  assert.match(said, /Let me look at the book\. *We start/);
  assert.doesNotMatch(said, /Where we are|resistance/);
  assert.ok(seen.some((m) => m.op === 'tutor' && m.kind === 'reading' && /read .*ch1\.md/.test(m.text)), 'the panel hears what it read');
  const [dir] = readdirSync(path.join(data, 'sessions'));
  assert.ok(await until(() => /Tutor looked at\n\n- listed \*\*\/\*[\s\S]*- read /.test(readFileSync(path.join(data, 'sessions', dir, 'transcript.md'), 'utf8'))), 'the transcript lists the reads');

  await fetch(base + '/ask', { method: 'POST', body: 'Go on' });
  assert.ok(await until(() => /Done:\*\* Ohm/.test(readFileSync(path.join(cdir, 'progress.md'), 'utf8'))), `progress replaced\n${stderr}`);
  assert.doesNotMatch(sent()[1], /\[course\]/, 'the brief goes once per conversation');

  // A new session stays in the course, and its brief carries the outline and progress.
  const courses = [];
  viewer.onmessage = (e) => { for (const l of String(e.data).split('\n')) if (l) { const m = JSON.parse(l); if (m.kind === 'courses') courses.push(m); } };
  await fetch(base + '/tutor', { method: 'POST', body: JSON.stringify({ from: 'viewer', cmd: 'courses' }) });
  assert.ok(await until(() => courses.length));
  assert.equal(courses[0].list[0].name, 'circuits');
  assert.equal(courses[0].list[0].outline, true);
  await fetch(base + '/tutor', { method: 'POST', body: JSON.stringify({ from: 'viewer', cmd: 'new' }) });
  await sleep(300);
  await fetch(base + '/ask', { method: 'POST', body: 'Where were we?' });
  assert.ok(await until(() => sent().length === 3), `turn 3\n${stderr}`);
  assert.match(sent()[2], /\[course\] "Circuits"[\s\S]*Outline:\n# Circuits[\s\S]*Progress so far:\n\*\*Where we are:\*\* unit 1, resistance/);
});

test('via the API: the teacher reads an allowed file with its tools', { skip: !existsSync(vcl) && 'run `zig build` first' }, async (t) => {
  const port = 18000 + Math.floor(Math.random() * 1000);
  const base = `http://127.0.0.1:${port}`;
  const server = spawn(vcl, ['serve', '--port', String(port)], { cwd: root, stdio: 'ignore' });
  t.after(() => server.kill());
  assert.ok(await until(async () => (await fetch(base + '/scene').catch(() => null))?.ok), 'server up');
  const data = mkdtempSync(path.join(os.tmpdir(), 'tutor-data-'));
  t.after(() => rmSync(data, { recursive: true, force: true }));
  const proj = path.join(data, 'proj');
  mkdirSync(proj);
  writeFileSync(path.join(proj, 'main.c'), 'int main() { return 42; }\n');
  const api = await mockApi([
    { text: 'Let me open it.', tool: { name: 'read_file', input: { path: path.join(proj, 'main.c') } } },
    { text: '', tool: { name: 'read_file', input: { path: '/etc/passwd' } } },
    'It returns 42.\n',
  ]);
  t.after(() => api.server.close());
  const seen = [];
  const viewer = new WebSocket(base.replace('http', 'ws') + '/ws');
  viewer.onmessage = (e) => { for (const l of String(e.data).split('\n')) if (l) seen.push(JSON.parse(l)); };
  t.after(() => viewer.close());
  let stderr = '';
  const tutor = spawn(process.execPath, [path.join(here, '../tutor.mjs'), '--server', base, '--no-repl', '--data', data, '--via', 'api', '--read', proj], {
    env: { ...process.env, ANTHROPIC_BASE_URL: `http://127.0.0.1:${api.port}`, ANTHROPIC_API_KEY: 'test-key' },
    stdio: ['ignore', 'ignore', 'pipe'],
  });
  tutor.stderr.on('data', (d) => (stderr += d));
  t.after(() => tutor.kill());
  await sleep(600);
  await fetch(base + '/ask', { method: 'POST', body: 'What does my main.c return?' });
  assert.ok(await until(() => api.requests.length === 3), `three round trips\n${stderr}`);
  const [r1, r2, r3] = api.requests.map((r) => r.body);
  assert.deepEqual(r1.tools.map((x) => x.name), ['read_file', 'list_files', 'search']);
  const result = (r) => r.messages.at(-1).content[0];
  assert.match(result(r2).content, /1\tint main\(\) \{ return 42; \}/);
  assert.equal(result(r3).is_error, true);
  assert.match(result(r3).content, /outside the folders you may read/);
  assert.ok(await until(() => seen.filter((m) => m.op === 'say').map((m) => m.text).join(' ').includes('It returns 42.')), `spoken\n${stderr}`);
  assert.match(seen.filter((m) => m.op === 'say').map((m) => m.text).join(' '), /Let me open it\. *It returns 42\./);
});
