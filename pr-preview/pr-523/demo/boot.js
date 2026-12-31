// boot.js
// Cross-origin isolation + single-tab profile lock bootstrapper for the AfterTalk
// browser virtual LAN demo.
//
// 1. Applies Light/Dark Platinum theme immediately so any boot/lock dialog matches
//    the browser/OS `prefers-color-scheme` before desktop modules load.
// 2. Ensures COOP/COEP isolation (`SharedArrayBuffer` for Classic Mac emulators)
//    via `./sw.js` when served without native headers (e.g. GitHub Pages).
// 3. Acquires the exclusive Web Lock (`profile-lock.mjs`) BEFORE importing
//    `desktop.mjs`, WASM, or any emulator — a blocked tab imports zero desktop
//    or WASM modules until handed off via "Open Here".

(() => {
  const script = document.currentScript;
  const base = script && script.src ? script.src : document.baseURI;
  const swUrl = new URL('./sw.js', base).href;
  const profileLockUrl = new URL('./profile-lock.mjs', base).href;
  const desktopUrl = new URL('./desktop.mjs', base).href;
  const RELOAD_FLAG = 'aftertalk.demo.coiReloaded';

  const setStatus = (msg) => {
    const el = document.getElementById('boot-status');
    if (el) el.textContent = msg;
  };

  // Sync Platinum Light/Dark theme early so the single-tab lock dialog matches
  // system appearance before `desktop.mjs` is even imported.
  const darkQuery = window.matchMedia?.('(prefers-color-scheme: dark)');
  const applyEarlyTheme = (isDark) => {
    document.documentElement.dataset.theme = isDark ? 'dark' : 'light';
    for (const img of document.querySelectorAll('img[data-light-src][data-dark-src]')) {
      img.src = isDark ? img.dataset.darkSrc : img.dataset.lightSrc;
    }
  };
  applyEarlyTheme(Boolean(darkQuery?.matches));
  darkQuery?.addEventListener?.('change', (e) => applyEarlyTheme(Boolean(e.matches)));

  async function ensureCrossOriginIsolation() {
    if (window.crossOriginIsolated) {
      sessionStorage.removeItem(RELOAD_FLAG);
      return true;
    }

    const sw = navigator.serviceWorker;
    if (sw && window.isSecureContext) {
      try {
        setStatus('Enabling SharedArrayBuffer isolation for Classic Mac emulators...');
        const reg = await sw.register(swUrl, { updateViaCache: 'none' });
        const ours = () => !!(sw.controller && sw.controller.scriptURL === swUrl);
        if (!ours()) {
          if (!(reg.active && !reg.installing && !reg.waiting)) {
            await new Promise((resolve) => {
              const done = () => {
                sw.removeEventListener('controllerchange', onChange);
                resolve();
              };
              const onChange = () => { if (ours()) done(); };
              sw.addEventListener('controllerchange', onChange);
              if (ours()) done();
              setTimeout(done, 4000);
            });
          }
        }
        if (!window.crossOriginIsolated && !sessionStorage.getItem(RELOAD_FLAG)) {
          sessionStorage.setItem(RELOAD_FLAG, '1');
          location.reload();
          return false;
        }
      } catch (err) {
        console.warn('[AfterTalk Demo] COOP/COEP service worker registration failed:', err);
      }
    }

    sessionStorage.removeItem(RELOAD_FLAG);
    return true;
  }

  async function run() {
    const isolated = await ensureCrossOriginIsolation();
    if (!isolated) return;

    const { enterBrowserProfile, resolveProfileConfig } = await import(profileLockUrl);
    const profileConfig = resolveProfileConfig(location.search);
    const profileState = {
      profileId: profileConfig.profileId,
      lockName: profileConfig.lockName,
      dbName: profileConfig.dbName,
      ephemeral: profileConfig.ephemeral,
      state: 'acquiring',
    };
    window.afterTalkProfile = profileState;

    const profileOwnership = await enterBrowserProfile({
      profileConfig,
      onStateChange(nextState) {
        profileState.state = nextState;
      },
    });

    window.__AFTERTALK_BOOT_JS__ = true;
    const { bootDesktop } = await import(desktopUrl);
    await bootDesktop({ profileOwnership, profileConfig });
  }

  run().catch((err) => {
    console.error('[AfterTalk Demo Boot Error]', err);
    const title = document.getElementById('boot-title');
    if (title) title.textContent = 'AfterTalk Demo Failed to Start';
    setStatus(String(err?.message || err));
  });
})();
