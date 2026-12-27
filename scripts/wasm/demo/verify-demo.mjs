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
  const url = `http://127.0.0.1:${port}/`;
  console.log(`==> Serving ${distDir} at ${url} (COOP/COEP enabled)`);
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
      if (probe?.ready && probe.status?.nodeAddress && probe.status?.serverRunning && probe.stats?.frameCount >= 20) {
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

    await cdp.eval(`window.afterTalkDemo.setTheme('light')`);
    await waitFrames(cdp, 12);
    await cdp.screenshot(path.join(shotsDir, '01-desktop-initial-light.png'));
    console.log('==> Captured 01-desktop-initial-light.png');

    // 2. Double-click the System 7.5.5 desktop icon to boot real Basilisk II Classic Mac!
    const iconRect = await cdp.eval(`
      (function() {
        const el = document.querySelector('[data-icon-id="system-7.5.5"]');
        if (!el) return null;
        const r = el.getBoundingClientRect();
        return { x: r.left + r.width / 2, y: r.top + r.height / 2 };
      })()
    `);
    if (!iconRect) throw new Error('System 7.5.5 desktop icon not found');
    console.log(`==> Double-clicking System 7.5.5 icon at (${Math.round(iconRect.x)}, ${Math.round(iconRect.y)})...`);
    await cdp.doubleClick(iconRect.x, iconRect.y);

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

    // Focus AfterTalk briefly and capture Light & Dark side-by-side desktop screenshots!
    await cdp.eval(`window.afterTalkDemo.setTheme('light')`);
    await waitFrames(cdp, 12);
    await cdp.screenshot(path.join(shotsDir, '03-both-running-light.png'));
    console.log('==> Captured 03-both-running-light.png');

    await cdp.eval(`window.afterTalkDemo.setTheme('dark')`);
    await waitFrames(cdp, 12);
    await cdp.screenshot(path.join(shotsDir, '04-both-running-dark.png'));
    console.log('==> Captured 04-both-running-dark.png');

    // Interactive Classic Mac Apple Menu -> Chooser -> AppleShare live EtherTalk NBP + AFP test!
    await cdp.eval(`window.afterTalkDemo.setTheme('light')`);
    await waitFrames(cdp, 6);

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

    // Focus System 7.5.5 window, wait briefly for Startup Items ("Infinite HD") to finish opening,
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

    // Now select "AfterTalk" in System 7.5.5's Chooser list (guest x=380, y=110) and double-click it
    // to connect via Guest over real EtherTalk Phase 2 -> ASP -> AFP 2.2!
    console.log('==> Connecting from System 7.5.5 Chooser to AfterTalk AFP server...');
    await macClick(380, 110, 2);
    await sleep(2000);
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
    await sleep(2200);
    await cdp.screenshot(path.join(shotsDir, '08-sys755-volume-picker.png'));
    console.log('==> Captured 08-sys755-volume-picker.png');

    await cdp.eval(`
      (async () => {
        const m = window.afterTalkDemo.getMachine('system-7.5.5');
        m.sendKey('Enter', true);
        await new Promise(r => setTimeout(r, 80));
        m.sendKey('Enter', false);
      })()
    `);
    await sleep(2500);
    // Close Chooser window (click its close box at x=98, y=73) so we see AfterTalk Shared mounted on Desktop!
    await macClick(98, 73, 1);
    await sleep(1200);
    // Double-click "AfterTalk Shared" network volume on System 7.5.5's desktop (x=576, y=355)
    // to enumerate & display live files served over EtherTalk Phase 2 AFP 2.2 from AfterTalkGUI.wasm!
    console.log('==> Double-clicking mounted "AfterTalk Shared" volume on System 7.5.5 desktop...');
    await macClick(576, 355, 2);
    await sleep(2500);
    await cdp.eval(`window.afterTalkDemo.triggerNBPRefresh()`);
    await sleep(1500);
    await cdp.screenshot(path.join(shotsDir, '09-sys755-mounted-desktop.png'));
    console.log('==> Captured 09-sys755-mounted-desktop.png');

    const afterChooser = await cdp.eval(`({
      sw: window.afterTalkDemo.getSwitchSnapshot(),
      aftertalk: window.afterTalkDemo.getAfterTalkStatus(),
    })`);
    console.log('==> After System 7.5.5 Chooser & AFP mount, L2 Switch Stats:', JSON.stringify(afterChooser.sw.stats));
    console.log('==> AfterTalk Status after System 7.5.5 AppleTalk active:', JSON.stringify(afterChooser.aftertalk, null, 2));

    // Also switch AfterTalk Chooser to Dark Platinum for final Dark hero shot with live mounted volume!
    await cdp.eval(`window.afterTalkDemo.setTheme('dark')`);
    await waitFrames(cdp, 12);
    await cdp.screenshot(path.join(shotsDir, '10-both-mounted-dark.png'));
    console.log('==> Captured 10-both-mounted-dark.png');

    // Cleanly stop System 7.5.5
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
    const sawClassicMacNBP = (afterChooser.aftertalk?.allNBPEntries || []).some(
      (e) => e.network !== afterChooser.aftertalk?.discoveredServers?.[0]?.network || e.node !== afterChooser.aftertalk?.discoveredServers?.[0]?.node,
    );
    if (!sawClassicMacNBP) failures.push('AfterTalk did not discover live System 7.5.5 NBP entity on virtual LAN');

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
