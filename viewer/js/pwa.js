// Installable app: the service worker (sw.js), which also keeps what this page
// already loaded so it works offline next time. Only in a secure context
// (https, or localhost), as browsers require.
export function registerApp() {
  if (!('serviceWorker' in navigator) || !isSecureContext) return;
  // Not inside VCL Desktop (Qt WebEngine): it is always online there, and a worker
  // left from an earlier run can leave its tabs blank.
  if (/QtWebEngine/.test(navigator.userAgent)) {
    navigator.serviceWorker.getRegistrations().then((rs) => rs.forEach((r) => r.unregister())).catch(() => {});
    return;
  }
  navigator.serviceWorker.register(new URL('../sw.js', import.meta.url), { scope: new URL('../', import.meta.url).pathname })
    .then(() => navigator.serviceWorker.ready)
    .then((reg) => {
      const urls = performance.getEntriesByType('resource').map((r) => r.name);
      reg.active?.postMessage({ cache: [location.href, ...urls] });
    })
    .catch(() => {});
}
