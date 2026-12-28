#!/usr/bin/env node
// verify-persistence-lock.mjs
// Headless Chromium (1440x900 @ 2x, COOP/COEP isolated) end-to-end verification
// and Light/Dark Retina screenshot capture for:
//   1. Full browser persistence (P2P NodeIdentity peerID/peerCode/fingerprint/virtualNetwork,
//      virtual MAC, UserDefaults settings, AfterTalk Shared AFP files, WASI VFS) across reloads.
//   2. Single-tab Web Lock (`navigator.locks`) blocking a second tab with the Mac OS 9 Platinum
//      "AfterTalk is open in another tab" dialog (without booting WASM or emulators).
//   3. Graceful BroadcastChannel handoff ("Open Here") flushing Tab 1, transitioning Tab 1 to
//      the handed-off notice, and booting Tab 2 cleanly with the persisted P2P identity & files.
//   4. Reset Demo Data clearing IndexedDB + localStorage for the current profile cleanly.
//
// Usage:
//   node scripts/wasm/demo/verify-persistence-lock.mjs [dist-dir] [shots-dir]

import { spawn } from 'node:child_process';
import fs from 'node:fs';
import http from 'node:http';
import path from 'node:path';

const distDir = path.resolve(process.argv[2] || '.build-wasm-demo/dist');
const shotsDir = path.resolve(process.argv[3] || '/tmp/aftertalk-persistence-shots');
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
  throw new Error('Could not find Chromium/Chrome binary; set CHROME_PATH');
}

function startServer(rootDir) {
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
    server.listen(0, '127.0.0.1', () => resolve({ server, port: server.address().port }));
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
        if (msg.error) reject(new Error(msg.error.message || JSON.stringify(msg.error)));
        else resolve(msg.result);
      } else if (msg.method) {
        for (const fn of this.handlers.get(msg.method) || []) fn(msg.params);
      }
    });
  }
  send(method, params = {}) {
    const id = this.nextId++;
    return new Promise((resolve, reject) => {
      this.pending.set(id, { resolve, reject });
      this.ws.send(JSON.stringify({ id, method, params }));
    });
  }
  on(method, fn) {
    if (!this.handlers.has(method)) this.handlers.set(method, []);
    this.handlers.get(method).push(fn);
  }
  async eval(expr) {
    const res = await this.send('Runtime.evaluate', {
      expression: expr,
      awaitPromise: true,
      returnByValue: true,
    });
    if (res.exceptionDetails) {
      throw new Error(`JS exception: ${res.exceptionDetails.exception?.description || res.exceptionDetails.text}`);
    }
    return res.result?.value;
  }
  async screenshot(outPath) {
    const { data } = await this.send('Page.captureScreenshot', { format: 'png' });
    fs.writeFileSync(outPath, Buffer.from(data, 'base64'));
  }
  close() {
    try { this.ws.close(); } catch {}
  }
}

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

async function waitFrames(cdp, count = 12) {
  await cdp.eval(`new Promise((resolve) => {
    let n = ${count};
    const step = () => { if (--n <= 0) resolve(); else requestAnimationFrame(step); };
    requestAnimationFrame(step);
  })`);
}

async function waitForDemoReady(cdp, timeoutMs = 45_000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    const st = await cdp.eval(`window.afterTalkDemo?.isReady ? window.afterTalkDemo.getAfterTalkStatus() : null`);
    if (st && st.nodeAddress && st.serverRunning && st.p2pPeerID) return st;
    await sleep(200);
  }
  throw new Error('Timed out waiting for AfterTalk demo to boot');
}

async function openTab(cdpPort, url) {
  const res = await fetch(`http://127.0.0.1:${cdpPort}/json/new?${encodeURIComponent(url)}`, { method: 'PUT' });
  const target = await res.json();
  const cdp = new CDPClient(target.webSocketDebuggerUrl);
  await cdp.ready;
  await cdp.send('Page.enable');
  await cdp.send('Runtime.enable');
  await cdp.send('Console.enable');
  await cdp.send('Network.enable');
  await cdp.send('Page.bringToFront');
  await cdp.send('Emulation.setDeviceMetricsOverride', {
    width: 1440,
    height: 900,
    deviceScaleFactor: 2,
    mobile: false,
  });
  return { cdp, targetId: target.id };
}

