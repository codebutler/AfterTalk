#!/usr/bin/env node
// verify-demo.mjs
// Automated headless Chromium (CDP) end-to-end verification for the AfterTalk
// browser virtual AppleTalk LAN demo (`AfterTalkGUI.wasm` + live Basilisk II
// System 7.5.5 over the pure-JS L2 learning Ethernet switch).
//
// Zero external npm dependencies (Node 22+ built-in WebSocket + http + child_process).
//
// Usage:
//   node scripts/wasm/demo/verify-demo.mjs [dist-dir] [shots-dir]

import { spawn } from 'node:child_process';
import fs from 'node:fs';
import http from 'node:http';
import path from 'node:path';

const distDir = path.resolve(process.argv[2] || '.build-wasm-demo/dist');
const shotsDir = path.resolve(process.argv[3] || '/tmp/aftertalk-wasm-demo-shots');
fs.mkdirSync(shotsDir, { recursive: true });

const MIME = {
  '.html': 'text/html; charset=utf-8',
  '.js': 'application/javascript; charset=utf-8',
  '.mjs': 'application/javascript; charset=utf-8',
  '.css': 'text/css; charset=utf-8',
  '.json': 'application/json; charset=utf-8',
  '.wasm': 'application/wasm',
  '.png': 'image/png',
  '.ttf': 'font/ttf',
  '.rom': 'application/octet-stream',
  '.dsk': 'application/octet-stream',
  '.hda': 'application/octet-stream',
  '.bin': 'application/octet-stream',
  '.img': 'application/octet-stream',
};

function findChrome() {
  const candidates = [
    process.env.CHROME_PATH,
    '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
    '/Applications/Chromium.app/Contents/MacOS/Chromium',
    '/usr/bin/chromium',
    '/usr/bin/chromium-browser',
    '/usr/bin/google-chrome',
  ].filter(Boolean);
  for (const p of candidates) {
    if (fs.existsSync(p)) return p;
  }
  if (fs.existsSync('/ms-playwright')) {
    for (const entry of fs.readdirSync('/ms-playwright')) {
      if (entry.startsWith('chromium-')) {
        const p = path.join('/ms-playwright', entry, 'chrome-linux', 'chrome');
        if (fs.existsSync(p)) return p;
      }
    }
  }
  throw new Error('Could not find Chromium/Chrome binary; set CHROME_PATH');
}

function startIsolatedServer(rootDir) {
  return new Promise((resolve, reject) => {
    const server = http.createServer((req, res) => {
      const urlPath = decodeURIComponent((req.url || '/').split('?')[0]);
      const rel = urlPath === '/' ? 'index.html' : urlPath.replace(/^\/+/, '');
      const full = path.resolve(rootDir, rel);
      if (!full.startsWith(rootDir) || !fs.existsSync(full) || fs.statSync(full).isDirectory()) {
        res.writeHead(404);
        res.end('Not found');
        return;
      }
      const stat = fs.statSync(full);
      const ext = path.extname(full).toLowerCase();
      res.writeHead(200, {
        'Content-Type': MIME[ext] || 'application/octet-stream',
        'Content-Length': String(stat.size),
        'Cache-Control': 'no-store',
        'Cross-Origin-Opener-Policy': 'same-origin',
        'Cross-Origin-Embedder-Policy': 'require-corp',
        'Cross-Origin-Resource-Policy': 'cross-origin',
      });
      fs.createReadStream(full).pipe(res);
    });
    server.on('error', reject);
    server.listen(0, '127.0.0.1', () => {
      resolve({ server, port: server.address().port });
    });
  });
}

class CDPClient {
  constructor(wsUrl) {
    this.ws = new WebSocket(wsUrl);
    this.nextId = 1;
    this.pending = new Map();
    this.handlers = new Map();
    this.ready = new Promise((resolve, reject) => {
      this.ws.addEventListener('open', resolve);
      this.ws.addEventListener('error', reject);
    });
    this.ws.addEventListener('message', (ev) => {
      const msg = JSON.parse(typeof ev.data === 'string' ? ev.data : ev.data.toString());
      if (msg.id && this.pending.has(msg.id)) {
        const { resolve, reject } = this.pending.get(msg.id);
        this.pending.delete(msg.id);
        if (msg.error) reject(new Error(`CDP ${msg.error.code}: ${msg.error.message}`));
        else resolve(msg.result);
      } else if (msg.method) {
        const list = this.handlers.get(msg.method);
        if (list) for (const fn of list) fn(msg.params);
      }
    });
  }
  on(method, fn) {
    if (!this.handlers.has(method)) this.handlers.set(method, []);
    this.handlers.get(method).push(fn);
  }
  send(method, params = {}) {
    const id = this.nextId++;
    return new Promise((resolve, reject) => {
      this.pending.set(id, { resolve, reject });
      this.ws.send(JSON.stringify({ id, method, params }));
    });
  }
  async eval(expression) {
    const res = await this.send('Runtime.evaluate', {
      expression,
      awaitPromise: true,
      returnByValue: true,
    });
    if (res.exceptionDetails) {
      throw new Error(`JS exception: ${res.exceptionDetails.text} ${res.exceptionDetails.exception?.description || ''}`);
    }
    return res.result?.value;
  }
  async screenshot(filePath) {
    const { data } = await this.send('Page.captureScreenshot', { format: 'png' });
    fs.writeFileSync(filePath, Buffer.from(data, 'base64'));
  }
  async doubleClick(x, y) {
    await this.send('Input.dispatchMouseEvent', { type: 'mouseMoved', x, y, buttons: 0 });
    await sleep(40);
    for (let c = 1; c <= 2; c++) {
      await this.send('Input.dispatchMouseEvent', {
        type: 'mousePressed', x, y, button: 'left', buttons: 1, clickCount: c,
      });
      await sleep(35);
      await this.send('Input.dispatchMouseEvent', {
        type: 'mouseReleased', x, y, button: 'left', buttons: 0, clickCount: c,
      });
      await sleep(50);
    }
  }
  close() {
    try { this.ws.close(); } catch {}
  }
}

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

async function waitFrames(cdp, count = 8) {
  await cdp.eval(`new Promise(r => {
    let n = ${count};
    function tick() { if (--n <= 0) r(); else requestAnimationFrame(tick); }
    requestAnimationFrame(tick);
  })`);
}

