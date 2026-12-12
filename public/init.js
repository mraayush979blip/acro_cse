// Acropolis AMS — App Initialization Script
// Extracted from index.html to allow strict Content-Security-Policy (no unsafe-inline)

// --- Automatic Self-Healing Cache & Service Worker Purge for All Old Users ---
// Bump PURGE_VERSION whenever every user must drop their old cached app + data.
// Login (ams_current_user / Supabase session) and the selected year are kept.
(function () {
  var PURGE_VERSION = 'sw_purge_nov30_v5_perf';
  var lastPurge = null;
  try { lastPurge = localStorage.getItem('acro_sw_purge_ver'); } catch (e) {}
  if (lastPurge === PURGE_VERSION) return;

  var hadController = Boolean(navigator.serviceWorker && navigator.serviceWorker.controller);

  // Drop old cached app data (branches, subjects, rosters...) so it is refetched fresh.
  try {
    var drop = [];
    for (var i = 0; i < sessionStorage.length; i++) {
      var k = sessionStorage.key(i);
      if (k && k.indexOf('acro_cache_') === 0) drop.push(k);
    }
    for (var d = 0; d < drop.length; d++) sessionStorage.removeItem(drop[d]);
  } catch (e) {}

  var tasks = [];
  if ('serviceWorker' in navigator) {
    tasks.push(navigator.serviceWorker.getRegistrations().then(function (regs) {
      return Promise.all(regs.map(function (r) { return r.unregister(); }));
    }).catch(function () {}));
  }
  if ('caches' in window) {
    tasks.push(caches.keys().then(function (names) {
      return Promise.all(names.map(function (n) { return caches.delete(n); }));
    }).catch(function () {}));
  }

  // Wait for the purge to actually finish (max 3s) before marking done / reloading.
  var timeout = new Promise(function (res) { setTimeout(res, 3000); });
  Promise.race([Promise.all(tasks), timeout]).then(function () {
    try { localStorage.setItem('acro_sw_purge_ver', PURGE_VERSION); } catch (e) {}
    // Old service worker served this page — reload once to get the fresh build from the network.
    if (hadController) window.location.reload();
  });
})();

// --- Pick up new deployments for users who keep the app open all day ---
// Checks for a new service worker when the app regains focus. When a new version
// takes over, we reload ONLY while the app is in the background (or right when it
// comes back), so a teacher is never reloaded in the middle of marking attendance.
(function () {
  if (!('serviceWorker' in navigator)) return;
  var hadController = Boolean(navigator.serviceWorker.controller);
  var pendingReload = false;
  var reloaded = false;

  function safeReload() {
    if (reloaded) return;
    reloaded = true;
    window.location.reload();
  }

  navigator.serviceWorker.addEventListener('controllerchange', function () {
    if (!hadController) { hadController = true; return; } // first install, not an update
    if (document.visibilityState === 'hidden') safeReload();
    else pendingReload = true;
  });

  var lastCheck = 0;
  document.addEventListener('visibilitychange', function () {
    if (document.visibilityState === 'hidden' && pendingReload) { safeReload(); return; }
    if (document.visibilityState !== 'visible') return;
    if (pendingReload) { safeReload(); return; }
    var now = Date.now();
    if (now - lastCheck < 60000) return; // at most once a minute
    lastCheck = now;
    navigator.serviceWorker.getRegistration().then(function (reg) {
      if (reg) reg.update().catch(function () {});
    }).catch(function () {});
  });
})();

// Capture PWA Install Prompt as early as possible
window.addEventListener('beforeinstallprompt', function (e) {
  console.log('PWA: beforeinstallprompt captured globally');
  e.preventDefault();
  window.deferredPrompt = e;
  // Notify React if it's already listening
  window.dispatchEvent(new CustomEvent('pwa-prompt-captured'));
});

// Fail-safe logic: show recovery UI if React doesn't mount within 10 seconds
(function () {
  var checkDelay = 10000;
  function setupObserver() {
    var root = document.getElementById('root');
    var recovery = document.getElementById('mount-recovery');
    var splash = document.getElementById('initial-splash');

    // Buttons are wired here because the CSP (script-src 'self') blocks inline onclick.
    var forceBtn = document.getElementById('recovery-force-update');
    var waitBtn = document.getElementById('recovery-wait');
    if (forceBtn) forceBtn.addEventListener('click', forceAppUpdate);
    if (waitBtn) waitBtn.addEventListener('click', function () {
      if (recovery) recovery.style.display = 'none';
    });

    // #root starts with hidden SEO markup, so "mounted" means React replaced it,
    // not that #root is non-empty.
    function isMounted() {
      return root && !root.querySelector('main[aria-hidden="true"]') && root.innerHTML !== '';
    }

    var timeoutId = setTimeout(function () {
      if (!isMounted()) {
        if (recovery) recovery.style.display = 'flex';
      }
    }, checkDelay);

    if (root) {
      var observer = new MutationObserver(function () {
        if (isMounted()) {
          if (splash) {
            splash.style.opacity = '0';
            setTimeout(function () { splash.remove(); }, 500);
          }
          if (recovery) recovery.style.display = 'none';
          clearTimeout(timeoutId);
          observer.disconnect();
        }
      });
      observer.observe(root, { childList: true });
    }
  }

  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', setupObserver);
  } else {
    setupObserver();
  }
})();

// Force update: clears SW, cache, session/local storage and hard reloads
function forceAppUpdate() {
  try {
    if ('serviceWorker' in navigator) {
      navigator.serviceWorker.getRegistrations().then(function (registrations) {
        for (var i = 0; i < registrations.length; i++) registrations[i].unregister();
      });
    }
    sessionStorage.clear();
    localStorage.clear();
    if ('caches' in window) {
      caches.keys().then(function (names) {
        for (var i = 0; i < names.length; i++) caches.delete(names[i]);
      });
    }
  } catch (e) {}
  window.location.href = window.location.origin + window.location.pathname + '?refresh=' + Date.now();
}
