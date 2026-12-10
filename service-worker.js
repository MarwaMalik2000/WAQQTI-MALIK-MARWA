/* ============================================================
   WAQQTI — service-worker.js  (PWA)
   Stratégie : network-first, avec repli sur le cache hors-ligne.
   IMPORTANT : on N'INTERCEPTE JAMAIS les appels Supabase
   (données temps réel : rendez-vous, dispos…). Ils passent direct au réseau.
   L'agenda hors connexion du gérant garde ses données lui-même
   (assets/agenda-local.js) ; ici on garde seulement la page et ses scripts,
   y compris les bibliothèques chargées depuis un CDN.
   À enregistrer en chemin ABSOLU : navigator.serviceWorker.register('/service-worker.js')
   ============================================================ */
var CACHE = 'waqqti-v7';

// Coquille de l'app mise en cache à l'installation (ajuste si besoin).
var PRECACHE = [
  '/',
  '/manifest.json',
  '/client/salon',
  '/pro/dashboard',
  '/assets/logo.svg'
];

// Bibliothèques externes indispensables à l'espace gérant hors connexion
// (supabase-js, QR code, polices) : réponse en cache d'abord, mise à jour en fond.
var CDN = ['cdn.jsdelivr.net', 'cdnjs.cloudflare.com', 'fonts.googleapis.com', 'fonts.gstatic.com'];

self.addEventListener('install', function (event) {
  event.waitUntil(
    caches.open(CACHE).then(function (cache) {
      // addAll échoue si une seule URL est absente → on tolère les manquants
      return Promise.allSettled(PRECACHE.map(function (u) { return cache.add(u); }));
    }).then(function () { return self.skipWaiting(); })
  );
});

self.addEventListener('activate', function (event) {
  event.waitUntil(
    caches.keys().then(function (keys) {
      return Promise.all(keys.map(function (k) {
        if (k !== CACHE) return caches.delete(k);
      }));
    }).then(function () { return self.clients.claim(); })
  );
});

self.addEventListener('fetch', function (event) {
  var req = event.request;
  var url = new URL(req.url);

  if (req.method !== 'GET') return;

  // CDN : cache d'abord (fichiers versionnés), rafraîchi en arrière-plan
  if (CDN.indexOf(url.hostname) !== -1) {
    event.respondWith(
      caches.open(CACHE).then(function (c) {
        return c.match(req).then(function (cached) {
          var reseau = fetch(req).then(function (res) {
            if (res && (res.ok || res.type === 'opaque')) c.put(req, res.clone());
            return res;
          }).catch(function () { return cached; });
          return cached || reseau;
        });
      })
    );
    return;
  }

  // Ne toucher qu'aux GET same-origin
  if (url.origin !== self.location.origin) return;

  // Exclure explicitement Supabase et toute API externe (sécurité + fraîcheur)
  if (url.hostname.indexOf('supabase') !== -1 ||
      url.hostname.indexOf('supabase.co') !== -1) {
    return; // laisse passer au réseau sans interception
  }

  // network-first : réseau d'abord, cache en secours
  event.respondWith(
    fetch(req).then(function (res) {
      if (res && res.status === 200 && res.type === 'basic') {
        var copy = res.clone();
        caches.open(CACHE).then(function (c) { c.put(req, copy); });
      }
      return res;
    }).catch(function () {
      return caches.match(req).then(function (cached) {
        if (cached) return cached;
        // Espace gérant ouvert sans internet (/pro/dashboard, /pro/dashboard.html…)
        if (req.mode === 'navigate' && url.pathname.indexOf('/pro/') === 0) {
          return caches.match('/pro/dashboard').then(function (d) { return d || caches.match('/'); });
        }
        return caches.match('/');
      });
    })
  );
});

/* ============================================================
   NOTIFICATIONS PUSH (gérant) — reçues même application fermée
   ============================================================ */
self.addEventListener('push', function (event) {
  var data = {};
  try { data = event.data ? event.data.json() : {}; } catch (e) { data = { title: 'Waqqti', body: (event.data && event.data.text()) || '' }; }
  var title = data.title || 'Waqqti';
  var options = {
    body: data.body || '',
    icon: '/assets/logo.svg',
    badge: '/assets/logo.svg',
    tag: data.tag || 'waqqti-rdv',
    data: { url: data.url || '/pro/dashboard' },
    vibrate: [120, 60, 120]
  };
  event.waitUntil(self.registration.showNotification(title, options));
});

self.addEventListener('notificationclick', function (event) {
  event.notification.close();
  var url = (event.notification.data && event.notification.data.url) || '/pro/dashboard';
  event.waitUntil(
    self.clients.matchAll({ type: 'window', includeUncontrolled: true }).then(function (list) {
      for (var i = 0; i < list.length; i++) {
        if (list[i].url.indexOf(url) !== -1 && 'focus' in list[i]) return list[i].focus();
      }
      if (self.clients.openWindow) return self.clients.openWindow(url);
    })
  );
});