async function main() {
  const chromePath = findChrome();
  const { server, port } = await startIsolatedServer(distDir);
  const url = `http://127.0.0.1:${port}/?wisp=off&nonostr=1`;
  console.log(`==> Serving ${distDir} at ${url} (COOP/COEP enabled, ?wisp=off&nonostr=1 for deterministic offline CI)`);
  console.log(`==> Launching headless Chromium: ${chromePath}`);

  const chrome = spawn(chromePath, [
    '--headless=new',
    '--no-sandbox',
    '--disable-setuid-sandbox',
    '--disable-dev-shm-usage',
    '--disable-gpu-sandbox',
    '--use-gl=angle',
    '--use-angle=swiftshader',
    '--enable-webgl',
    '--ignore-gpu-blocklist',
    '--window-size=1440,900',
    '--remote-debugging-port=0',
    'about:blank',
  ], { stdio: ['ignore', 'pipe', 'pipe'] });

  let wsBrowserUrl = null;
  let chromeStderr = '';
  await new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error(`Timed out waiting for Chrome:\n${chromeStderr}`)), 20000);
    chrome.stderr.on('data', (chunk) => {
      const text = chunk.toString();
      chromeStderr += text;
      const m = text.match(/DevTools listening on (ws:\/\/[^\s]+)/);
      if (m && !wsBrowserUrl) {
        wsBrowserUrl = m[1];
        clearTimeout(timer);
        resolve();
      }
    });
    chrome.on('exit', (code) => {
      if (!wsBrowserUrl) {
        clearTimeout(timer);
        reject(new Error(`Chrome exited early (${code}):\n${chromeStderr}`));
      }
    });
  });

  const debugPort = new URL(wsBrowserUrl).port;
  const targets = await (await fetch(`http://127.0.0.1:${debugPort}/json/list`)).json();
  const pageTarget = targets.find((t) => t.type === 'page');
  if (!pageTarget) throw new Error('No page target found in Chrome');

  const cdp = new CDPClient(pageTarget.webSocketDebuggerUrl);
  await cdp.ready;

  const consoleErrors = [];
  const consoleLogs = [];
  const pageExceptions = [];
  const failedRequests = [];

  cdp.on('Runtime.consoleAPICalled', (p) => {
    const text = (p.args || []).map((a) => a.value ?? a.description ?? a.type).join(' ');
    consoleLogs.push(`[${p.type}] ${text}`);
    if (p.type === 'error') consoleErrors.push(text);
  });
  cdp.on('Runtime.exceptionThrown', (p) => {
    const text = p.exceptionDetails?.exception?.description || p.exceptionDetails?.text || JSON.stringify(p);
    pageExceptions.push(text);
  });
  cdp.on('Network.loadingFailed', (p) => {
    if (p.canceled) return;
    failedRequests.push(`${p.errorText} (${p.type})`);
  });

  try {
    await cdp.send('Runtime.enable');
    await cdp.send('Page.enable');
    await cdp.send('Network.enable');
    await cdp.send('Emulation.setDeviceMetricsOverride', {
      width: 1440,
      height: 900,
      deviceScaleFactor: 2,
      mobile: false,
    });
    async function setColorScheme(scheme) {
      await cdp.send('Emulation.setEmulatedMedia', {
        features: [{ name: 'prefers-color-scheme', value: scheme }],
      });
    }
    await setColorScheme('light');

    // Inject a browser WebMCP (`navigator.modelContext`) harness before document load
    // so AfterTalk's startup auto-registration is captured cleanly for end-to-end verification.
    await cdp.send('Page.addScriptToEvaluateOnNewDocument', {
      source: `
        (function() {
          const capturedTools = new Map();
          window.__webmcpCapturedTools = capturedTools;
          const modelContext = {
            registerTool(tool) {
              capturedTools.set(tool.name, tool);
              return { unregister() { capturedTools.delete(tool.name); } };
            },
            unregisterTool(name) {
              capturedTools.delete(name);
            },
          };
          try {
            Object.defineProperty(navigator, 'modelContext', {
              value: modelContext,
              configurable: true,
              enumerable: true,
            });
          } catch {
            navigator.modelContext = modelContext;
          }
        })();
      `,
    });

    await cdp.send('Page.navigate', { url });

    // 1. Wait for AfterTalkGUI.wasm to boot and acquire its EtherTalk Phase 2 address
    const t0 = Date.now();
    let atStatus = null;
    while (Date.now() - t0 < 60000) {
      const probe = await cdp.eval(`
        (function() {
          const title = document.getElementById('boot-title');
          const status = document.getElementById('boot-status');
          if (title && title.textContent.includes('Failed')) {
            return { error: status ? status.textContent.trim() : title.textContent.trim() };
          }
          if (!window.afterTalkDemo || !window.afterTalkDemo.isReady) return null;
          return {
            ready: true,
            coi: window.afterTalkDemo.crossOriginIsolated,
            stats: window.afterTalkDemo.getAfterTalkStats(),
            status: window.afterTalkDemo.getAfterTalkStatus(),
          };
        })()
      `);
      if (probe?.error) throw new Error(`Demo splash error: ${probe.error}`);
      if (probe?.ready && probe.status?.nodeAddress && probe.status?.serverRunning && probe.status?.printServer?.isRunning && probe.stats?.frameCount >= 20) {
        atStatus = probe;
        break;
      }
      await sleep(250);
    }
    if (!atStatus) {
      throw new Error(`Timed out waiting for AfterTalk EtherTalk node.\nConsole:\n${consoleLogs.join('\n')}`);
    }
    console.log('==> AfterTalk booted:', JSON.stringify(atStatus.status));
    if (!atStatus.coi) throw new Error('Expected crossOriginIsolated === true');

    // Verify desktop layout (no top bar, bottom taskbar + system tray, transparent overlay hit-test, self-filter)
    const overlayCheck = await cdp.eval(`
      (function() {
        const rects = window.afterTalkDemo.getAfterTalkWindowRects();
        const r0 = rects[0];
        const hitInside = r0 ? window.afterTalkDemo.afterTalkHitTest(r0.x + 40, r0.y + 40) : false;
        const hitEmpty = window.afterTalkDemo.afterTalkHitTest(1100, 400);
        const status = window.afterTalkDemo.getAfterTalkStatus();
        const stageRect = document.getElementById('desktop-stage')?.getBoundingClientRect();
        const taskbarRect = document.getElementById('taskbar')?.getBoundingClientRect();
        return {
          hasTopBar: Boolean(document.getElementById('top-bar')),
          hasThemeToggle: Boolean(document.getElementById('theme-toggle-btn')),
          hasTaskbar: Boolean(taskbarRect && taskbarRect.height >= 34),
          hasSerialTrayBtn: Boolean(document.getElementById('tray-serial-btn')),
          hasNetworkTrayBtn: Boolean(document.getElementById('tray-network-btn')),
          hasTrayBtn: Boolean(document.getElementById('tray-aftertalk-btn')),
          trayOrderOk: (() => {
            const s = document.getElementById('tray-serial-btn')?.getBoundingClientRect();
            const n = document.getElementById('tray-network-btn')?.getBoundingClientRect();
            const a = document.getElementById('tray-aftertalk-btn')?.getBoundingClientRect();
            const c = document.getElementById('tray-clock')?.getBoundingClientRect();
            return Boolean(s && n && a && c && s.left < n.left && n.left < a.left && a.left < c.left);
          })(),
          wispEnabledWithOptOut: Boolean(window.afterTalkDemo.wisp?.status?.().enabled),
          clockText: document.getElementById('tray-clock')?.textContent?.trim() || '',
          stageTop: stageRect ? Math.round(stageRect.top) : -1,
          theme: window.afterTalkDemo.getTheme(),
          rects,
          hitInside,
          hitEmpty,
          discoveredServers: status?.discoveredServers || [],
          printServer: status?.printServer || null,
          p2pRunning: Boolean(status?.p2pRunning),
          p2pBridgeRunning: Boolean(window.afterTalkDemo.getP2PSnapshot()?.running),
          sharedVolumes: status?.sharedVolumes || [],
          gsStartedAtBoot: window.afterTalkDemo.hasGhostscriptWorkerStarted(),
        };
      })()
    `);
    console.log('==> Overlay, taskbar & self-filter check:', JSON.stringify(overlayCheck));
    if (overlayCheck.hasTopBar) throw new Error('Expected #top-bar to be removed');
    if (overlayCheck.hasThemeToggle) throw new Error('Expected manual #theme-toggle-btn to be removed');
    if (!overlayCheck.hasTaskbar) throw new Error('Expected bottom #taskbar to be present');
    if (!overlayCheck.hasSerialTrayBtn) throw new Error('Expected #tray-serial-btn in system tray');
    if (!overlayCheck.hasNetworkTrayBtn) throw new Error('Expected #tray-network-btn in system tray');
    if (!overlayCheck.hasTrayBtn) throw new Error('Expected #tray-aftertalk-btn in system tray');
    if (!overlayCheck.trayOrderOk) throw new Error('Expected tray order [Serial] [Network] [AfterTalk] | [Clock]');
    if (overlayCheck.wispEnabledWithOptOut) throw new Error('Expected ?wisp=off to keep Wisp uplink disabled');
    if (overlayCheck.stageTop !== 0) throw new Error(`Expected #desktop-stage top === 0, got ${overlayCheck.stageTop}`);
    if (!overlayCheck.clockText || overlayCheck.clockText === '--:--') throw new Error('Expected live taskbar clock');
    if (!overlayCheck.hitInside) throw new Error('Expected afterTalkHitTest inside Chooser to be true');
    if (overlayCheck.hitEmpty) throw new Error('Expected afterTalkHitTest on empty desktop to be false');
    if (overlayCheck.discoveredServers.some((s) => s.object === 'AfterTalk')) {
      throw new Error('AfterTalk must NOT list its own server in its own AppleShare Chooser list');
    }
    if (!overlayCheck.printServer?.isRunning || overlayCheck.printServer?.printerName !== 'AfterTalk LaserWriter') {
      throw new Error(`Expected AfterTalk LaserWriter virtual print server auto-started, got ${JSON.stringify(overlayCheck.printServer)}`);
    }
    if (!overlayCheck.p2pRunning || !overlayCheck.p2pBridgeRunning) {
      throw new Error(`Expected browser P2P peering auto-started at boot (p2pRunning=${overlayCheck.p2pRunning}, p2pBridgeRunning=${overlayCheck.p2pBridgeRunning})`);
    }
    const defaultSharedVol = overlayCheck.sharedVolumes.find((v) => v.name === 'AfterTalk Shared');
    if (!defaultSharedVol || defaultSharedVol.p2pAudience !== 'public_ro') {
      throw new Error(`Expected AfterTalk Shared default p2pAudience === 'public_ro', got ${JSON.stringify(defaultSharedVol)}`);
    }
    if (overlayCheck.gsStartedAtBoot) {
      throw new Error('Expected Ghostscript WASM worker to be lazy-loaded (not started at boot)');
    }

    await setColorScheme('light');
    await waitFrames(cdp, 12);
    await cdp.screenshot(path.join(shotsDir, '01-desktop-initial-light.png'));
    console.log('==> Captured 01-desktop-initial-light.png');

    // 2. Confirm all 4 Classic Mac desktop icons are rendered, and ONLY System 7.5.5 auto-starts!
    const iconRail = await cdp.eval(`
      Array.from(document.querySelectorAll('#desktop-icons [data-icon-id]')).map((el) => el.dataset.iconId)
    `);
    console.log('==> Desktop icon rail:', JSON.stringify(iconRail));
    for (const expectedId of ['aftertalk', 'system-6.0.8', 'system-7.5.5', 'mac-os-8.1', 'mac-os-9.0.4']) {
      if (!iconRail.includes(expectedId)) {
        throw new Error(`Expected desktop icon "${expectedId}" in icon rail, got ${JSON.stringify(iconRail)}`);
      }
    }
    const autoBootWait = Date.now();
    let autoStarted = false;
    while (Date.now() - autoBootWait < 10000) {
      const m = await cdp.eval(`window.afterTalkDemo.getMachine('system-7.5.5')`);
      if (m && ['loading', 'booting', 'running'].includes(m.state)) {
        autoStarted = true;
        console.log(`==> Confirmed System 7.5.5 auto-booted on load without clicking (state=${m.state})`);
        break;
      }
      await sleep(150);
    }
    if (!autoStarted) {
      throw new Error('Expected System 7.5.5 (autoStart: true) to boot automatically on page load');
    }
    for (const onDemandId of ['system-6.0.8', 'mac-os-8.1', 'mac-os-9.0.4']) {
      const m = await cdp.eval(`window.afterTalkDemo.getMachine(${JSON.stringify(onDemandId)})`);
      if (m) {
        throw new Error(`Expected ${onDemandId} (autoStart: false) NOT to auto-boot on load, got state=${m.state}`);
      }
    }

    // 3. Wait for System 7.5.5 to finish booting & exchange live EtherTalk frames with AfterTalk!
    const bootStart = Date.now();
    let machineInfo = null;
    let swSnap = null;
    let capturedBootShot = false;
    while (Date.now() - bootStart < 90000) {
      const state = await cdp.eval(`
        (function() {
          const m = window.afterTalkDemo.getMachine('system-7.5.5');
          const sw = window.afterTalkDemo.getSwitchSnapshot();
          const st = window.afterTalkDemo.getAfterTalkStatus();
          return { m, sw, st };
        })()
      `);
      machineInfo = state.m;
      swSnap = state.sw;
      if (machineInfo?.state === 'error') {
        throw new Error(`System 7.5.5 failed to boot: ${machineInfo.error}`);
      }
      const sysTx = swSnap.stats.perPortTx['system-7.5.5'] || 0;
      const sysRx = swSnap.stats.perPortRx['system-7.5.5'] || 0;
      const atTx = swSnap.stats.perPortTx['aftertalk'] || 0;
      const atRx = swSnap.stats.perPortRx['aftertalk'] || 0;

      if (!capturedBootShot && machineInfo?.stats?.blitCount >= 25) {
        capturedBootShot = true;
        await cdp.screenshot(path.join(shotsDir, '02-system755-booting.png'));
        console.log('==> Captured 02-system755-booting.png');
      }

      if (sysTx > 0 && sysRx > 0 && atTx > 0 && atRx > 0 && machineInfo?.stats?.blitCount >= 80) {
        // Trigger an immediate NBP discovery pass and wait a couple seconds for Finder desktop & NBP replies
        await cdp.eval(`window.afterTalkDemo.triggerNBPRefresh()`);
        await sleep(3000);
        break;
      }
      await sleep(500);
    }

    // Wait a little extra so Finder desktop finishes drawing cleanly
    await sleep(4000);
    await cdp.eval(`window.afterTalkDemo.triggerNBPRefresh()`);
    await sleep(2000);

    const finalState = await cdp.eval(`
      ({
        machine: window.afterTalkDemo.getMachine('system-7.5.5'),
        sw: window.afterTalkDemo.getSwitchSnapshot(),
        aftertalk: window.afterTalkDemo.getAfterTalkStatus(),
        atStats: window.afterTalkDemo.getAfterTalkStats(),
      })
    `);

    console.log('==> Final L2 Switch Snapshot:', JSON.stringify({
      ports: finalState.sw.ports,
      macTable: finalState.sw.macTable,
      stats: finalState.sw.stats,
    }, null, 2));
    console.log('==> Recent L2 Frames (last 20):');
    for (const f of finalState.sw.recentFrames.slice(-20)) {
      console.log(`    [${f.t}ms] ${f.fromPortId} -> [${f.toPortIds.join(',')}] ${f.srcMac} -> ${f.dstMac} (${f.byteLength}B) ${f.kind} ddp=${f.ddpType} nbp=${f.nbpFunc} aarp=${f.aarpFunc}`);
    }
    console.log('==> Final AfterTalk Status:', JSON.stringify(finalState.aftertalk, null, 2));
    console.log('==> Final System 7.5.5 Stats:', JSON.stringify(finalState.machine?.stats));

    // Focus AfterTalk briefly and capture Light & Dark side-by-side desktop screenshots
    // driven automatically by prefers-color-scheme!
    await setColorScheme('light');
    await waitFrames(cdp, 12);
    await cdp.screenshot(path.join(shotsDir, '03-both-running-light.png'));
    console.log('==> Captured 03-both-running-light.png');

    await setColorScheme('dark');
    await waitFrames(cdp, 12);
    const darkSyncCheck = await cdp.eval(`({
      theme: window.afterTalkDemo.getTheme(),
      isDarkMode: window.afterTalkDemo.getAfterTalkStats()?.isDarkMode,
    })`);
    console.log('==> Auto prefers-color-scheme dark check:', JSON.stringify(darkSyncCheck));
    if (darkSyncCheck.theme !== 'dark' || darkSyncCheck.isDarkMode !== true) {
      throw new Error(`Expected automatic dark theme sync, got ${JSON.stringify(darkSyncCheck)}`);
    }
    await cdp.screenshot(path.join(shotsDir, '04-both-running-dark.png'));
    console.log('==> Captured 04-both-running-dark.png');

    // Interactive Classic Mac Apple Menu -> Chooser -> AppleShare live EtherTalk NBP + AFP test!
    await setColorScheme('light');
    await waitFrames(cdp, 8);

    // Helper: click/drag inside the System 7.5.5 guest canvas (640x480 logical Mac coords)
    async function macDrag(x1, y1, x2, y2, holdMs = 350) {
      await cdp.eval(`
        (async () => {
          const m = window.afterTalkDemo.getMachine('system-7.5.5');
          m.sendMouseMove(${x1}, ${y1});
          await new Promise(r => setTimeout(r, 80));
          m.sendMouseButton(true, ${x1}, ${y1});
          await new Promise(r => setTimeout(r, ${holdMs}));
          m.sendMouseMove(${x2}, ${y2});
          await new Promise(r => setTimeout(r, 250));
          m.sendMouseButton(false, ${x2}, ${y2});
        })()
      `);
    }
    async function macClick(x, y, count = 1) {
      await cdp.eval(`
        (async () => {
          const m = window.afterTalkDemo.getMachine('system-7.5.5');
          for (let i = 0; i < ${count}; i++) {
            m.sendMouseMove(${x}, ${y});
            await new Promise(r => setTimeout(r, 60));
            m.sendMouseButton(true, ${x}, ${y});
            await new Promise(r => setTimeout(r, 70));
            m.sendMouseButton(false, ${x}, ${y});
            await new Promise(r => setTimeout(r, 90));
          }
        })()
      `);
    }

    // Focus System 7.5.5 window, wait briefly for Startup Items ("Stickies") to finish opening,
    // then pull down Apple Menu -> Chooser
    await cdp.eval(`window.afterTalkDemo.focusWindow('machine-system-7.5.5')`);
    await sleep(3000);
    console.log('==> Opening Apple Menu -> Chooser inside System 7.5.5...');
    await macDrag(18, 10, 48, 106, 400);
    await sleep(2200);
    await cdp.screenshot(path.join(shotsDir, '05-sys755-chooser-open.png'));
    console.log('==> Captured 05-sys755-chooser-open.png');

    // Click AppleShare icon in Chooser (guest x=150, y=104).
    // If AppleTalk was Inactive, pressing Enter on "AppleShare requires AppleTalk" turns it Active!
    console.log('==> Clicking AppleShare in System 7.5.5 Chooser...');
    await macClick(150, 104, 1);
    await sleep(1200);
    await cdp.eval(`
      (async () => {
        const m = window.afterTalkDemo.getMachine('system-7.5.5');
        m.sendKey('Enter', true);
        await new Promise(r => setTimeout(r, 80));
        m.sendKey('Enter', false);
      })()
    `);
    await sleep(3500);
    await cdp.screenshot(path.join(shotsDir, '06-sys755-chooser-appleshare.png'));
    console.log('==> Captured 06-sys755-chooser-appleshare.png');

    // Now select "AfterTalk" in System 7.5.5's Chooser list (guest x=380, y=110) and click OK
    // via Enter (immune to double-click timing under load) to connect via Guest over real EtherTalk!
    console.log('==> Connecting from System 7.5.5 Chooser to AfterTalk AFP server...');
    await macClick(380, 110, 1);
    await sleep(300);
    await cdp.eval(`
      (async () => {
        const m = window.afterTalkDemo.getMachine('system-7.5.5');
        m.sendKey('Enter', true);
        await new Promise(r => setTimeout(r, 80));
        m.sendKey('Enter', false);
      })()
    `);
    await sleep(3200);
    await cdp.screenshot(path.join(shotsDir, '07-sys755-afp-login.png'));
    console.log('==> Captured 07-sys755-afp-login.png');

    // Press Enter on Login dialog (Guest is default) -> Volume select dialog -> Enter to mount "AfterTalk Shared"!
    await cdp.eval(`
      (async () => {
        const m = window.afterTalkDemo.getMachine('system-7.5.5');
        m.sendKey('Enter', true);
        await new Promise(r => setTimeout(r, 80));
        m.sendKey('Enter', false);
      })()
    `);
    await sleep(3200);
    await cdp.screenshot(path.join(shotsDir, '08-sys755-volume-picker.png'));
    console.log('==> Captured 08-sys755-volume-picker.png');

    // Confirm mounting "AfterTalk Shared" in System 7.5.5's volume picker (Enter activates default OK button)
    await cdp.eval(`
      (async () => {
        const m = window.afterTalkDemo.getMachine('system-7.5.5');
        m.sendKey('Enter', true);
        await new Promise(r => setTimeout(r, 80));
        m.sendKey('Enter', false);
      })()
    `);
    await sleep(2500);
    async function macKey(code, modifiers = []) {
      await cdp.eval(`
        (async () => {
          const m = window.afterTalkDemo.getMachine('system-7.5.5');
          const mods = ${JSON.stringify(modifiers)};
          for (const mod of mods) {
            m.sendKey(mod, true);
            await new Promise(r => setTimeout(r, 40));
          }
          m.sendKey(${JSON.stringify(code)}, true);
          await new Promise(r => setTimeout(r, 60));
          m.sendKey(${JSON.stringify(code)}, false);
          await new Promise(r => setTimeout(r, 40));
          for (const mod of mods.slice().reverse()) {
            m.sendKey(mod, false);
            await new Promise(r => setTimeout(r, 40));
          }
        })()
      `);
    }
    async function macType(text) {
      const charMap = {
        ' ': ['Space', false],
        '0': ['Digit0', false], '1': ['Digit1', false], '2': ['Digit2', false],
        '3': ['Digit3', false], '4': ['Digit4', false], '5': ['Digit5', false],
        '6': ['Digit6', false], '7': ['Digit7', false], '8': ['Digit8', false],
        '9': ['Digit9', false],
      };
      const keys = [];
      for (const ch of text) {
        if (ch >= 'a' && ch <= 'z') {
          keys.push([`Key${ch.toUpperCase()}`, false]);
        } else if (ch >= 'A' && ch <= 'Z') {
          keys.push([`Key${ch}`, true]);
        } else if (charMap[ch]) {
          keys.push(charMap[ch]);
        }
      }
      await cdp.eval(`
        (async () => {
          const m = window.afterTalkDemo.getMachine('system-7.5.5');
          for (const [code, shift] of ${JSON.stringify(keys)}) {
            if (shift) {
              m.sendKey('ShiftLeft', true);
              await new Promise(r => setTimeout(r, 25));
            }
            m.sendKey(code, true);
            await new Promise(r => setTimeout(r, 40));
            m.sendKey(code, false);
            await new Promise(r => setTimeout(r, 25));
            if (shift) {
              m.sendKey('ShiftLeft', false);
              await new Promise(r => setTimeout(r, 25));
            }
          }
        })()
      `);
    }

    // Before closing Chooser, select LaserWriter 8 -> AfterTalk LaserWriter via live EtherTalk NBP!
    console.log('==> Selecting LaserWriter 8 -> AfterTalk LaserWriter in System 7.5.5 Chooser...');
    await macClick(245, 222, 1);
    await sleep(3000);
    await macClick(390, 110, 1);
    await sleep(1500);
    await cdp.screenshot(path.join(shotsDir, '08b-sys755-chooser-laserwriter8.png'));
    console.log('==> Captured 08b-sys755-chooser-laserwriter8.png');

    // Close Chooser window (click its close box at x=98, y=73) and dismiss any
    // "You have changed your current printer" alert so we see AfterTalk Shared mounted on Desktop!
    await macClick(98, 73, 1);
    await sleep(1200);
    await macKey('Enter');
    await sleep(1200);
    await cdp.screenshot(path.join(shotsDir, '09-sys755-mounted-desktop.png'));
    console.log('==> Captured 09-sys755-mounted-desktop.png');

    // Step A2: Print the Stickies note via LaserWriter 8 -> AfterTalk LaserWriter (PAP -> Ghostscript WASM -> PDF)!
    console.log('==> Printing Stickies note from System 7.5.5 to AfterTalk LaserWriter (PAP -> Ghostscript WASM -> PDF)...');
    await macClick(120, 100, 1);
    await sleep(600);
    await macKey('KeyP', ['MetaLeft']);
    await sleep(2200);
    await cdp.screenshot(path.join(shotsDir, '09a-sys755-print-dialog.png'));
    console.log('==> Captured 09a-sys755-print-dialog.png');
    await macKey('Enter');
    await sleep(1000);

    // Open AfterTalk Printing Activity and wait for Ghostscript WASM conversion to finish
    await cdp.eval(`window.afterTalkDemo.openAfterTalkPrinters()`);
    await waitFrames(cdp, 12);

    const printWaitStart = Date.now();
    let readyPrintJob = null;
    while (Date.now() - printWaitStart < 60000) {
      const pJobs = await cdp.eval(`window.afterTalkDemo.getPrintJobs()`);
      if (pJobs?.length > 0) {
        if (pJobs[0].status === 'ready') {
          readyPrintJob = pJobs[0];
          break;
        }
        if (pJobs[0].status === 'error') {
          throw new Error(`Virtual Print Server PDF conversion failed: ${pJobs[0].error}`);
        }
      }
      await sleep(1000);
    }
    if (!readyPrintJob) {
      throw new Error('Timed out waiting for System 7.5.5 LaserWriter 8 print job to convert to PDF');
    }
    const pdfB64 = await cdp.eval(`window.afterTalkDemo.getPrintJobPDFBase64(${JSON.stringify(readyPrintJob.jobID)})`);
    const pdfBytes = Buffer.from(pdfB64 || '', 'base64');
    const pdfHeader = pdfBytes.subarray(0, 8).toString('ascii');
    const pdfOutPath = path.join(shotsDir, readyPrintJob.filename);
    fs.writeFileSync(pdfOutPath, pdfBytes);
    const printBannerState = await cdp.eval(`({
      visible: Boolean(document.getElementById('print-banner') && !document.getElementById('print-banner').classList.contains('hidden')),
      text: document.getElementById('print-banner')?.textContent?.trim() || '',
      gsStarted: window.afterTalkDemo.hasGhostscriptWorkerStarted(),
    })`);
    console.log('==> Live Print Job converted:', JSON.stringify(readyPrintJob), 'pdfHeader:', JSON.stringify(pdfHeader), 'banner:', JSON.stringify(printBannerState));
    if (!readyPrintJob.filename.endsWith('.pdf')) {
      throw new Error(`Expected .pdf print filename, got ${readyPrintJob.filename}`);
    }
    if (!pdfHeader.startsWith('%PDF-') || pdfBytes.byteLength < 500) {
      throw new Error(`Expected valid %PDF- output, got ${pdfBytes.byteLength}B header=${JSON.stringify(pdfHeader)}`);
    }
    if (!readyPrintJob.autoDownloadTriggered) {
      throw new Error('Expected automatic browser .pdf download to trigger');
    }
    if (!printBannerState.visible || !printBannerState.text.includes('.pdf')) {
      throw new Error(`Expected Platinum print notification banner with .pdf filename, got ${JSON.stringify(printBannerState)}`);
    }
    if (!printBannerState.gsStarted) {
      throw new Error('Expected Ghostscript WASM worker to have started for PostScript conversion');
    }

    await setColorScheme('light');
    await waitFrames(cdp, 15);
    await cdp.screenshot(path.join(shotsDir, '16-print-server-light.png'));
    console.log('==> Captured 16-print-server-light.png');

    await setColorScheme('dark');
    await waitFrames(cdp, 15);
    await cdp.screenshot(path.join(shotsDir, '17-print-server-dark.png'));
    console.log('==> Captured 17-print-server-dark.png');

    // Return to Light mode, dismiss the print banner, close Printing Activity, and click Finder
    // desktop inside System 7.5.5 so Finder (not Stickies) is frontmost before Step B.
    await setColorScheme('light');
    await cdp.eval(`document.querySelector('#print-banner .print-banner-close')?.click();`);
    await waitFrames(cdp, 6);
    const printerRects = await cdp.eval(`window.afterTalkDemo.getAfterTalkWindowRects()`);
    const pWin = printerRects.find((r) => r.w >= 700) || printerRects[printerRects.length - 1];
    if (pWin) {
      await cdp.send('Input.dispatchMouseEvent', { type: 'mouseMoved', x: pWin.x + 12, y: pWin.y + 11, buttons: 0 });
      await sleep(40);
      await cdp.send('Input.dispatchMouseEvent', { type: 'mousePressed', x: pWin.x + 12, y: pWin.y + 11, button: 'left', buttons: 1, clickCount: 1 });
      await sleep(40);
      await cdp.send('Input.dispatchMouseEvent', { type: 'mouseReleased', x: pWin.x + 12, y: pWin.y + 11, button: 'left', buttons: 0, clickCount: 1 });
      await sleep(120);
    }
    await cdp.eval(`window.afterTalkDemo.openAfterTalkChooser(); window.afterTalkDemo.focusWindow('machine-system-7.5.5');`);
    await waitFrames(cdp, 8);
    await macClick(560, 350, 1);
    await sleep(400);

    // Step B: If System 7.5.5 ("Quadra 650") is not already advertising AFPServer (older local Yore disk),
    // turn on Personal File Sharing via Control Panels -> Sharing Setup. On `System-7.5-v2.HD.dsk`,
    // Personal File Sharing ("Quadra 650") is already running at boot with Guest access enabled.
    const preCheckQuadra = await cdp.eval(`
      (window.afterTalkDemo.getAfterTalkStatus()?.discoveredServers || []).some(
        (s) => s.object === 'Quadra 650' && s.type === 'AFPServer',
      )
    `);
    let quadraUsesRegisteredLogin = false;
    if (!preCheckQuadra) {
      quadraUsesRegisteredLogin = true;
      console.log('==> Opening Control Panels -> Sharing Setup inside System 7.5.5...');
      await macDrag(18, 10, 48, 124, 350);
      await sleep(1800);
      await macType('sha');
      await sleep(350);
      await macKey('KeyO', ['MetaLeft']);
      await sleep(2200);
      await cdp.screenshot(path.join(shotsDir, '09b-sharing-setup.png'));
      console.log('==> Captured 09b-sharing-setup.png');

      // Fill Owner Name ("Eric"), Tab, Owner Password ("classic"), Tab, Macintosh Name ("Quadra 650")
      await macType('Eric');
      await sleep(150);
      await macKey('Tab');
      await sleep(150);
      await macType('classic');
      await sleep(150);
      await macKey('Tab');
      await sleep(150);
      await macType('Quadra 650');
      await sleep(300);

      // Click "Start" under File Sharing (guest x=210, y=206)!
      console.log('==> Clicking Start under File Sharing in System 7.5.5 Sharing Setup...');
      await macClick(210, 206, 1);
      await sleep(8000);
      await cdp.screenshot(path.join(shotsDir, '09c-sharing-started.png'));
      console.log('==> Captured 09c-sharing-started.png');

      // Close Sharing Setup (Cmd+W), then close Control Panels (Cmd+W) so System 7.5.5 desktop is clean
      await macKey('KeyW', ['MetaLeft']);
      await sleep(600);
      await macKey('KeyW', ['MetaLeft']);
      await sleep(600);
    } else {
      console.log('==> Quadra 650:AFPServer@* already running at boot (System-7.5-v2.HD.dsk); skipping Sharing Setup.');
    }

    // Trigger AfterTalk NBP refresh and wait until Quadra 650 appears in AfterTalk's Chooser!
    await cdp.eval(`window.afterTalkDemo.triggerNBPRefresh()`);
    const qWaitStart = Date.now();
    let sawQuadraAFP = false;
    while (Date.now() - qWaitStart < 15000) {
      const st = await cdp.eval(`window.afterTalkDemo.getAfterTalkStatus()`);
      if (st?.discoveredServers?.some((s) => s.object === 'Quadra 650' && s.type === 'AFPServer')) {
        sawQuadraAFP = true;
        break;
      }
      await sleep(500);
    }
    if (!sawQuadraAFP) {
      throw new Error('AfterTalk Chooser did not discover Quadra 650 AFPServer!');
    }
    console.log('==> Confirmed Quadra 650:AFPServer@* live in AfterTalk Chooser!');

    // Step B2: End-to-End WebMCP (`navigator.modelContext`) Verification against live Quadra 650!
    // 1. Confirm AfterTalk auto-registered its live MCP tools on startup via `registerTool(...)`.
    const webmcpStartup = await cdp.eval(`
      (function() {
        const captured = Array.from(window.__webmcpCapturedTools?.keys() || []);
        const status = window.afterTalkDemo.getAfterTalkStatus()?.webMCP || null;
        const bridgeStatus = window.aftertalkMCP?.status?.() || null;
        return { captured, status, bridgeStatus };
      })()
    `);
    console.log('==> WebMCP startup registration:', JSON.stringify(webmcpStartup));
    for (const requiredTool of ['talk_discover', 'talk_probe', 'afp_connect', 'afp_ls', 'ana_discover', 'ana_screenshot', 'gui_state', 'gui_action']) {
      if (!webmcpStartup.captured.includes(requiredTool)) {
        throw new Error(`Expected WebMCP tool '${requiredTool}' to be registered via navigator.modelContext.registerTool, got: ${JSON.stringify(webmcpStartup.captured)}`);
      }
    }
    if (!webmcpStartup.status?.browserSupported || !String(webmcpStartup.status?.statusMessage || '').includes('WebMCP active')) {
      throw new Error(`Expected AfterTalk MCP Activity status to report 'WebMCP active', got: ${JSON.stringify(webmcpStartup.status)}`);
    }

    // 2. Invoke registered WebMCP tools directly through the captured `execute(args, client)` callbacks!
    const webmcpRun = await cdp.eval(`
      (async function() {
        const tools = window.__webmcpCapturedTools;
        const agent = { name: 'WebMCP Agent' };

        const discoverRes = await tools.get('talk_discover').execute({ nbp_type: 'AFPServer' }, agent);
        const discoverData = JSON.parse(discoverRes.content[0].text);

        const probeRes = await tools.get('talk_probe').execute({ target: 'Quadra 650', ping_count: 2 }, agent);
        const probeData = JSON.parse(probeRes.content[0].text);

        let connectRes = await tools.get('afp_connect').execute({
          server: 'Quadra 650',
          volume: 'Macintosh HD',
          credentials: ${quadraUsesRegisteredLogin ? `{ mode: 'password', username: 'Eric', password: 'classic' }` : `{ mode: 'guest' }`},
        }, agent);
        let connectData = JSON.parse(connectRes.content[0].text);
        if (connectRes.isError) {
          connectRes = await tools.get('afp_connect').execute({
            server: 'Quadra 650',
            volume: 'Macintosh HD',
            credentials: ${quadraUsesRegisteredLogin ? `{ mode: 'guest' }` : `{ mode: 'password', username: 'Eric', password: 'classic' }`},
          }, agent);
          connectData = JSON.parse(connectRes.content[0].text);
        }

        const lsRes = await tools.get('afp_ls').execute({
          session_id: connectData.session_id,
          volume: 'Macintosh HD',
          path: '/',
        }, agent);
        const lsData = JSON.parse(lsRes.content[0].text);

        const disconnectRes = await tools.get('afp_disconnect').execute({
          session_id: connectData.session_id,
        }, agent);
        const disconnectData = JSON.parse(disconnectRes.content[0].text);

        const openActRes = await tools.get('gui_action').execute({
          action: 'open_window',
          window: 'mcp_activity',
        }, agent);

        const finalWebMCP = window.afterTalkDemo.getAfterTalkStatus()?.webMCP || null;
        return {
          discoverError: discoverRes.isError,
          discoverData,
          probeError: probeRes.isError,
          probeData,
          connectError: connectRes.isError,
          connectData,
          lsError: lsRes.isError,
          lsData,
          disconnectError: disconnectRes.isError,
          disconnectData,
          openActError: openActRes.isError,
          finalWebMCP,
        };
      })()
    `);
    console.log('==> Live WebMCP tool execution results:', JSON.stringify({
      discoveredCount: webmcpRun.discoverData?.count,
      discoveredEntities: (webmcpRun.discoverData?.entities || []).map((e) => e.nbp_name),
      probePing: webmcpRun.probeData?.ping,
      probeAFP: webmcpRun.probeData?.afp?.server_name,
      connectedSession: webmcpRun.connectData?.session_id,
      connectedVolumes: (webmcpRun.connectData?.volumes || []).map((v) => v.name),
      macHDEntries: (webmcpRun.lsData?.entries || []).map((e) => e.name),
      activityCount: webmcpRun.finalWebMCP?.activityCount,
      statusMessage: webmcpRun.finalWebMCP?.statusMessage,
    }));

    if (webmcpRun.discoverError) throw new Error(`WebMCP talk_discover failed: ${JSON.stringify(webmcpRun.discoverData)}`);
    const sawQuadraViaWebMCP = (webmcpRun.discoverData?.entities || []).some(
      (e) => e.object === 'Quadra 650' && e.type === 'AFPServer',
    );
    if (!sawQuadraViaWebMCP) {
      throw new Error(`WebMCP talk_discover did not return Quadra 650:AFPServer@*: ${JSON.stringify(webmcpRun.discoverData)}`);
    }
    if (webmcpRun.probeError) {
      throw new Error(`WebMCP talk_probe failed: ${JSON.stringify(webmcpRun.probeData)}`);
    }
    if (webmcpRun.connectError || !webmcpRun.connectData?.session_id) {
      throw new Error(`WebMCP afp_connect failed: ${JSON.stringify(webmcpRun.connectData)}`);
    }
    if (webmcpRun.lsError || !(webmcpRun.lsData?.entries?.length > 0)) {
      throw new Error(`WebMCP afp_ls on Quadra 650 Macintosh HD failed: ${JSON.stringify(webmcpRun.lsData)}`);
    }
    if (webmcpRun.disconnectError) {
      throw new Error(`WebMCP afp_disconnect failed: ${JSON.stringify(webmcpRun.disconnectData)}`);
    }
    if (!webmcpRun.finalWebMCP?.showActivityWindow) {
      throw new Error('WebMCP gui_action did not open MCP Activity window');
    }
    if ((webmcpRun.finalWebMCP?.activityCount || 0) < 5) {
      throw new Error(`Expected >= 5 live WebMCP activity entries, got ${webmcpRun.finalWebMCP?.activityCount}`);
    }

    // Bring AfterTalk to front so MCP Activity (positioned cleanly below Chooser on the left)
    // is 100% unobstructed alongside System 7.5.5, then capture Light & Dark Platinum screenshots!
    await cdp.eval(`window.afterTalkDemo.focusWindow('aftertalk')`);
    await setColorScheme('light');
    await waitFrames(cdp, 16);
    await cdp.screenshot(path.join(shotsDir, '09d-webmcp-activity-light.png'));
    console.log('==> Captured 09d-webmcp-activity-light.png');

    await setColorScheme('dark');
    await waitFrames(cdp, 16);
    await cdp.screenshot(path.join(shotsDir, '09e-webmcp-activity-dark.png'));
    console.log('==> Captured 09e-webmcp-activity-dark.png');

    // Close MCP Activity so the Chooser double-click step below hits Chooser cleanly
    await cdp.eval(`window.aftertalkMCP.callTool('gui_action', { action: 'close_window', window: 'mcp_activity' })`);
    await setColorScheme('light');
    await waitFrames(cdp, 12);

    // Step C: Double-click "Quadra 650" directly in AfterTalk's floating Chooser window
    // (real browser mouse events proving transparent overlay hit-test + z-order raise!).
    // Desktop stage starts at page y = 0 (no top bar).
    console.log('==> Double-clicking Quadra 650 in AfterTalk floating Chooser window...');
    await cdp.doubleClick(260, 152);
    await waitFrames(cdp, 25);
    await sleep(600);
    await cdp.screenshot(path.join(shotsDir, '10a-aftertalk-login-modal.png'));
    console.log('==> Captured 10a-aftertalk-login-modal.png');

    // Type Registered User credentials ("Eric" / "classic") or select Guest (for pre-shared R2 image)
    // into AfterTalk's Connect to Server modal and press Enter to authenticate over live ASP/AFP 2.1!
    async function browserType(text) {
      for (const ch of text) {
        await cdp.send('Input.dispatchKeyEvent', { type: 'keyDown', text: ch, unmodifiedText: ch, key: ch });
        await sleep(25);
        await cdp.send('Input.dispatchKeyEvent', { type: 'keyUp', key: ch });
        await sleep(25);
      }
    }
    async function browserKey(key, code, vk) {
      await cdp.send('Input.dispatchKeyEvent', { type: 'keyDown', key, code, windowsVirtualKeyCode: vk });
      await sleep(40);
      await cdp.send('Input.dispatchKeyEvent', { type: 'keyUp', key, code, windowsVirtualKeyCode: vk });
      await sleep(60);
    }

    if (quadraUsesRegisteredLogin) {
      console.log('==> Logging into Quadra 650 as Eric over live ASP/AFP 2.1...');
      await browserType('Eric');
      await browserKey('Tab', 'Tab', 9);
      await browserType('classic');
      await waitFrames(cdp, 8);
      await browserKey('Enter', 'Enter', 13);
    } else {
      console.log('==> Logging into pre-shared Quadra 650 as Guest over live ASP/AFP 2.1...');
      // Click the "Guest" radio button inside Connect to Server modal (x=92, y=140), then Connect (x=436, y=290)
      await cdp.send('Input.dispatchMouseEvent', { type: 'mouseMoved', x: 92, y: 140, buttons: 0 });
      await sleep(50);
      await cdp.send('Input.dispatchMouseEvent', { type: 'mousePressed', x: 92, y: 140, button: 'left', buttons: 1, clickCount: 1 });
      await sleep(50);
      await cdp.send('Input.dispatchMouseEvent', { type: 'mouseReleased', x: 92, y: 140, button: 'left', buttons: 0, clickCount: 1 });
      await waitFrames(cdp, 10);
      await cdp.send('Input.dispatchMouseEvent', { type: 'mouseMoved', x: 436, y: 290, buttons: 0 });
      await sleep(50);
      await cdp.send('Input.dispatchMouseEvent', { type: 'mousePressed', x: 436, y: 290, button: 'left', buttons: 1, clickCount: 1 });
      await sleep(50);
      await cdp.send('Input.dispatchMouseEvent', { type: 'mouseReleased', x: 436, y: 290, button: 'left', buttons: 0, clickCount: 1 });
    }
    await sleep(2500);
    await waitFrames(cdp, 20);
    await cdp.screenshot(path.join(shotsDir, '10b-aftertalk-volume-picker.png'));
    console.log('==> Captured 10b-aftertalk-volume-picker.png');

    // Press Enter on AfterTalk's Volume Selector modal to mount Quadra 650's "Macintosh HD"
    // in an independent floating AfterTalk File Browser window right on the browser desktop!
    await browserKey('Enter', 'Enter', 13);
    const mountWaitStart = Date.now();
    let mountedQuadraVol = false;
    while (Date.now() - mountWaitStart < 15000) {
      const st = await cdp.eval(`window.afterTalkDemo.getAfterTalkStatus()`);
      if (st?.browserSessions?.length > 0) {
        mountedQuadraVol = true;
        break;
      }
      await sleep(400);
    }
    await waitFrames(cdp, 30);
    if (!mountedQuadraVol) {
      throw new Error('AfterTalk did not open floating File Browser window for Quadra 650 volume!');
    }
    console.log('==> Confirmed floating AfterTalk File Browser mounted Quadra 650 Macintosh HD!');

    // Verify z-order toggling: clicking System 7.5.5 brings it above AfterTalk; clicking AfterTalk brings it back!
    async function browserClick(x, y) {
      await cdp.send('Input.dispatchMouseEvent', { type: 'mouseMoved', x, y, buttons: 0 });
      await sleep(40);
      await cdp.send('Input.dispatchMouseEvent', { type: 'mousePressed', x, y, button: 'left', buttons: 1, clickCount: 1 });
      await sleep(40);
      await cdp.send('Input.dispatchMouseEvent', { type: 'mouseReleased', x, y, button: 'left', buttons: 0, clickCount: 1 });
      await sleep(120);
    }
    async function browserDrag(x1, y1, x2, y2, steps = 10) {
      await cdp.send('Input.dispatchMouseEvent', { type: 'mouseMoved', x: x1, y: y1, buttons: 0 });
      await sleep(50);
      await cdp.send('Input.dispatchMouseEvent', { type: 'mousePressed', x: x1, y: y1, button: 'left', buttons: 1, clickCount: 1 });
      await sleep(50);
      for (let i = 1; i <= steps; i++) {
        const x = Math.round(x1 + ((x2 - x1) * i) / steps);
        const y = Math.round(y1 + ((y2 - y1) * i) / steps);
        await cdp.send('Input.dispatchMouseEvent', { type: 'mouseMoved', x, y, buttons: 1 });
        await sleep(20);
      }
      await cdp.send('Input.dispatchMouseEvent', { type: 'mouseReleased', x: x2, y: y2, button: 'left', buttons: 0, clickCount: 1 });
      await sleep(150);
    }

    // Drag the newly opened floating "Macintosh HD" File Browser window cleanly below Chooser
    // on the browser desktop (stage starts at y = 0, bottom taskbar at y = 864), and widen it
    // slightly so all live System 7.5.5 files are clearly visible beside Chooser & System 7.5.5!
    const preDragRects = await cdp.eval(`window.afterTalkDemo.getAfterTalkWindowRects()`);
    const fbRect = preDragRects.find((r) => r.w < 600) || preDragRects[0];
    if (fbRect) {
      const fromX = fbRect.x + Math.round(fbRect.w / 2);
      const fromY = fbRect.y + 10;
      const toX = 18 + Math.round(fbRect.w / 2);
      const toY = 496 + 10;
      console.log(`==> Dragging floating Macintosh HD window from (${fromX},${fromY}) to (${toX},${toY})...`);
      await browserDrag(fromX, fromY, toX, toY, 12);
      await waitFrames(cdp, 12);

      // Resize Macintosh HD bottom-right corner wider & taller (to ~656x350) cleanly above taskbar
      const postDragRects = await cdp.eval(`window.afterTalkDemo.getAfterTalkWindowRects()`);
      const movedFb = postDragRects.find((r) => r.y >= 450) || postDragRects[0];
      if (movedFb) {
        const cornerX = movedFb.x + movedFb.w - 6;
        const cornerY = movedFb.y + movedFb.h - 6;
        await browserDrag(cornerX, cornerY, 18 + 656, 496 + 348, 10);
        await waitFrames(cdp, 12);
      }
    }

    // Click System 7.5.5 titlebar (page y=28) -> brings System 7.5.5 in front of AfterTalk!
    await browserClick(1020, 28);
    const zSys = await cdp.eval(`({
      sysZ: Number(document.getElementById('window-system-7.5.5')?.style.zIndex || 0),
      atZ: Number(document.getElementById('aftertalk-canvas')?.style.zIndex || 0),
    })`);
    console.log('==> After clicking System 7.5.5 titlebar, z-indexes:', JSON.stringify(zSys));
    if (zSys.sysZ <= zSys.atZ) throw new Error(`Expected System 7.5.5 zIndex (${zSys.sysZ}) > AfterTalk (${zSys.atZ})`);

    // Click exposed AfterTalk floating File Browser titlebar (page x=200, y=514) -> brings AfterTalk in front!
    await browserClick(200, 514);
    const zAt = await cdp.eval(`({
      sysZ: Number(document.getElementById('window-system-7.5.5')?.style.zIndex || 0),
      atZ: Number(document.getElementById('aftertalk-canvas')?.style.zIndex || 0),
    })`);
    console.log('==> After clicking AfterTalk window, z-indexes:', JSON.stringify(zAt));
    if (zAt.atZ <= zAt.sysZ) throw new Error(`Expected AfterTalk zIndex (${zAt.atZ}) > System 7.5.5 (${zAt.sysZ})`);

    // Capture FINAL bidirectional Light & Dark Platinum hero screenshots via OS color-scheme emulation!
    await setColorScheme('light');
    await waitFrames(cdp, 15);
    await cdp.screenshot(path.join(shotsDir, '11-bidirectional-light.png'));
    console.log('==> Captured 11-bidirectional-light.png');

    await setColorScheme('dark');
    await waitFrames(cdp, 15);
    await cdp.screenshot(path.join(shotsDir, '12-bidirectional-dark.png'));
    console.log('==> Captured 12-bidirectional-dark.png');

    // Step D: Click the persistent AfterTalk system tray icon in the bottom taskbar to verify
    // the live WASI `SwiftImGui.SystemTray` (`StatusBarController`) popup menu + item invocation!
    const trayBtnPos = await cdp.eval(`
      (function() {
        const el = document.getElementById('tray-aftertalk-btn');
        if (!el) return null;
        const r = el.getBoundingClientRect();
        return { x: Math.round(r.left + r.width / 2), y: Math.round(r.top + r.height / 2) };
      })()
    `);
    if (!trayBtnPos) throw new Error('#tray-aftertalk-btn not found');

    await setColorScheme('light');
    await waitFrames(cdp, 12);
    console.log(`==> Clicking persistent AfterTalk tray icon at (${trayBtnPos.x}, ${trayBtnPos.y})...`);
    await browserClick(trayBtnPos.x, trayBtnPos.y);
    await sleep(150);

    async function inspectTrayMenu() {
      return cdp.eval(`
        (function() {
          const menu = document.getElementById('tray-menu');
          const visible = Boolean(menu && !menu.classList.contains('hidden'));
          const items = Array.from(menu?.querySelectorAll('.tray-menu-item, .tray-menu-header') || []).map((el) => {
            const isHeader = el.classList.contains('tray-menu-header');
            const labelEl = el.querySelector('.tray-menu-label');
            const checkEl = el.querySelector('.tray-menu-check');
            return {
              role: isHeader ? 'header' : 'item',
              title: (labelEl ? labelEl.textContent : el.textContent).trim(),
              id: Number(el.dataset.trayItemId || 0),
              disabled: Boolean(el.disabled),
              checked: el.dataset.trayChecked ?? null,
              checkMark: checkEl ? checkEl.textContent.trim() : '',
            };
          });
          const centerOf = (title) => {
            const el = menu?.querySelector(\`[data-tray-title="\${title}"]\`);
            if (!el) return null;
            const r = el.getBoundingClientRect();
            return { x: Math.round(r.left + r.width / 2), y: Math.round(r.top + r.height / 2) };
          };
          return {
            visible,
            items,
            showAfterTalkCenter: centerOf('Show AfterTalk'),
            settingsCenter: centerOf('Settings...'),
          };
        })()
      `);
    }

    const trayMenuInfo = await inspectTrayMenu();
    console.log('==> Live WASI StatusBarController tray menu (checked):', JSON.stringify(trayMenuInfo));
    if (!trayMenuInfo.visible) throw new Error('Expected #tray-menu to open when clicking #tray-aftertalk-btn');
    const trayTitles = trayMenuInfo.items.map((i) => i.title);
    for (const required of ['Show AfterTalk', 'Saved Servers', 'Services', 'Settings...', 'Quit AfterTalk']) {
      if (!trayTitles.some((t) => t.includes(required))) {
        throw new Error(`Expected live StatusBarController tray menu item "${required}", got: ${JSON.stringify(trayTitles)}`);
      }
    }
    for (const removed of [
      'Chooser...',
      'Server Address...',
      'Mounted Volumes',
      'Mounted Volumes...',
      'Compact Mode',
      'Utilities',
      'Network Inspector...',
      'Packet Monitor...',
      'Program Linking...',
      'Helper Monitor...',
      'Customize Toolbar...',
      'Setup Assistant...',
      'Bring All to Front',
      'Check for Updates...',
    ]) {
      if (trayTitles.includes(removed)) {
        throw new Error(`Expected removed tray menu item "${removed}" to be absent, got: ${JSON.stringify(trayTitles)}`);
      }
    }
    const showItemChecked = trayMenuInfo.items[0];
    if (!showItemChecked || showItemChecked.title !== 'Show AfterTalk' || showItemChecked.checked !== 'true' || showItemChecked.checkMark !== '✓') {
      throw new Error(`Expected first tray item "Show AfterTalk" to be checked with ✓, got: ${JSON.stringify(showItemChecked)}`);
    }
    const savedServersHeader = trayMenuInfo.items[1];
    const firstSavedServer = trayMenuInfo.items[2];
    if (!savedServersHeader || savedServersHeader.role !== 'header' || savedServersHeader.title !== 'Saved Servers') {
      throw new Error(`Expected second tray item to be flat "Saved Servers" header, got: ${JSON.stringify(savedServersHeader)}`);
    }
    if (!firstSavedServer || firstSavedServer.role !== 'item' || !firstSavedServer.title.includes('Quadra 650') || firstSavedServer.id <= 0) {
      throw new Error(`Expected flat "Quadra 650" item under Saved Servers header, got: ${JSON.stringify(firstSavedServer)}`);
    }
    await cdp.screenshot(path.join(shotsDir, '13-tray-menu-light.png'));
    console.log('==> Captured 13-tray-menu-light.png');

    await setColorScheme('dark');
    await waitFrames(cdp, 10);
    await cdp.screenshot(path.join(shotsDir, '14-tray-menu-dark.png'));
    console.log('==> Captured 14-tray-menu-dark.png');

    // Toggle "Show AfterTalk" OFF to hide the main AfterTalk window and clear the checkmark!
    await setColorScheme('light');
    await waitFrames(cdp, 6);
    const rectsBeforeHide = await cdp.eval(`window.afterTalkDemo.getAfterTalkWindowRects()`);
    if (!trayMenuInfo.showAfterTalkCenter) throw new Error('Show AfterTalk item not found in tray menu');
    console.log(`==> Clicking "Show AfterTalk" (hide) at (${trayMenuInfo.showAfterTalkCenter.x}, ${trayMenuInfo.showAfterTalkCenter.y})...`);
    await browserClick(trayMenuInfo.showAfterTalkCenter.x, trayMenuInfo.showAfterTalkCenter.y);
    await waitFrames(cdp, 15);
    const rectsAfterHide = await cdp.eval(`window.afterTalkDemo.getAfterTalkWindowRects()`);
    console.log('==> Window rects before/after hiding via Show AfterTalk:', rectsBeforeHide.length, '->', rectsAfterHide.length);
    if (rectsAfterHide.length >= rectsBeforeHide.length) {
      throw new Error(`Expected clicking "Show AfterTalk" while checked to hide the main window (${rectsBeforeHide.length} -> ${rectsAfterHide.length})`);
    }

    // Re-open the tray menu and verify "Show AfterTalk" is now unchecked in Light & Dark modes!
    await browserClick(trayBtnPos.x, trayBtnPos.y);
    await sleep(150);
    const trayMenuUnchecked = await inspectTrayMenu();
    console.log('==> Live WASI StatusBarController tray menu (unchecked):', JSON.stringify(trayMenuUnchecked));
    const showItemUnchecked = trayMenuUnchecked.items[0];
    if (!showItemUnchecked || showItemUnchecked.title !== 'Show AfterTalk' || showItemUnchecked.checked !== 'false' || showItemUnchecked.checkMark !== '') {
      throw new Error(`Expected "Show AfterTalk" to be unchecked with no checkmark after hiding, got: ${JSON.stringify(showItemUnchecked)}`);
    }
    await cdp.screenshot(path.join(shotsDir, '14b-tray-menu-unchecked-light.png'));
    console.log('==> Captured 14b-tray-menu-unchecked-light.png');

    await setColorScheme('dark');
    await waitFrames(cdp, 10);
    await cdp.screenshot(path.join(shotsDir, '14c-tray-menu-unchecked-dark.png'));
    console.log('==> Captured 14c-tray-menu-unchecked-dark.png');

    // Toggle "Show AfterTalk" back ON to restore the main AfterTalk window and checkmark!
    await setColorScheme('light');
    await waitFrames(cdp, 6);
    if (!trayMenuUnchecked.showAfterTalkCenter) throw new Error('Show AfterTalk item not found in unchecked tray menu');
    console.log(`==> Clicking "Show AfterTalk" (show) at (${trayMenuUnchecked.showAfterTalkCenter.x}, ${trayMenuUnchecked.showAfterTalkCenter.y})...`);
    await browserClick(trayMenuUnchecked.showAfterTalkCenter.x, trayMenuUnchecked.showAfterTalkCenter.y);
    await waitFrames(cdp, 15);
    const rectsAfterShow = await cdp.eval(`window.afterTalkDemo.getAfterTalkWindowRects()`);
    console.log('==> Window rects after restoring via Show AfterTalk:', rectsAfterHide.length, '->', rectsAfterShow.length);
    if (rectsAfterShow.length < rectsBeforeHide.length) {
      throw new Error(`Expected clicking "Show AfterTalk" while unchecked to restore the main window (${rectsAfterHide.length} -> ${rectsAfterShow.length})`);
    }

    // Re-open the tray menu, confirm checkmark restored, and click "Settings..."!
    await browserClick(trayBtnPos.x, trayBtnPos.y);
    await sleep(150);
    const trayMenuRestored = await inspectTrayMenu();
    const showItemRestored = trayMenuRestored.items[0];
    if (!showItemRestored || showItemRestored.checked !== 'true' || showItemRestored.checkMark !== '✓') {
      throw new Error(`Expected "Show AfterTalk" checkmark to be restored after showing, got: ${JSON.stringify(showItemRestored)}`);
    }
    const rectsBeforeSettings = await cdp.eval(`window.afterTalkDemo.getAfterTalkWindowRects()`);
    if (!trayMenuRestored.settingsCenter) throw new Error('Settings... item not found in tray menu');
    console.log(`==> Clicking "Settings..." in live StatusBarController tray menu at (${trayMenuRestored.settingsCenter.x}, ${trayMenuRestored.settingsCenter.y})...`);
    await browserClick(trayMenuRestored.settingsCenter.x, trayMenuRestored.settingsCenter.y);
    await waitFrames(cdp, 20);
    const rectsAfterSettings = await cdp.eval(`window.afterTalkDemo.getAfterTalkWindowRects()`);
    console.log('==> Window rects before/after clicking Settings... in tray menu:', rectsBeforeSettings.length, '->', rectsAfterSettings.length);
    if (rectsAfterSettings.length <= rectsBeforeSettings.length) {
      throw new Error(`Expected clicking "Settings..." in tray menu to open a new floating window (${rectsBeforeSettings.length} -> ${rectsAfterSettings.length})`);
    }
    await cdp.screenshot(path.join(shotsDir, '15-tray-settings-opened.png'));
    console.log('==> Captured 15-tray-settings-opened.png');

    // Step E: Verify the second system tray icon (Virtual Network Status) & live Platinum popover!
    // Open the AfterTalk tray menu first, then click the Network tray icon to prove mutual exclusion.
    await browserClick(trayBtnPos.x, trayBtnPos.y);
    await sleep(120);

    const netBtnInfo = await cdp.eval(`
      (function() {
        const btn = document.getElementById('tray-network-btn');
        const dot = document.getElementById('tray-network-dot');
        if (!btn) return null;
        const r = btn.getBoundingClientRect();
        return {
          x: Math.round(r.left + r.width / 2),
          y: Math.round(r.top + r.height / 2),
          title: btn.title || '',
          dotOnline: Boolean(dot && dot.classList.contains('is-online')),
        };
      })()
    `);
    if (!netBtnInfo) throw new Error('#tray-network-btn not found in system tray');
    console.log('==> Network tray button info:', JSON.stringify(netBtnInfo));
    if (!netBtnInfo.dotOnline) {
      throw new Error(`Expected #tray-network-dot to have .is-online class, got: ${JSON.stringify(netBtnInfo)}`);
    }
    if (!netBtnInfo.title.includes('AppleTalk LAN:') || !netBtnInfo.title.includes('frames')) {
      throw new Error(`Expected informative #tray-network-btn tooltip, got: "${netBtnInfo.title}"`);
    }

    console.log(`==> Clicking Network Status tray icon at (${netBtnInfo.x}, ${netBtnInfo.y})...`);
    await browserClick(netBtnInfo.x, netBtnInfo.y);
    await sleep(200);

    const netPopoverInfo = await cdp.eval(`
      (function() {
        const pop = document.getElementById('network-popover');
        const trayMenu = document.getElementById('tray-menu');
        const trayEl = document.getElementById('system-tray');
        const r = pop ? pop.getBoundingClientRect() : null;
        const tr = trayEl ? trayEl.getBoundingClientRect() : null;
        const ports = Array.from(document.querySelectorAll('#net-ports-list .net-port-row')).map((row) => ({
          id: row.dataset.portId,
          name: row.querySelector('.net-port-name')?.textContent?.trim() || '',
          meta: row.querySelector('.net-port-meta')?.textContent?.trim() || '',
        }));
        return {
          visible: Boolean(pop && !pop.classList.contains('hidden')),
          trayMenuClosed: Boolean(trayMenu && trayMenu.classList.contains('hidden')),
          inViewport: Boolean(r && r.left >= 0 && r.top >= 0 && r.right <= window.innerWidth && r.bottom <= tr.top + 2),
          node: document.getElementById('net-at-node')?.textContent?.trim() || '',
          ports,
          counters: {
            total: Number(document.getElementById('net-cnt-total')?.textContent || 0),
            aarp: Number(document.getElementById('net-cnt-aarp')?.textContent || 0),
            nbp: Number(document.getElementById('net-cnt-nbp')?.textContent || 0),
            atp: Number(document.getElementById('net-cnt-atp')?.textContent || 0),
            aspAfp: Number(document.getElementById('net-cnt-asp')?.textContent || 0),
            pap: Number(document.getElementById('net-cnt-pap')?.textContent || 0),
          },
          gateway: document.getElementById('net-vnet-gateway')?.textContent?.trim() || '',
          leases: document.getElementById('net-vnet-leases-summary')?.textContent?.trim() || '',
          listeners: document.getElementById('net-vnet-listeners')?.textContent?.trim() || '',
          wispStatus: document.getElementById('net-wisp-status')?.textContent?.trim() || '',
          wispFormHidden: Boolean(document.getElementById('net-wisp-form')?.classList.contains('hidden')),
          hasCustomBtn: Boolean(document.getElementById('net-wisp-custom-btn')),
          p2pStatus: document.getElementById('net-p2p-status')?.textContent?.trim() || '',
          hasDuplicateSerialRow: Boolean(document.getElementById('net-serial-status')),
          hasRescanBtn: Boolean(document.getElementById('net-rescan-btn')),
        };
      })()
    `);
    console.log('==> Live Network Status Popover:', JSON.stringify(netPopoverInfo, null, 2));
    if (!netPopoverInfo.visible) throw new Error('Expected #network-popover to open when clicking #tray-network-btn');
    if (!netPopoverInfo.trayMenuClosed) throw new Error('Expected opening #network-popover to close #tray-menu');
    if (!netPopoverInfo.inViewport) throw new Error('Expected #network-popover to fit cleanly above system tray inside viewport');
    if (netPopoverInfo.hasDuplicateSerialRow) throw new Error('Expected duplicate #net-serial-status row to be removed from #network-popover');
    if (netPopoverInfo.hasRescanBtn) throw new Error('Expected #net-rescan-btn to be removed from #network-popover');
    if (!netPopoverInfo.hasCustomBtn) throw new Error('Expected #net-wisp-custom-btn in Wisp preset row');
    if (!netPopoverInfo.wispFormHidden) throw new Error('Expected #net-wisp-form to be hidden when Off/Mercury/Anura is selected');
    if (!netPopoverInfo.node || netPopoverInfo.node === 'Starting…') {
      throw new Error(`Expected acquired AppleTalk node address in popover, got "${netPopoverInfo.node}"`);
    }
    const portNames = netPopoverInfo.ports.map((p) => p.name);
    if (!portNames.includes('AfterTalk') || !portNames.includes('System 7.5.5')) {
      throw new Error(`Expected AfterTalk & System 7.5.5 in popover ports list, got: ${JSON.stringify(portNames)}`);
    }
    if (netPopoverInfo.counters.total <= 0 || netPopoverInfo.counters.aarp <= 0 || netPopoverInfo.counters.nbp <= 0 || netPopoverInfo.counters.atp <= 0 || netPopoverInfo.counters.aspAfp <= 0) {
      throw new Error(`Expected live non-zero AppleTalk frame counters in popover, got: ${JSON.stringify(netPopoverInfo.counters)}`);
    }
    if (!netPopoverInfo.gateway.includes('10.0.2.1')) {
      throw new Error(`Expected 10.0.2.1 gateway in popover, got "${netPopoverInfo.gateway}"`);
    }
    if (netPopoverInfo.wispStatus !== 'Off') {
      throw new Error(`Expected Wisp uplink to be Off under ?wisp=off, got "${netPopoverInfo.wispStatus}"`);
    }

    await setColorScheme('light');
    await waitFrames(cdp, 12);
    await cdp.screenshot(path.join(shotsDir, '16-network-popover-light.png'));
    console.log('==> Captured 16-network-popover-light.png');

    await setColorScheme('dark');
    await waitFrames(cdp, 12);
    await cdp.screenshot(path.join(shotsDir, '17-network-popover-dark.png'));
    console.log('==> Captured 17-network-popover-dark.png');

    await setColorScheme('light');
    await waitFrames(cdp, 8);

    // Verify clicking "Custom" reveals & focuses the custom Wisp URL form, and clicking "Off" collapses it again!
    const customToggleCheck = await cdp.eval(`
      (function() {
        document.getElementById('net-wisp-custom-btn')?.click();
        const expanded = !document.getElementById('net-wisp-form')?.classList.contains('hidden');
        const customActive = Boolean(document.getElementById('net-wisp-custom-btn')?.classList.contains('is-active'));
        const inputFocused = document.activeElement === document.getElementById('net-wisp-url');
        document.getElementById('net-wisp-off-btn')?.click();
        const collapsedAfterOff = Boolean(document.getElementById('net-wisp-form')?.classList.contains('hidden'));
        return { expanded, customActive, inputFocused, collapsedAfterOff };
      })()
    `);
    console.log('==> Wisp Custom toggle check:', JSON.stringify(customToggleCheck));
    if (!customToggleCheck.expanded || !customToggleCheck.customActive || !customToggleCheck.inputFocused || !customToggleCheck.collapsedAfterOff) {
      throw new Error(`Wisp Custom toggle verification failed: ${JSON.stringify(customToggleCheck)}`);
    }

    // Verify Escape dismisses #network-popover cleanly
    await browserKey('Escape', 'Escape', 27);
    await sleep(100);
    const closedByEsc = await cdp.eval(`document.getElementById('network-popover')?.classList.contains('hidden')`);
    if (!closedByEsc) throw new Error('Expected Escape key to dismiss #network-popover');

    // Re-open and verify clicking outside dismisses #network-popover cleanly
    await browserClick(netBtnInfo.x, netBtnInfo.y);
    await sleep(120);
    await browserClick(40, 40);
    await sleep(120);
    const closedByOutside = await cdp.eval(`document.getElementById('network-popover')?.classList.contains('hidden')`);
    if (!closedByOutside) throw new Error('Expected clicking outside to dismiss #network-popover');
    console.log('==> Confirmed Network Status tray icon, popover, Rescan, Escape, and outside-click dismissal!');

    // Step F: Verify the dedicated WebSerial system tray icon & Platinum popover!
    // Open #network-popover first, then click #tray-serial-btn to prove mutual exclusion across all 3 tray popups.
    await browserClick(netBtnInfo.x, netBtnInfo.y);
    await sleep(120);

    const serialBtnInfo = await cdp.eval(`
      (function() {
        const btn = document.getElementById('tray-serial-btn');
        const dot = document.getElementById('tray-serial-dot');
        if (!btn) return null;
        const r = btn.getBoundingClientRect();
        return {
          x: Math.round(r.left + r.width / 2),
          y: Math.round(r.top + r.height / 2),
          title: btn.title || '',
          dotConnected: Boolean(dot && dot.classList.contains('is-connected')),
        };
      })()
    `);
    if (!serialBtnInfo) throw new Error('#tray-serial-btn not found in system tray');
    console.log('==> WebSerial tray button info:', JSON.stringify(serialBtnInfo));
    if (serialBtnInfo.dotConnected) throw new Error('Expected #tray-serial-dot to start idle (not connected)');

    // Install a mock navigator.serial provider to test full ARAP + TashTalk connect/disconnect + traffic LED!
    await cdp.eval(`
      (function() {
        window.__origSerialDescriptor = Object.getOwnPropertyDescriptor(Navigator.prototype, 'serial')
          || Object.getOwnPropertyDescriptor(navigator, 'serial');
        function makeMockSerialPort(vid, pid) {
          let closed = false;
          let rxController = null;
          const readable = new ReadableStream({
            start(controller) { rxController = controller; },
            cancel() { closed = true; },
          });
          const writable = new WritableStream({
            write() {},
            close() { closed = true; },
          });
          return {
            _pushRx(bytes) { if (!closed && rxController) rxController.enqueue(new Uint8Array(bytes)); },
            getInfo() { return { usbVendorId: vid, usbProductId: pid }; },
            async open() { closed = false; },
            async close() { closed = true; },
            addEventListener() {},
            removeEventListener() {},
            readable,
            writable,
          };
        }
        let callIndex = 0;
        window.__mockSerialPorts = [];
        Object.defineProperty(navigator, 'serial', {
          configurable: true,
          value: {
            addEventListener() {},
            removeEventListener() {},
            async requestPort() {
              const idx = callIndex++;
              const port = idx === 0 ? makeMockSerialPort(0x0403, 0x6001) : makeMockSerialPort(0x04d8, 0x00dd);
              window.__mockSerialPorts.push(port);
              return port;
            },
          },
        });
      })()
    `);

    console.log(`==> Clicking WebSerial tray icon at (${serialBtnInfo.x}, ${serialBtnInfo.y})...`);
    await browserClick(serialBtnInfo.x, serialBtnInfo.y);
    await sleep(160);

    const serialOpenInfo = await cdp.eval(`
      (function() {
        const pop = document.getElementById('serial-popover');
        const netPop = document.getElementById('network-popover');
        const trayMenu = document.getElementById('tray-menu');
        const trayEl = document.getElementById('system-tray');
        const r = pop ? pop.getBoundingClientRect() : null;
        const tr = trayEl ? trayEl.getBoundingClientRect() : null;
        const arapBtn = document.getElementById('serial-arap-btn');
        const ttBtn = document.getElementById('serial-tashtalk-btn');
        const baudOpts = Array.from(document.querySelectorAll('#serial-arap-baud option')).map((o) => o.value);
        return {
          visible: Boolean(pop && !pop.classList.contains('hidden')),
          netClosed: Boolean(netPop && netPop.classList.contains('hidden')),
          trayClosed: Boolean(trayMenu && trayMenu.classList.contains('hidden')),
          inViewport: Boolean(r && r.left >= 0 && r.top >= 0 && r.right <= window.innerWidth && r.bottom <= tr.top + 2),
          unsupportedHidden: Boolean(document.getElementById('serial-unsupported-note')?.classList.contains('hidden')),
          defaultBaud: document.getElementById('serial-arap-baud')?.value,
          baudOpts,
          arapBtnText: arapBtn?.textContent?.trim(),
          arapDisabled: Boolean(arapBtn?.disabled),
          ttBtnText: ttBtn?.textContent?.trim(),
          ttDisabled: Boolean(ttBtn?.disabled),
        };
      })()
    `);
    console.log('==> WebSerial popover initial state:', JSON.stringify(serialOpenInfo));
    if (!serialOpenInfo.visible) throw new Error('Expected #serial-popover to open on clicking #tray-serial-btn');
    if (!serialOpenInfo.netClosed || !serialOpenInfo.trayClosed) throw new Error('Expected #serial-popover to close #network-popover and #tray-menu');
    if (!serialOpenInfo.inViewport) throw new Error('Expected #serial-popover to fit cleanly above tray');
    if (!serialOpenInfo.unsupportedHidden) throw new Error('Expected unsupported notice hidden when navigator.serial is present');
    if (serialOpenInfo.defaultBaud !== '57600') throw new Error(`Expected default ARAP baud 57600, got ${serialOpenInfo.defaultBaud}`);
    for (const rate of ['57600', '115200', '38400', '19200']) {
      if (!serialOpenInfo.baudOpts.includes(rate)) throw new Error(`Missing ARAP baud rate ${rate}`);
    }

    // Connect ARAP serial port via popover button, inject mock RX bytes, verify live status & LED
    const serialConnected = await cdp.eval(`
      (async function() {
        document.getElementById('serial-arap-btn').click();
        await new Promise((r) => setTimeout(r, 120));
        window.__mockSerialPorts[0]?._pushRx([0x41, 0x54, 0x0d, 0x0a, 0x4f, 0x4b, 0x0d, 0x0a]);
        await new Promise((r) => setTimeout(r, 120));
        document.getElementById('serial-tashtalk-btn').click();
        await new Promise((r) => setTimeout(r, 140));
        return {
          headerState: document.getElementById('serial-header-state')?.textContent?.trim(),
          arapStatus: document.getElementById('serial-arap-status')?.textContent?.trim(),
          arapBtn: document.getElementById('serial-arap-btn')?.textContent?.trim(),
          arapBaudDisabled: Boolean(document.getElementById('serial-arap-baud')?.disabled),
          arapRx: document.getElementById('serial-arap-rx')?.textContent?.trim(),
          ttStatus: document.getElementById('serial-tashtalk-status')?.textContent?.trim(),
          ttBtn: document.getElementById('serial-tashtalk-btn')?.textContent?.trim(),
          dotConnected: Boolean(document.getElementById('tray-serial-dot')?.classList.contains('is-connected')),
          trayTitle: document.getElementById('tray-serial-btn')?.title || '',
        };
      })()
    `);
    console.log('==> WebSerial popover connected state:', JSON.stringify(serialConnected));
    if (!serialConnected.dotConnected || serialConnected.arapBtn !== 'Disconnect' || serialConnected.ttBtn !== 'Disconnect') {
      throw new Error(`Expected ARAP & TashTalk connected via #serial-popover, got: ${JSON.stringify(serialConnected)}`);
    }
    if (!serialConnected.arapBaudDisabled || serialConnected.arapRx === '0 B') {
      throw new Error(`Expected ARAP baud disabled while connected and non-zero RX bytes, got: ${JSON.stringify(serialConnected)}`);
    }

    await setColorScheme('light');
    await waitFrames(cdp, 12);
    await cdp.screenshot(path.join(shotsDir, '18-serial-popover-light.png'));
    console.log('==> Captured 18-serial-popover-light.png');

    await setColorScheme('dark');
    await waitFrames(cdp, 12);
    await cdp.screenshot(path.join(shotsDir, '19-serial-popover-dark.png'));
    console.log('==> Captured 19-serial-popover-dark.png');

    // Disconnect both via popover buttons and verify clean return to Idle
    const serialDisconnected = await cdp.eval(`
      (async function() {
        document.getElementById('serial-arap-btn').click();
        await new Promise((r) => setTimeout(r, 120));
        document.getElementById('serial-tashtalk-btn').click();
        await new Promise((r) => setTimeout(r, 120));
        return {
          arapBtn: document.getElementById('serial-arap-btn')?.textContent?.trim(),
          ttBtn: document.getElementById('serial-tashtalk-btn')?.textContent?.trim(),
          arapStatus: document.getElementById('serial-arap-status')?.textContent?.trim(),
          ttStatus: document.getElementById('serial-tashtalk-status')?.textContent?.trim(),
          dotConnected: Boolean(document.getElementById('tray-serial-dot')?.classList.contains('is-connected')),
        };
      })()
    `);
    if (serialDisconnected.dotConnected || serialDisconnected.arapBtn !== 'Connect Serial Port…' || serialDisconnected.ttBtn !== 'Connect TashTalk…') {
      throw new Error(`Expected clean disconnect of ARAP & TashTalk, got: ${JSON.stringify(serialDisconnected)}`);
    }

    // Verify unsupported browser message & disabled connect buttons when navigator.serial is absent
    const serialUnsupported = await cdp.eval(`
      (function() {
        Object.defineProperty(navigator, 'serial', { configurable: true, value: undefined });
        window.afterTalkDemo.closeSerialPopover();
        window.afterTalkDemo.openSerialPopover();
        const note = document.getElementById('serial-unsupported-note');
        const res = {
          noteVisible: Boolean(note && !note.classList.contains('hidden')),
          noteText: note?.textContent?.trim() || '',
          arapDisabled: Boolean(document.getElementById('serial-arap-btn')?.disabled),
          ttDisabled: Boolean(document.getElementById('serial-tashtalk-btn')?.disabled),
          baudDisabled: Boolean(document.getElementById('serial-arap-baud')?.disabled),
        };
        if (window.__origSerialDescriptor) {
          Object.defineProperty(navigator, 'serial', window.__origSerialDescriptor);
        } else {
          delete navigator.serial;
        }
        return res;
      })()
    `);
    console.log('==> WebSerial unsupported-browser check:', JSON.stringify(serialUnsupported));
    if (!serialUnsupported.noteVisible
        || !serialUnsupported.noteText.includes('Chromium-based browser')
        || !serialUnsupported.arapDisabled
        || !serialUnsupported.ttDisabled
        || !serialUnsupported.baudDisabled) {
      throw new Error(`Expected clean unsupported WebSerial message & disabled controls, got: ${JSON.stringify(serialUnsupported)}`);
    }

    // Verify Escape and outside-click dismiss #serial-popover cleanly
    await setColorScheme('light');
    await waitFrames(cdp, 6);
    await browserKey('Escape', 'Escape', 27);
    await sleep(100);
    const serialClosedByEsc = await cdp.eval(`document.getElementById('serial-popover')?.classList.contains('hidden')`);
    if (!serialClosedByEsc) throw new Error('Expected Escape key to dismiss #serial-popover');

    await browserClick(serialBtnInfo.x, serialBtnInfo.y);
    await sleep(120);
    await browserClick(40, 40);
    await sleep(120);
    const serialClosedByOutside = await cdp.eval(`document.getElementById('serial-popover')?.classList.contains('hidden')`);
    if (!serialClosedByOutside) throw new Error('Expected outside click to dismiss #serial-popover');
    console.log('==> Confirmed WebSerial tray icon, popover, mock connect/disconnect, unsupported message, Escape, and outside-click dismissal!');

    // Step G: Verify default `/demo/` boot (WITHOUT `?wisp=off`) auto-enables Wisp (`mercury`) cleanly!
    const defaultWispTabTarget = await (await fetch(
      `http://127.0.0.1:${debugPort}/json/new?about:blank`,
      { method: 'PUT' },
    )).json();
    const wispTabCdp = new CDPClient(defaultWispTabTarget.webSocketDebuggerUrl);
    await wispTabCdp.ready;
    try {
      await wispTabCdp.send('Runtime.enable');
      await wispTabCdp.send('Page.enable');
      await wispTabCdp.send('Emulation.setDeviceMetricsOverride', {
        width: 1440,
        height: 900,
        deviceScaleFactor: 2,
        mobile: false,
      });
      // Intercept WebSocket strictly for the default Mercury relay URL so zero external network traffic runs in CI!
      await wispTabCdp.send('Page.addScriptToEvaluateOnNewDocument', {
        source: `
          (function() {
            const NativeWS = window.WebSocket;
            window.__wispAutoConnectUrls = [];
            window.__wispMockSockets = [];
            window.WebSocket = function(url, protocols) {
              if (String(url).includes('wisp.mercurywork.shop')) {
                window.__wispAutoConnectUrls.push(String(url));
                const sock = {
                  url: String(url),
                  binaryType: 'arraybuffer',
                  readyState: 0,
                  onopen: null, onmessage: null, onclose: null, onerror: null,
                  send() {},
                  close() { this.readyState = 3; this.onclose?.(); },
                  _emitOpen() { this.readyState = 1; this.onopen?.(); },
                  _emitClose() { this.readyState = 3; this.onclose?.(); },
                };
                window.__wispMockSockets.push(sock);
                return sock;
              }
              return protocols ? new NativeWS(url, protocols) : new NativeWS(url);
            };
            window.WebSocket.prototype = NativeWS.prototype;
          })();
        `,
      });
      await wispTabCdp.send('Page.navigate', { url: `http://127.0.0.1:${port}/?noautoboot=1&profile=wisp-default-test&ephemeral=1` });
      const wispWaitStart = Date.now();
      let wispTabReady = false;
      while (Date.now() - wispWaitStart < 45000) {
        const ready = await wispTabCdp.eval(`Boolean(window.afterTalkDemo?.isReady && window.afterTalkDemo.getAfterTalkStatus()?.nodeAddress)`);
        if (ready) { wispTabReady = true; break; }
        await sleep(200);
      }
      if (!wispTabReady) throw new Error('Timed out waiting for default-Wisp verification tab to boot');

      const defaultWispCheck = await wispTabCdp.eval(`
        (async function() {
          const initialStatus = window.afterTalkDemo.wisp.status();
          window.afterTalkDemo.openNetworkPopover();
          const connectingText = document.getElementById('net-wisp-status')?.textContent?.trim();

          window.__wispMockSockets[0]?._emitOpen();
          await new Promise((r) => setTimeout(r, 60));
          const connectedStatus = window.afterTalkDemo.wisp.status();
          const connectedText = document.getElementById('net-wisp-status')?.textContent?.trim();
          const dotBlue = Boolean(document.getElementById('tray-network-dot')?.classList.contains('is-wisp-connected'));

          return {
            urls: window.__wispAutoConnectUrls,
            initialStatus,
            connectingText,
            connectedStatus,
            connectedText,
            dotBlue,
          };
        })()
      `);
      console.log('==> Default Wisp auto-connect E2E check:', JSON.stringify(defaultWispCheck));
      if (!defaultWispCheck.urls.some((u) => u.includes('wisp.mercurywork.shop'))) {
        throw new Error(`Expected default boot to attempt Mercury Wisp auto-connect, got URLs: ${JSON.stringify(defaultWispCheck.urls)}`);
      }
      if (!defaultWispCheck.initialStatus?.enabled || defaultWispCheck.connectingText !== 'Connecting…') {
        throw new Error(`Expected initial default Wisp state Connecting…, got: ${JSON.stringify(defaultWispCheck)}`);
      }
      if (!defaultWispCheck.connectedStatus?.connected || defaultWispCheck.connectedText !== 'Connected (Mercury)' || !defaultWispCheck.dotBlue) {
        throw new Error(`Expected Connected (Mercury) after socket open, got: ${JSON.stringify(defaultWispCheck)}`);
      }

      // Capture Light & Dark screenshots of the updated Network popover showing Connected (Mercury) & 3-icon tray!
      await wispTabCdp.send('Emulation.setEmulatedMedia', { features: [{ name: 'prefers-color-scheme', value: 'light' }] });
      await waitFrames(wispTabCdp, 12);
      await wispTabCdp.screenshot(path.join(shotsDir, '20-network-wisp-connected-light.png'));
      console.log('==> Captured 20-network-wisp-connected-light.png');

      await wispTabCdp.send('Emulation.setEmulatedMedia', { features: [{ name: 'prefers-color-scheme', value: 'dark' }] });
      await waitFrames(wispTabCdp, 12);
      await wispTabCdp.screenshot(path.join(shotsDir, '21-network-wisp-connected-dark.png'));
      console.log('==> Captured 21-network-wisp-connected-dark.png');

      // Simulate relay unreachable / disconnect -> graceful Offline / Relay unavailable state
      const offlineCheck = await wispTabCdp.eval(`
        (async function() {
          window.__wispMockSockets[0]?._emitClose();
          await new Promise((r) => setTimeout(r, 60));
          return {
            status: window.afterTalkDemo.wisp.status(),
            text: document.getElementById('net-wisp-status')?.textContent?.trim(),
          };
        })()
      `);
      console.log('==> Default Wisp unreachable fallback check:', JSON.stringify(offlineCheck));
      if (offlineCheck.status?.state !== 'unavailable' || offlineCheck.text !== 'Offline / Relay unavailable') {
        throw new Error(`Expected Offline / Relay unavailable when relay drops, got: ${JSON.stringify(offlineCheck)}`);
      }
    } finally {
      wispTabCdp.close();
      await fetch(`http://127.0.0.1:${debugPort}/json/close/${defaultWispTabTarget.id}`).catch(() => {});
    }

    const afterChooser = await cdp.eval(`({
      sw: window.afterTalkDemo.getSwitchSnapshot(),
      aftertalk: window.afterTalkDemo.getAfterTalkStatus(),
      rects: window.afterTalkDemo.getAfterTalkWindowRects(),
    })`);
    console.log('==> Final Bidirectional L2 Switch Stats:', JSON.stringify(afterChooser.sw.stats));
    console.log('==> Final Bidirectional AfterTalk Status:', JSON.stringify(afterChooser.aftertalk, null, 2));
    console.log('==> Final Floating AfterTalk Window Rects:', JSON.stringify(afterChooser.rects));

    // Cleanly stop System 7.5.5, then verify double-clicking its desktop icon re-launches it cleanly!
    await cdp.eval(`window.afterTalkDemo.stopMachine('system-7.5.5')`);
    await sleep(300);
    const iconRect = await cdp.eval(`
      (function() {
        const el = document.querySelector('[data-icon-id="system-7.5.5"]');
        if (!el) return null;
        const r = el.getBoundingClientRect();
        return { x: r.left + r.width / 2, y: r.top + r.height / 2 };
      })()
    `);
    if (!iconRect) throw new Error('System 7.5.5 desktop icon not found for relaunch check');
    await cdp.doubleClick(iconRect.x, iconRect.y);
    await sleep(600);
    const relaunched = await cdp.eval(`window.afterTalkDemo.getMachine('system-7.5.5')`);
    if (!relaunched || !['loading', 'booting', 'running'].includes(relaunched.state)) {
      throw new Error(`Expected double-clicking System 7.5.5 desktop icon after close to relaunch it, got ${JSON.stringify(relaunched)}`);
    }
    console.log(`==> Confirmed double-clicking System 7.5.5 icon re-launches it (state=${relaunched.state})`);
    await cdp.eval(`window.afterTalkDemo.stopMachine('system-7.5.5')`);
    await sleep(300);
    console.log('==> Recent frames after Chooser & AFP mount:');
    for (const f of afterChooser.sw.recentFrames.slice(-25)) {
      console.log(`    [${f.t}ms] ${f.fromPortId} -> [${f.toPortIds.join(',')}] ${f.srcMac} -> ${f.dstMac} (${f.byteLength}B) ${f.kind} ddp=${f.ddpType} nbp=${f.nbpFunc} aarp=${f.aarpFunc}`);
    }

    if (consoleLogs.length > 0) {
      console.log('==> Browser console output:');
      for (const line of consoleLogs.slice(-30)) console.log('   ', line);
    }

    const failures = [];
    if (consoleErrors.length > 0) failures.push(`Console errors (${consoleErrors.length}): ${consoleErrors.join('; ')}`);
    if (pageExceptions.length > 0) failures.push(`Uncaught page exceptions (${pageExceptions.length}): ${pageExceptions.join('; ')}`);
    if (failedRequests.length > 0) failures.push(`Failed network requests (${failedRequests.length}): ${failedRequests.join('; ')}`);
    if (finalState.atStats.glErrors !== 0) failures.push(`WebGL errors: ${finalState.atStats.glErrors}`);
    if ((finalState.sw.stats.perPortTx['aftertalk'] || 0) === 0) failures.push('AfterTalk transmitted 0 Ethernet frames');
    if ((finalState.sw.stats.perPortRx['aftertalk'] || 0) === 0) failures.push('AfterTalk received 0 Ethernet frames');
    if ((finalState.sw.stats.perPortTx['system-7.5.5'] || 0) === 0) failures.push('System 7.5.5 transmitted 0 Ethernet frames');
    if ((finalState.sw.stats.perPortRx['system-7.5.5'] || 0) === 0) failures.push('System 7.5.5 received 0 Ethernet frames');
    if (finalState.sw.stats.aarpFrames === 0) failures.push('Observed 0 AARP frames on L2 switch');
    if (finalState.sw.stats.ddpFrames === 0) failures.push('Observed 0 EtherTalk DDP frames on L2 switch');
    if (finalState.sw.stats.nbpFrames === 0) failures.push('Observed 0 NBP frames on L2 switch');
    if (afterChooser.sw.stats.unicastFrames === 0) failures.push('Observed 0 unicast frames after Chooser/AFP exchange');
    if (afterChooser.sw.stats.atpFrames === 0) failures.push('Observed 0 ATP/ASP/AFP frames after mounting AfterTalk Shared');
    const sawClassicMacNBP = (afterChooser.aftertalk?.discoveredServers || []).some(
      (s) => s.object === 'Quadra 650' && s.type === 'AFPServer',
    );
    if (!sawClassicMacNBP) failures.push('AfterTalk did not discover live Quadra 650 AFPServer on virtual LAN');
    if ((afterChooser.aftertalk?.discoveredServers || []).some((s) => s.object === 'AfterTalk')) {
      failures.push('AfterTalk listed its own AFPServer in its Chooser list');
    }
    if ((afterChooser.aftertalk?.browserSessions || []).length === 0) {
      failures.push('AfterTalk did not keep Quadra 650 File Browser window open');
    }
    if ((afterChooser.rects || []).length < 2) {
      failures.push(`Expected >= 2 independent floating AfterTalk windows (Chooser + File Browser), got ${(afterChooser.rects || []).length}`);
    }
    const recordedPDFJob = (afterChooser.aftertalk?.printServer?.jobs || []).find(
      (j) => j.format === 'PDF' && Boolean(j.outputPath),
    );
    if (!recordedPDFJob) {
      failures.push(`Expected AfterTalk PrintSharingService to record a completed PDF job with outputPath, got ${JSON.stringify(afterChooser.aftertalk?.printServer)}`);
    }

    if (failures.length > 0) {
      throw new Error('Demo verification FAILED:\n - ' + failures.join('\n - '));
    }

    console.log('==> SUCCESS: Live bidirectional EtherTalk Phase 2 verified between AfterTalkGUI.wasm and System 7.5.5!');
  } finally {
    cdp.close();
    chrome.kill('SIGTERM');
    server.close();
  }
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
