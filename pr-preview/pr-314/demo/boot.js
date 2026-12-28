// boot.js
// Cross-origin isolation bootstrapper for the AfterTalk browser virtual LAN demo.
//
// - When served with native COOP/COEP headers (local dev server, Cloudflare Pages,
//   R2 Worker), `window.crossOriginIsolated` is already true -> boots immediately
//   with zero reload.
// - When served from GitHub Pages (no native COOP/COEP headers), registers `./sw.js`,
//   waits for activation/claim, and performs a single guarded reload so
//   `SharedArrayBuffer` works for Basilisk II / SheepShaver Workers.

(() => {
  const script = document.currentScript;
  const base = script && script.src ? script.src : document.baseURI;
  const swUrl = new URL('./sw.js', base).href;
  const desktopUrl = new URL('./desktop.mjs', base).href;
  const RELOAD_FLAG = 'aftertalk.demo.coiReloaded';

  const setStatus = (msg) => {
    const el = document.getElementById('boot-status');
    if (el) el.textContent = msg;
  };

  async function run() {
    if (window.crossOriginIsolated) {
      sessionStorage.removeItem(RELOAD_FLAG);
      await import(desktopUrl);
      return;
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
          return;
        }
      } catch (err) {
        console.warn('[AfterTalk Demo] COOP/COEP service worker registration failed:', err);
      }
    }

    sessionStorage.removeItem(RELOAD_FLAG);
    await import(desktopUrl);
  }

  run().catch((err) => {
    console.error('[AfterTalk Demo Boot Error]', err);
    const title = document.getElementById('boot-title');
    if (title) title.textContent = 'AfterTalk Demo Failed to Start';
    setStatus(String(err?.message || err));
  });
})();
