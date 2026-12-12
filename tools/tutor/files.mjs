// Read-only file tools for the tutor's API backend (Claude Code has its own Read, Grep
// and Glob, limited with --add-dir). Every path must lie inside one of the allowed
// folders, after symlinks are resolved: nothing else can be read, and nothing written.
import { spawnSync } from 'node:child_process';
import { globSync, openSync, readFileSync, readSync, closeSync, readdirSync, realpathSync, statSync } from 'node:fs';
import path from 'node:path';

const SKIP = new Set(['.git', 'node_modules', '.zig-cache', 'zig-out', '__pycache__', '.venv', 'target', 'build', 'dist']);
const MAX_CHARS = 60000;

export const definitions = [
  {
    name: 'read_file',
    description: 'Read a text file (numbered lines) or a PDF (its text, a range of pages) in one of the folders you may read. Read only the part you need: use offset/limit for long files and pages for PDFs (at most 20 pages at a time).',
    input_schema: {
      type: 'object',
      properties: {
        path: { type: 'string', description: 'Absolute path' },
        offset: { type: 'integer', description: 'First line (1-based)' },
        limit: { type: 'integer', description: 'Number of lines (default 400)' },
        pages: { type: 'string', description: 'PDF pages, e.g. "3" or "10-24"' },
      },
      required: ['path'],
    },
  },
  {
    name: 'list_files',
    description: 'List files matching a glob pattern (e.g. "**/*.md", "src/*.zig") under a folder you may read.',
    input_schema: {
      type: 'object',
      properties: { pattern: { type: 'string' }, dir: { type: 'string', description: 'Absolute folder (default: each folder you may read)' } },
      required: ['pattern'],
    },
  },
  {
    name: 'search',
    description: 'Search text files for a regular expression; returns file:line: text for each match (at most 100).',
    input_schema: {
      type: 'object',
      properties: {
        pattern: { type: 'string', description: 'JavaScript regular expression' },
        dir: { type: 'string', description: 'Absolute folder or file (default: each folder you may read)' },
        glob: { type: 'string', description: 'Only files matching this glob, e.g. "*.py"' },
        ignore_case: { type: 'boolean' },
      },
      required: ['pattern'],
    },
  },
];

/** Tools over the folders `dirs()` returns now. `run` gives { content, is_error }. */
export function fileTools(dirs) {
  const roots = () => dirs().flatMap((d) => { try { return [realpathSync(d)]; } catch { return []; } });

  const inside = (real, rs = roots()) => rs.some((r) => real === r || real.startsWith(r + path.sep));
  /** Does this path (found while walking) stay inside, symlinks resolved? */
  const stays = (p, rs) => { try { return inside(realpathSync(p), rs); } catch { return false; } };

  /** The real path, if it is inside an allowed folder; else throws. */
  function allowed(p) {
    if (typeof p !== 'string' || !path.isAbsolute(p)) throw new Error(`give an absolute path (not ${JSON.stringify(p)})`);
    let real;
    try { real = realpathSync(p); } catch { throw new Error(`no such file or folder: ${p}`); }
    if (!inside(real)) throw new Error(`${p} is outside the folders you may read (${dirs().join(', ')})`);
    return real;
  }

  function readFile({ path: p, offset = 1, limit = 400, pages }) {
    const real = allowed(p);
    const st = statSync(real);
    if (st.isDirectory()) throw new Error(`${p} is a folder: use list_files`);
    if (/\.pdf$/i.test(real)) {
      const [a, b = a] = String(pages ?? '1-10').split('-').map((n) => parseInt(n, 10));
      if (!(a >= 1) || !(b >= a)) throw new Error(`pages "${pages}" isn't a page or range like 3 or 10-24`);
      if (b - a > 19) throw new Error('at most 20 pages at a time');
      const r = spawnSync('pdftotext', ['-layout', '-f', String(a), '-l', String(b), real, '-'], { encoding: 'utf8', maxBuffer: 16 << 20 });
      if (r.error) throw new Error('reading PDFs needs pdftotext (poppler-utils), which is not installed here');
      if (r.status !== 0) throw new Error(`pdftotext: ${r.stderr.trim()}`);
      const info = spawnSync('pdfinfo', [real], { encoding: 'utf8' });
      const total = /Pages:\s+(\d+)/.exec(info.stdout ?? '')?.[1];
      return `${p}, pages ${a}–${b}${total ? ` of ${total}` : ''}:\n${r.stdout.split('\f').map((t, i) => (t.trim() ? `--- page ${a + i} ---\n${t.trimEnd()}` : '')).filter(Boolean).join('\n')}`.slice(0, MAX_CHARS);
    }
    const buf = readFileSync(real);
    if (buf.subarray(0, 8000).includes(0)) throw new Error(`${p} isn't a text file`);
    const lines = buf.toString('utf8').split('\n');
    const from = Math.max(1, offset), to = Math.min(lines.length, from + Math.max(1, limit) - 1);
    let out = lines.slice(from - 1, to).map((l, i) => `${from + i}\t${l}`).join('\n');
    if (out.length > MAX_CHARS) out = `${out.slice(0, MAX_CHARS)}\n… (cut off: read fewer lines)`;
    return `${p}, lines ${from}–${to} of ${lines.length}:\n${out}`;
  }

  const bases = (dir) => (dir ? [allowed(dir)] : roots());

  function listFiles({ pattern, dir }) {
    const out = [], rs = roots();
    for (const base of bases(dir)) {
      for (const f of globSync(pattern, { cwd: base, exclude: (f) => SKIP.has(path.basename(f)) })) {
        if (!stays(path.join(base, f), rs)) continue; // reached through a link out of the folder
        out.push(path.join(base, f));
        if (out.length >= 300) return `${out.join('\n')}\n… (more: narrow the pattern)`;
      }
    }
    return out.length ? out.join('\n') : `nothing matches ${pattern}`;
  }

  function search({ pattern, dir, glob, ignore_case }) {
    let re;
    try { re = new RegExp(pattern, ignore_case ? 'i' : ''); } catch (e) { throw new Error(`bad pattern: ${e.message}`); }
    const hits = [], rs = roots();
    let files = 0;
    const visit = (f) => {
      if (hits.length >= 100 || files >= 5000 || !stays(f, rs)) return;
      let st;
      try { st = statSync(f); } catch { return; }
      if (st.isDirectory()) {
        if (SKIP.has(path.basename(f))) return;
        for (const e of readdirSync(f).sort()) visit(path.join(f, e));
        return;
      }
      if (st.size > 2_000_000 || (glob && !path.matchesGlob(path.basename(f), glob))) return;
      files++;
      const head = Buffer.alloc(Math.min(st.size, 8000));
      const fd = openSync(f, 'r');
      try { readSync(fd, head, 0, head.length, 0); } finally { closeSync(fd); }
      if (head.includes(0)) return;
      readFileSync(f, 'utf8').split('\n').forEach((l, i) => { if (hits.length < 100 && re.test(l)) hits.push(`${f}:${i + 1}: ${l.trim().slice(0, 200)}`); });
    };
    for (const base of bases(dir)) visit(base);
    return hits.length ? hits.join('\n') + (hits.length >= 100 ? '\n… (more: narrow the search)' : '') : `no matches for /${pattern}/`;
  }

  const impl = { read_file: readFile, list_files: listFiles, search };
  return {
    definitions,
    run(name, input) {
      try {
        if (!impl[name]) throw new Error(`no tool ${name}`);
        return { content: impl[name](input ?? {}), is_error: false };
      } catch (e) {
        return { content: e.message, is_error: true };
      }
    },
  };
}
