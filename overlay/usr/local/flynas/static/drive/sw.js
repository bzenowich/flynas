// Drive service worker: app shell cache (network first, cache when
// offline) and the Web Share Target (POST share-target from manifest.json).
// API and content (/drive/v1, /drive/api) are never cached or touched.
const VERSION = 'drive-shell-v1';
const SHELL = ['./', 'index.html', 'app.css', 'manifest.json', 'icon.svg', 'icon-192.png', 'icon-512.png', 'chunker.wasm',
    'js/app.js', 'js/api.js', 'js/upload.js', 'js/idb.js', 'js/thumbs.js', 'js/preview.js', 'js/md.js', 'js/chunker.js', 'js/chunk-worker.js'];

self.addEventListener('install', (ev) => {
    ev.waitUntil(caches.open(VERSION).then(c => c.addAll(SHELL)).then(() => self.skipWaiting()));
});
self.addEventListener('activate', (ev) => {
    ev.waitUntil(caches.keys().then(ks => Promise.all(ks.filter(k => k.startsWith('drive-shell-') && k !== VERSION).map(k => caches.delete(k))))
        .then(() => self.clients.claim()));
});

function idbPut(value) {
    return new Promise((ok, fail) => {
        const r = indexedDB.open('flynas-drive', 1);
        r.onupgradeneeded = () => {
            const db = r.result;
            if (!db.objectStoreNames.contains('queue')) db.createObjectStore('queue', { keyPath: 'key' });
            if (!db.objectStoreNames.contains('share')) db.createObjectStore('share', { keyPath: 'key' });
        };
        r.onerror = () => fail(r.error);
        r.onsuccess = () => {
            const t = r.result.transaction('share', 'readwrite');
            t.objectStore('share').put(value);
            t.oncomplete = () => { r.result.close(); ok(); };
            t.onerror = () => fail(t.error);
        };
    });
}

async function shareTarget(req) {
    const fd = await req.formData();
    const files = fd.getAll('files').filter(f => f && typeof f === 'object' && f.size >= 0);
    await idbPut({ key: `${Date.now()}-${Math.random().toString(36).slice(2)}`, files,
        title: fd.get('title') || '', text: fd.get('text') || '', url: fd.get('url') || '' });
    return Response.redirect(new URL('./?share=1', self.registration.scope).href, 303);
}

self.addEventListener('fetch', (ev) => {
    const req = ev.request;
    const url = new URL(req.url);
    if (url.origin !== location.origin) return;
    const scope = new URL(self.registration.scope).pathname;
    if (!url.pathname.startsWith(scope)) return;
    if (url.pathname.startsWith('/drive/v1/') || url.pathname.startsWith('/drive/api/')) return;
    if (req.method === 'POST' && url.pathname === scope + 'share-target') { ev.respondWith(shareTarget(req)); return; }
    if (req.method !== 'GET') return;
    ev.respondWith((async () => {
        try {
            const res = await fetch(req);
            if (res.ok && res.type === 'basic') { const copy = res.clone(); caches.open(VERSION).then(c => c.put(req, copy)); }
            return res;
        } catch (e) {
            const hit = await caches.match(req, { ignoreSearch: req.mode === 'navigate' });
            if (hit) return hit;
            if (req.mode === 'navigate') { const shell = await caches.match('index.html', { ignoreSearch: true }) || await caches.match(scope); if (shell) return shell; }
            throw e;
        }
    })());
});
