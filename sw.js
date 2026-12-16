// YourBeat service worker: offline app shell + cross-origin isolation headers
// (needed for multi-threaded CPU separation via SharedArrayBuffer).
const SHELL = 'yourbeat-shell-v1';
const FILES = ['./', 'index.html', 'styles.css', 'app.js', 'db.js', 'player.worklet.js', 'separator.worker.js',
  'manifest.webmanifest', 'icons/icon-192.png', 'icons/icon-512.png', 'icons/apple-touch-icon.png',
  'vendor/ort/ort.webgpu.min.mjs', 'vendor/ort/ort-wasm-simd-threaded.asyncify.mjs', 'vendor/ort/ort-wasm-simd-threaded.asyncify.wasm'];

self.addEventListener('install', (e) => {
  e.waitUntil(caches.open(SHELL).then((c) => c.addAll(FILES)).then(() => self.skipWaiting()));
});
self.addEventListener('activate', (e) => {
  e.waitUntil((async () => {
    for (const k of await caches.keys()) if (k.startsWith('yourbeat-shell-') && k !== SHELL) await caches.delete(k);
    await self.clients.claim();
  })());
});

function isolate(res) {
  if (!res || res.status === 0) return res;
  const h = new Headers(res.headers);
  h.set('Cross-Origin-Opener-Policy', 'same-origin');
  h.set('Cross-Origin-Embedder-Policy', 'require-corp');
  h.set('Cross-Origin-Resource-Policy', 'same-origin');
  return new Response(res.body, { status: res.status, statusText: res.statusText, headers: h });
}

self.addEventListener('fetch', (e) => {
  const url = new URL(e.request.url);
  if (url.origin !== location.origin || e.request.method !== 'GET') return;
  e.respondWith((async () => {
    const cache = await caches.open(SHELL);
    const key = url.pathname.endsWith('/') ? url.pathname + 'index.html' : url.pathname;
    try {
      const res = await fetch(e.request, { cache: 'no-cache' });
      if (res.ok) cache.put(key, res.clone());
      return isolate(res);
    } catch {
      const hit = (await cache.match(key)) || (await cache.match(e.request, { ignoreSearch: true }));
      return isolate(hit || Response.error());
    }
  })());
});
