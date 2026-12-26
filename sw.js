// Service worker: makes the site installable and fast.
// Site files: network first (always fresh when online), cache as offline fallback.
// Libraries & fonts from CDNs: served from cache, refreshed in the background.
// Supabase data requests are never cached.
const CACHE = 'inv-v229';
const SHELL = ['./', 'index.html', 'css/styles.css', 'css/real.css', 'css/fit.css', 'js/app.js', 'js/i18n.js', 'js/config.js', 'js/xlsx.js', 'js/row-colors.js', 'js/import.js', 'js/rfq-art.js', 'js/perms.js',
  'quote.html', 'css/quote.css', 'js/quote.js',
  'assets/logo.svg', 'assets/logo-light.svg', 'assets/logo-mark.svg', 'assets/icon-192.png', 'manifest.webmanifest'];

self.addEventListener('install', (e) => {
  e.waitUntil(caches.open(CACHE).then((c) => c.addAll(SHELL)).then(() => self.skipWaiting()));
});
self.addEventListener('activate', (e) => {
  e.waitUntil(caches.keys().then((keys) => Promise.all(keys.filter((k) => k !== CACHE).map((k) => caches.delete(k))))
    .then(() => self.clients.claim()));
});
self.addEventListener('fetch', (e) => {
  const req = e.request;
  if (req.method !== 'GET') return;
  const url = new URL(req.url);
  if (url.hostname.endsWith('supabase.co') || url.hostname.endsWith('supabase.in')) return;

  if (url.origin === location.origin) {
    e.respondWith(fetch(req, { cache: 'no-cache' }).then((res) => {  // always check for a newer version
      if (res.ok) { const copy = res.clone(); caches.open(CACHE).then((c) => c.put(req, copy)); }
      return res;
    }).catch(() => caches.match(req).then((r) => r || caches.match('index.html'))));
    return;
  }
  if (/cdn\.jsdelivr\.net|fonts\.(googleapis|gstatic)\.com/.test(url.hostname)) {
    e.respondWith(caches.match(req).then((cached) => {
      const net = fetch(req).then((res) => {
        if (res.ok || res.type === 'opaque') { const copy = res.clone(); caches.open(CACHE).then((c) => c.put(req, copy)); }
        return res;
      }).catch(() => cached);
      return cached || net;
    }));
  }
});

// Web Push: an alert sent by the server while the site is closed (supabase/functions/push-send)
self.addEventListener('push', (e) => {
  let n = {};
  try { n = e.data.json(); } catch { /* empty message */ }
  e.waitUntil((async () => {
    // Site open in front: the page already shows the alert itself. Safari must always show one.
    if (!n.always && /Chrome\/|Firefox\//.test(self.navigator.userAgent)) {
      const wins = await self.clients.matchAll({ type: 'window' });
      if (wins.some((w) => w.visibilityState === 'visible')) return;
    }
    await self.registration.showNotification(n.title || 'الإنماء والبناء', { body: n.body || '', icon: 'assets/icon-192.png',
      badge: 'assets/icon-192.png', tag: n.tag, data: { link: n.link || '#/dashboard' }, dir: n.lang === 'en' ? 'ltr' : 'rtl', lang: n.lang || 'ar' });
  })());
});

// Tapping a device notification opens the related page in the app
self.addEventListener('notificationclick', (e) => {
  e.notification.close();
  const link = (e.notification.data && e.notification.data.link) || '#/dashboard';
  const target = new URL(self.registration.scope + 'index.html' + link).href;
  e.waitUntil(self.clients.matchAll({ type: 'window', includeUncontrolled: true }).then((wins) => {
    for (const w of wins) {
      if (w.url.startsWith(self.registration.scope)) { w.focus(); return w.navigate ? w.navigate(target) : null; }
    }
    return self.clients.openWindow(target);
  }));
});
