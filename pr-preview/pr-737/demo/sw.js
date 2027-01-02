// sw.js
// Minimal COOP/COEP cross-origin isolation Service Worker shim for static hosts
// (such as GitHub Pages) that cannot emit `Cross-Origin-Opener-Policy: same-origin`
// and `Cross-Origin-Embedder-Policy: require-corp` response headers natively.
// Adapted from Yore's `sw.js` isolation pattern.

self.addEventListener('install', () => {
  self.skipWaiting();
});

self.addEventListener('activate', (event) => {
  event.waitUntil(self.clients.claim());
});

function withIsolationHeaders(res) {
  if (!res || res.status === 0 || res.type === 'opaqueredirect') return res;
  const headers = new Headers(res.headers);
  headers.set('Cross-Origin-Opener-Policy', 'same-origin');
  headers.set('Cross-Origin-Embedder-Policy', 'require-corp');
  headers.set('Cross-Origin-Resource-Policy', 'cross-origin');
  return new Response(res.body, {
    status: res.status,
    statusText: res.statusText,
    headers,
  });
}

self.addEventListener('fetch', (event) => {
  const req = event.request;
  if (req.method !== 'GET') return;
  const url = new URL(req.url);
  if (url.origin !== self.location.origin) return;

  // Disks and pictures can come from the cache. Scripts and programs keep their names in every
  // version and only work together, so the browser has to ask for those each time.
  const isImmutableAsset = /\.(rom|dsk|img|ttf|png)$/i.test(url.pathname);
  const fetchPromise = isImmutableAsset
    ? fetch(req)
    : fetch(req, { cache: 'no-cache' });

  event.respondWith(fetchPromise.then(withIsolationHeaders));
});
