#!/usr/bin/env node
// Stands in for `claude -p --input-format stream-json --output-format stream-json`:
// replies to each user message on stdin with the next scripted reply from
// FAKE_CLAUDE_REPLIES (a JSON array; numbering continues across processes), streamed as text deltas, then a `result`.
// Logs its argv and every message it receives to FAKE_CLAUDE_LOG (JSON lines).
import { appendFileSync, readFileSync } from 'node:fs';
import readline from 'node:readline';

const replies = JSON.parse(process.env.FAKE_CLAUDE_REPLIES ?? '[]');
const logFile = process.env.FAKE_CLAUDE_LOG;
const record = (x) => logFile && appendFileSync(logFile, JSON.stringify(x) + '\n');
const out = (x) => process.stdout.write(JSON.stringify(x) + '\n');
// Replies carry on across processes (a resumed session): count the messages already answered.
let answered = 0;
try { answered = readFileSync(logFile, 'utf8').split('\n').filter((l) => l.startsWith('{"message"')).length; } catch {}
record({ argv: process.argv.slice(2), cwd: process.cwd() });
out({ type: 'system', subtype: 'init' });
let n = answered;
readline.createInterface({ input: process.stdin }).on('line', (line) => {
  const msg = JSON.parse(line);
  record({ message: msg });
  const text = replies[n++] ?? 'OK.';
  out({ type: 'stream_event', event: { type: 'message_start' } });
  for (let i = 0; i < text.length; i += 7) out({ type: 'stream_event', event: { type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: text.slice(i, i + 7) } } });
  out({ type: 'stream_event', event: { type: 'message_stop' } });
  out({ type: 'result', subtype: 'success', is_error: false, stop_reason: 'end_turn', result: text, duration_ms: 5, usage: { input_tokens: 10, output_tokens: 42 } });
});
