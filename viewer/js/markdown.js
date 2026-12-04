// A small Markdown renderer (headings, lists, emphasis, code, $maths$) for the
// tutor's documents: study notes, notes and transcripts. No dependencies but
// MathJax, which typeset() loads on first use.
import { loadMathJax } from './mathjax.js';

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

/** Typeset the maths markdown() left in `el` (MathJax's SVG only: its hidden MathML
 *  copy would show without its stylesheet). */
export function typeset(el) {
  const maths = el.querySelectorAll('.math');
  if (!maths.length) return;
  loadMathJax().then(() => {
    for (const m of maths) {
      try { m.replaceChildren(window.MathJax.tex2svg(m.dataset.tex, { display: m.classList.contains('display') }).querySelector('svg')); } catch { /* left as source */ }
    }
  }).catch(() => {});
}
