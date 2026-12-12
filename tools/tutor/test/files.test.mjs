// The API backend's read-only file tools: only the allowed folders, nothing else.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdirSync, mkdtempSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { spawnSync } from 'node:child_process';
import { fileTools } from '../files.mjs';

test('file tools read, list and search inside the allowed folders only', (t) => {
  const root = mkdtempSync(path.join(os.tmpdir(), 'tutor-files-'));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const ok = path.join(root, 'project'), secret = path.join(root, 'secret');
  mkdirSync(path.join(ok, 'src'), { recursive: true });
  mkdirSync(path.join(ok, 'node_modules'), { recursive: true });
  mkdirSync(secret);
  writeFileSync(path.join(ok, 'src', 'parser.zig'), 'const a = 1;\nfn tokenize() void {}\nconst b = 2;\n');
  writeFileSync(path.join(ok, 'notes.md'), '# Notes\nTokenize first.\n');
  writeFileSync(path.join(ok, 'node_modules', 'x.js'), 'tokenize');
  writeFileSync(path.join(secret, 'key.txt'), 'hunter2');
  symlinkSync(secret, path.join(ok, 'escape')); // a link out of the allowed folder

  const tools = fileTools(() => [ok]);
  const run = (name, input) => tools.run(name, input);

  let r = run('read_file', { path: path.join(ok, 'src', 'parser.zig'), offset: 2, limit: 1 });
  assert.equal(r.is_error, false);
  assert.match(r.content, /lines 2–2 of 4:\n2\tfn tokenize\(\) void \{\}$/);

  for (const p of [path.join(secret, 'key.txt'), path.join(ok, 'escape', 'key.txt'), path.join(ok, '..', 'secret', 'key.txt')]) {
    r = run('read_file', { path: p });
    assert.equal(r.is_error, true, p);
    assert.match(r.content, /outside the folders you may read/);
  }
  assert.match(run('read_file', { path: 'notes.md' }).content, /absolute path/);
  assert.equal(run('search', { pattern: 'hunter', dir: secret }).is_error, true);

  r = run('list_files', { pattern: '**/*' });
  assert.match(r.content, /src\/parser\.zig/);
  assert.doesNotMatch(r.content, /node_modules/);

  r = run('search', { pattern: 'tokeni[sz]e', ignore_case: true });
  assert.match(r.content, /parser\.zig:2: fn tokenize/);
  assert.match(r.content, /notes\.md:2: Tokenize first\./);
  assert.doesNotMatch(r.content, /node_modules|hunter2/);
  assert.match(run('search', { pattern: 'tokenize', glob: '*.md', ignore_case: true }).content, /^[^\n]*notes\.md:2/);
  // Walking the folder doesn't follow the link out of it.
  assert.match(run('search', { pattern: 'hunter' }).content, /^no matches/);
  assert.doesNotMatch(run('list_files', { pattern: '**/*' }).content, /key\.txt/);
  assert.equal(run('write_file', { path: path.join(ok, 'x') }).is_error, true);
});

test('file tools read a PDF by pages', { skip: spawnSync('pdftotext', ['-v']).error && 'no pdftotext (nix develop has it)' }, (t) => {
  const root = mkdtempSync(path.join(os.tmpdir(), 'tutor-pdf-'));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  // A two-page PDF, by hand.
  const page = (n, text) => `${n} 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 300 200] /Contents ${n + 1} 0 R /Resources << /Font << /F1 9 0 R >> >> >> endobj\n${n + 1} 0 obj << /Length ${`BT /F1 18 Tf 20 100 Td (${text}) Tj ET`.length} >> stream\nBT /F1 18 Tf 20 100 Td (${text}) Tj ET\nendstream endobj\n`;
  const body = `%PDF-1.4\n1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n2 0 obj << /Type /Pages /Kids [3 0 R 5 0 R] /Count 2 >> endobj\n${page(3, 'Ohm law')}${page(5, 'Kirchhoff')}9 0 obj << /Type /Font /Subtype /Type1 /BaseFont /Helvetica >> endobj\ntrailer << /Root 1 0 R >>\n%%EOF\n`;
  writeFileSync(path.join(root, 'book.pdf'), body);
  const r = fileTools(() => [root]).run('read_file', { path: path.join(root, 'book.pdf'), pages: '2' });
  assert.equal(r.is_error, false, r.content);
  assert.match(r.content, /--- page 2 ---[\s\S]*Kirchhoff/);
  assert.doesNotMatch(r.content, /Ohm/);
});
