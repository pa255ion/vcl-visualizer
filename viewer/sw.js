// The installed app's service worker: network first, the cache when offline.
// Every page and file it fetches (and the CDN's three.js and MathJax) is kept, so
// lessons already seen open without a connection. The live parts of a server
// (the scene, questions, the tutor, the headset) always go to the network.
const CACHE = 'vcl-v1';
const LIVE = /\/(scene|vcl|ask|status|answer|tutor|quest\/|library\/index\.json|assets\/index\.json)/;
const CDN = /^https:\/\/cdn\.jsdelivr\.net\//;

self.addEventListener('install', (e) => {
  self.skipWaiting();
  e.waitUntil((async () => {
    const c = await caches.open(CACHE);
    await c.addAll(['./', 'index.html', 'home.html', 'style.css', 'manifest.webmanifest', 'icons/icon-192.png', 'icons/icon-512.png'].map((u) => new Request(u, { cache: 'reload' }))).catch(() => {});
    // The built-in lessons, so any of them opens offline.
    try {
      const list = await (await fetch('lessons/index.json', { cache: 'reload' })).json();
      await c.put('lessons/index.json', new Response(JSON.stringify(list), { headers: { 'content-type': 'application/json' } }));
      await Promise.all(list.map((l) => c.add(`lessons/${l.file}`).catch(() => {})));
    } catch {}
  })());
});

self.addEventListener('activate', (e) => {
  e.waitUntil((async () => {
    for (const k of await caches.keys()) if (k !== CACHE) await caches.delete(k);
    await self.clients.claim();
  })());
});

// The page sends what it loaded before this worker took over (its scripts, wasm…).
self.addEventListener('message', (e) => {
  const urls = (e.data?.cache ?? []).filter((u) => keep(new URL(u)));
  e.waitUntil?.(caches.open(CACHE).then((c) => Promise.all(urls.map((u) => c.add(u).catch(() => {})))));
});

function keep(url) {
  if (CDN.test(url.href)) return true;
  return url.origin === self.location.origin && !LIVE.test(url.pathname);
}

self.addEventListener('fetch', (e) => {
  const req = e.request;
  if (req.method !== 'GET') return;
  const url = new URL(req.url);
  if (!keep(url)) return; // live: straight to the network
  e.respondWith((async () => {
    try {
      const res = await fetch(req);
      if (res.ok || res.type === 'opaque') {
        const copy = res.clone();
        caches.open(CACHE).then((c) => c.put(req, copy)).catch(() => {});
      }
      return res;
    } catch (err) {
      const hit = await caches.match(req, { ignoreSearch: url.pathname.endsWith('.html') || url.pathname.endsWith('/') });
      if (hit) return hit;
      throw err;
    }
  })());
});