async function setColorScheme(cdp, scheme) {
  await cdp.send('Emulation.setEmulatedMedia', {
    features: [{ name: 'prefers-color-scheme', value: scheme }],
  });
  await waitFrames(cdp, 18);
}

async function main() {
  const chromeBin = findChrome();
  const { server, port } = await startServer(distDir);
  const userDataDir = fs.mkdtempSync('/tmp/aftertalk-persist-chrome-');

  const chrome = spawn(chromeBin, [
    '--headless=new',
    '--remote-debugging-port=0',
    `--user-data-dir=${userDataDir}`,
    '--no-first-run',
    '--no-default-browser-check',
    '--disable-background-timer-throttling',
    '--disable-backgrounding-occluded-windows',
    '--disable-renderer-backgrounding',
    '--use-gl=angle',
    '--use-angle=swiftshader-webgl',
    '--enable-unsafe-swiftshader',
    '--ignore-gpu-blocklist',
    '--window-size=1440,900',
    'about:blank',
  ], { stdio: ['ignore', 'pipe', 'pipe'] });

  let cdpPort = null;
  await new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error('Chrome DevTools startup timeout')), 15_000);
    chrome.stderr.on('data', (chunk) => {
      const m = chunk.toString().match(/DevTools listening on ws:\/\/127\.0\.0\.1:(\d+)\//);
      if (m) {
        cdpPort = Number(m[1]);
        clearTimeout(timer);
        resolve();
      }
    });
    chrome.on('exit', (code) => {
      clearTimeout(timer);
      reject(new Error(`Chrome exited early with code ${code}`));
    });
  });

  const consoleErrors = [];
  const pageExceptions = [];
  const failedRequests = [];

  const attachWatchers = (cdp, label) => {
    cdp.on('Runtime.consoleAPICalled', (p) => {
      if (p.type === 'error') {
        const text = (p.args || []).map((a) => a.value ?? a.description ?? '').join(' ');
        consoleErrors.push(`[${label}] ${text}`);
      }
    });
    cdp.on('Runtime.exceptionThrown', (p) => {
      pageExceptions.push(`[${label}] ${p.exceptionDetails?.exception?.description || p.exceptionDetails?.text}`);
    });
    cdp.on('Network.loadingFailed', (p) => {
      if (p.canceled) return;
      failedRequests.push(`[${label}] ${p.errorText || 'failed'}`);
    });
  };

  let tab1 = null;
  let tab2 = null;

  try {
    const url = `http://127.0.0.1:${port}/?noautoboot=1&wisp=off&nonostr=1`;
    console.log(`==> [1/4] Booting Tab 1 at ${url}...`);
    tab1 = await openTab(cdpPort, url);
    attachWatchers(tab1.cdp, 'Tab1');

    const boot1 = await waitForDemoReady(tab1.cdp);
    const bridge1 = await tab1.cdp.eval(`window.afterTalkDemo.getP2PSnapshot()`);
    const vfs1 = await tab1.cdp.eval(`window.afterTalkDemo.getVfsPaths()`);
    console.log('==> Tab 1 initial identity:', JSON.stringify({
      p2pPeerID: boot1.p2pPeerID,
      p2pPeerCode: boot1.p2pPeerCode,
      p2pFingerprint: boot1.p2pFingerprint,
      p2pVirtualNetwork: boot1.p2pVirtualNetwork,
      mac: boot1.mac,
      bridgePeerId: bridge1?.peerId,
      vfsCount: vfs1?.length,
    }));
    if (!boot1.p2pPeerID || boot1.p2pPeerID.length < 32 || !boot1.p2pPeerCode.startsWith('aft1')) {
      throw new Error(`Invalid initial P2P identity: ${JSON.stringify(boot1)}`);
    }

    // Mutate state: change appearance setting (UserDefaults) AND write a real file to AfterTalk Shared over live AFP 2.2!
    const writeRes = await tab1.cdp.eval(`(async () => {
      window.afterTalkDemo.setAppearanceMode('dark');
      const mcp = window.afterTalkDemo.getWebMCP();
      const conn = await mcp.callTool('afp_connect', { server: 'AfterTalk', volume: 'AfterTalk Shared', credentials: { mode: 'guest' } });
      const connJson = JSON.parse(conn.content[0].text);
      if (conn.isError || !connJson.session_id) throw new Error('afp_connect failed: ' + conn.content[0].text);
      const wr = await mcp.callTool('afp_write_file', {
        session_id: connJson.session_id,
        volume: 'AfterTalk Shared',
        path: '/Persisted Note.txt',
        content: 'Hello from persistent IndexedDB AfterTalk Shared!',
        encoding: 'utf8',
      });
      await mcp.callTool('afp_disconnect', { session_id: connJson.session_id });
      if (wr.isError) throw new Error('afp_write_file failed: ' + wr.content[0].text);
      const flushStats = await window.afterTalkDemo.flushPersistence();
      return {
        statusAfterMutate: window.afterTalkDemo.getAfterTalkStatus(),
        flushStats,
        vfsPaths: window.afterTalkDemo.getVfsPaths(),
      };
    })()`);
    console.log('==> Mutated & flushed persistence:', JSON.stringify({
      appearanceMode: writeRes.statusAfterMutate.appearanceMode,
      flushStats: writeRes.flushStats,
      hasIdentityFile: writeRes.vfsPaths.includes('/home/aftertalk/.config/aftertalk/p2p_identity_wasi.json'),
      hasDefaultsPlist: writeRes.vfsPaths.includes('/home/aftertalk/.config/aftertalk/user_defaults_wasi.plist'),
      hasVolumeManifest: writeRes.vfsPaths.includes('/home/aftertalk/.config/aftertalk/shared-volume/manifest.json'),
    }));
    if (writeRes.statusAfterMutate.appearanceMode !== 2) {
      throw new Error(`Expected appearanceMode === 2 after setAppearanceMode('dark'), got ${writeRes.statusAfterMutate.appearanceMode}`);
    }

    // Reload Tab 1 and assert EVERYTHING survived!
    console.log('==> [2/4] Reloading Tab 1 and asserting P2P identity + settings + AFP file survived...');
    await tab1.cdp.send('Page.reload', { ignoreCache: true });
    const bootReload = await waitForDemoReady(tab1.cdp);
    const bridgeReload = await tab1.cdp.eval(`window.afterTalkDemo.getP2PSnapshot()`);

    const readBack = await tab1.cdp.eval(`(async () => {
      const mcp = window.afterTalkDemo.getWebMCP();
      const conn = await mcp.callTool('afp_connect', { server: 'AfterTalk', volume: 'AfterTalk Shared', credentials: { mode: 'guest' } });
      const connJson = JSON.parse(conn.content[0].text);
      const ls = await mcp.callTool('afp_ls', { session_id: connJson.session_id, volume: 'AfterTalk Shared', path: '/' });
      const rd = await mcp.callTool('afp_read_file', { session_id: connJson.session_id, volume: 'AfterTalk Shared', path: '/Persisted Note.txt', encoding: 'utf8' });
      await mcp.callTool('afp_disconnect', { session_id: connJson.session_id });
      return {
        ls: JSON.parse(ls.content[0].text),
        rd: JSON.parse(rd.content[0].text),
      };
    })()`);

    const persistedFileText = readBack.rd?.content ?? readBack.rd?.text ?? '';
    console.log('==> Post-reload verification:', JSON.stringify({
      samePeerID: bootReload.p2pPeerID === boot1.p2pPeerID,
      samePeerCode: bootReload.p2pPeerCode === boot1.p2pPeerCode,
      sameFingerprint: bootReload.p2pFingerprint === boot1.p2pFingerprint,
      sameVirtualNetwork: bootReload.p2pVirtualNetwork === boot1.p2pVirtualNetwork,
      sameMAC: bootReload.mac === boot1.mac,
      sameBridgePeerId: bridgeReload.peerId === bridge1.peerId,
      appearanceMode: bootReload.appearanceMode,
      persistedFileText,
    }));

    if (
      bootReload.p2pPeerID !== boot1.p2pPeerID ||
      bootReload.p2pPeerCode !== boot1.p2pPeerCode ||
      bootReload.p2pFingerprint !== boot1.p2pFingerprint ||
      bootReload.p2pVirtualNetwork !== boot1.p2pVirtualNetwork ||
      bootReload.mac !== boot1.mac ||
      bridgeReload.peerId !== bridge1.peerId
    ) {
      throw new Error(`Identity or MAC changed across reload! Before=${JSON.stringify(boot1)} After=${JSON.stringify(bootReload)}`);
    }
    if (bootReload.appearanceMode !== 2) {
      throw new Error(`Appearance setting did not persist across reload: got ${bootReload.appearanceMode}`);
    }
    if (persistedFileText !== 'Hello from persistent IndexedDB AfterTalk Shared!') {
      throw new Error(`Persisted AFP file content mismatch: ${JSON.stringify(readBack)}`);
    }

    // Restore appearanceMode to 'system' and flush so Light/Dark screenshots follow emulated media cleanly
    await tab1.cdp.eval(`(async () => {
      window.afterTalkDemo.setAppearanceMode('system');
      await window.afterTalkDemo.flushPersistence();
    })()`);

    // 3. Single-Tab Lock & BroadcastChannel Handoff E2E
    console.log('==> [3/4] Opening Tab 2 to same /demo/ URL while Tab 1 holds the Web Lock...');
    tab2 = await openTab(cdpPort, url);
    attachWatchers(tab2.cdp, 'Tab2');

    // Wait for Tab 2 to show the Platinum blocked dialog
    const blockDeadline = Date.now() + 15_000;
    let blockedInfo = null;
    while (Date.now() < blockDeadline) {
      blockedInfo = await tab2.cdp.eval(`({
        profileState: window.afterTalkProfile?.state || null,
        hasDemo: Boolean(window.afterTalkDemo),
        overlayVisible: Boolean(document.getElementById('profile-lock-overlay')),
        title: document.getElementById('profile-lock-title')?.textContent || '',
        body: document.getElementById('profile-lock-body')?.textContent || '',
        btnText: document.getElementById('profile-lock-action-btn')?.textContent || '',
      })`);
      if (blockedInfo.profileState === 'blocked' && blockedInfo.overlayVisible) break;
      await sleep(150);
    }
    console.log('==> Tab 2 blocked state:', JSON.stringify(blockedInfo));
    if (
      blockedInfo.profileState !== 'blocked' ||
      blockedInfo.hasDemo !== false ||
      blockedInfo.title !== 'AfterTalk is open in another tab' ||
      blockedInfo.btnText !== 'Open Here'
    ) {
      throw new Error(`Tab 2 single-tab lock check failed: ${JSON.stringify(blockedInfo)}`);
    }

    // Capture Light & Dark Retina screenshots of the Platinum blocked-tab dialog!
    await setColorScheme(tab2.cdp, 'light');
    await tab2.cdp.screenshot(path.join(shotsDir, 'profile-lock-dialog-light.png'));
    await setColorScheme(tab2.cdp, 'dark');
    await tab2.cdp.screenshot(path.join(shotsDir, 'profile-lock-dialog-dark.png'));
    console.log('==> Captured profile-lock-dialog-light.png & profile-lock-dialog-dark.png');

    // Click "Open Here" in Tab 2 to trigger graceful BroadcastChannel handoff!
    console.log('==> Clicking "Open Here" in Tab 2 to trigger BroadcastChannel handoff...');
    await tab2.cdp.eval(`document.getElementById('profile-lock-action-btn').click()`);

    const boot2 = await waitForDemoReady(tab2.cdp);
    const tab1AfterHandoff = await tab1.cdp.eval(`({
      profileState: window.afterTalkProfile?.state || null,
      overlayVisible: Boolean(document.getElementById('profile-lock-overlay')),
      title: document.getElementById('profile-lock-title')?.textContent || '',
      btnText: document.getElementById('profile-lock-action-btn')?.textContent || '',
    })`);
    const tab2FileCheck = await tab2.cdp.eval(`(async () => {
      const mcp = window.afterTalkDemo.getWebMCP();
      const conn = await mcp.callTool('afp_connect', { server: 'AfterTalk', volume: 'AfterTalk Shared', credentials: { mode: 'guest' } });
      const connJson = JSON.parse(conn.content[0].text);
      const rd = await mcp.callTool('afp_read_file', { session_id: connJson.session_id, volume: 'AfterTalk Shared', path: '/Persisted Note.txt', encoding: 'utf8' });
      await mcp.callTool('afp_disconnect', { session_id: connJson.session_id });
      return JSON.parse(rd.content[0].text);
    })()`);

    const tab2FileText = tab2FileCheck?.content ?? tab2FileCheck?.text ?? '';
    console.log('==> Post-handoff verification:', JSON.stringify({
      tab1AfterHandoff,
      tab2SamePeerID: boot2.p2pPeerID === boot1.p2pPeerID,
      tab2SameFingerprint: boot2.p2pFingerprint === boot1.p2pFingerprint,
      tab2SameMAC: boot2.mac === boot1.mac,
      tab2FileText,
    }));

    if (tab1AfterHandoff.profileState !== 'handed-off' || !tab1AfterHandoff.overlayVisible) {
      throw new Error(`Expected Tab 1 to transition to handed-off notice: ${JSON.stringify(tab1AfterHandoff)}`);
    }
    if (
      boot2.p2pPeerID !== boot1.p2pPeerID ||
      boot2.p2pFingerprint !== boot1.p2pFingerprint ||
      boot2.mac !== boot1.mac ||
      tab2FileText !== 'Hello from persistent IndexedDB AfterTalk Shared!'
    ) {
      throw new Error('Tab 2 did not preserve persisted identity/files after handoff');
    }

    // Capture Light & Dark Retina screenshots of post-handoff persisted state (Peers Settings + Virtual Network Popover)!
    await tab2.cdp.eval(`window.afterTalkDemo.serviceAction('p2p', true, 1)`);
    await tab2.cdp.eval(`window.afterTalkDemo.openNetworkPopover()`);
    await setColorScheme(tab2.cdp, 'light');
    await tab2.cdp.screenshot(path.join(shotsDir, 'persisted-state-light.png'));
    await setColorScheme(tab2.cdp, 'dark');
    await tab2.cdp.screenshot(path.join(shotsDir, 'persisted-state-dark.png'));
    await tab2.cdp.eval(`window.afterTalkDemo.closeNetworkPopover()`);
    console.log('==> Captured persisted-state-light.png & persisted-state-dark.png');

    // 4. Verify Reset Demo Data clears IndexedDB + localStorage cleanly!
    console.log('==> [4/4] Verifying Reset Demo Data clears identity & custom files cleanly...');
    await tab2.cdp.eval(`window.afterTalkDemo.resetPersistence({ reload: true })`);
    await sleep(600);
    const bootAfterReset = await waitForDemoReady(tab2.cdp);
    const lsAfterReset = await tab2.cdp.eval(`(async () => {
      const mcp = window.afterTalkDemo.getWebMCP();
      const conn = await mcp.callTool('afp_connect', { server: 'AfterTalk', volume: 'AfterTalk Shared', credentials: { mode: 'guest' } });
      const connJson = JSON.parse(conn.content[0].text);
      const ls = await mcp.callTool('afp_ls', { session_id: connJson.session_id, volume: 'AfterTalk Shared', path: '/' });
      await mcp.callTool('afp_disconnect', { session_id: connJson.session_id });
      return JSON.parse(ls.content[0].text);
    })()`);

    const resetNames = (lsAfterReset.entries || []).map((e) => e.name);
    console.log('==> Post-reset verification:', JSON.stringify({
      newPeerIDGenerated: bootAfterReset.p2pPeerID !== boot1.p2pPeerID,
      customFileRemoved: !resetNames.includes('Persisted Note.txt'),
      welcomeRestored: resetNames.includes('Read Me First'),
    }));
    if (
      bootAfterReset.p2pPeerID === boot1.p2pPeerID ||
      resetNames.includes('Persisted Note.txt') ||
      !resetNames.includes('Read Me First')
    ) {
      throw new Error(`Reset Demo Data verification failed: newID=${bootAfterReset.p2pPeerID}, names=${JSON.stringify(resetNames)}`);
    }

    const atStats = await tab2.cdp.eval(`window.afterTalkDemo.getAfterTalkStats()`);
    const failures = [];
    if (consoleErrors.length > 0) failures.push(`Console errors: ${consoleErrors.join('; ')}`);
    if (pageExceptions.length > 0) failures.push(`Page exceptions: ${pageExceptions.join('; ')}`);
    if (failedRequests.length > 0) failures.push(`Failed requests: ${failedRequests.join('; ')}`);
    if (atStats?.glErrors !== 0) failures.push(`WebGL errors: ${atStats?.glErrors}`);
    if (failures.length > 0) {
      throw new Error('Persistence & Single-Tab Lock E2E FAILED:\n - ' + failures.join('\n - '));
    }

    console.log('==> SUCCESS: Browser persistence (P2P identity, settings, AFP volume), single-tab Web Lock + BroadcastChannel handoff, and Reset Demo Data all verified with 0 errors!');
  } finally {
    tab2?.cdp?.close();
    tab1?.cdp?.close();
    chrome.kill('SIGTERM');
    server.close();
    try { fs.rmSync(userDataDir, { recursive: true, force: true }); } catch {}
  }
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
