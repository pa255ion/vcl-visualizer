// MathJax (TeX → SVG), loaded from the CDN on first use. Shared by the board's
// `tex` (text.js) and the Markdown documents (markdown.js).
let mathjax;
export function loadMathJax() {
  if (mathjax) return mathjax;
  mathjax = new Promise((resolve, reject) => {
    window.MathJax = { svg: { fontCache: 'none' }, startup: { typeset: false } };
    const s = document.createElement('script');
    s.src = 'https://cdn.jsdelivr.net/npm/mathjax@3.2.2/es5/tex-svg.js';
    s.async = true;
    s.onload = () => window.MathJax.startup.promise.then(resolve, reject);
    s.onerror = () => reject(new Error('could not load MathJax'));
    document.head.appendChild(s);
  });
  return mathjax;
}
