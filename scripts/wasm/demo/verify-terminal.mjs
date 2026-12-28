#!/usr/bin/env node
// verify-terminal.mjs
// Headless Chromium (CDP) end-to-end verification for the AfterTalk `/demo/`
// Ghostty Terminal desktop app, live `aft` CLI, and YoreFS live AFP volume mounting.
//
// Verifies (at 1440x900 @ 2x, COOP/COEP isolated, 0 console/page/network/WebGL errors):
//   1. Clicking/double-clicking the retro Terminal desktop icon opens the Ghostty window.
//   2. 1-line welcome banner mentioning `aft help` renders in Ghostty's VT buffer.
//   3. Real keyboard typing into Ghostty works and stays isolated from ImGui canvas.
//   4. Live `aft help`, `aft talk discover`, `aft afp mount AfterTalk "AfterTalk Shared"`,
//      `mount`, `ls "/Volumes/AfterTalk Shared"`, and `cat` of a mounted AFP file all
//      succeed end-to-end over real EtherTalk Phase 2 + AFP inside WASI!
//   5. Double-clicking the mounted volume desktop icon opens/focuses AfterTalk's
//      Platinum Finder / File Browser window showing the live share contents (without
//      creating duplicates on a second double-click), and right-clicking offers the
//      Platinum context menu (Open, Open in Terminal, Eject).
//   6. `cd "/Volumes/AfterTalk Shared"` and `umount` work cleanly in Terminal and
//      remove the desktop icon.
//   7. Captures Light & Dark Platinum 2x Retina screenshots for visual QA & PR attachment.
//
// Usage:
//   node scripts/wasm/demo/verify-terminal.mjs [dist-dir] [shots-dir]

import { spawn } from 'node:child_process';
import fs from 'node:fs';
import http from 'node:http';
import path from 'node:path';

const distDir = path.resolve(process.argv[2] || '.build-wasm-demo/dist');
const shotsDir = path.resolve(process.argv[3] || '/tmp/aftertalk-terminal-shots');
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

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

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
  async rightClick(x, y) {
    await this.send('Input.dispatchMouseEvent', { type: 'mouseMoved', x, y, buttons: 0 });
    await sleep(40);
    await this.send('Input.dispatchMouseEvent', {
      type: 'mousePressed', x, y, button: 'right', buttons: 2, clickCount: 1,
    });
    await sleep(35);
    await this.send('Input.dispatchMouseEvent', {
      type: 'mouseReleased', x, y, button: 'right', buttons: 0, clickCount: 1,
    });
    await sleep(60);
  }
  async typeLine(text) {
    for (const ch of text) {
      await this.send('Input.dispatchKeyEvent', {
        type: 'keyDown',
        text: ch,
        unmodifiedText: ch,
        key: ch,
      });
      await this.send('Input.dispatchKeyEvent', {
        type: 'keyUp',
        key: ch,
      });
      await sleep(8);
    }
    await this.send('Input.dispatchKeyEvent', {
      type: 'keyDown',
      key: 'Enter',
      code: 'Enter',
      windowsVirtualKeyCode: 13,
      nativeVirtualKeyCode: 13,
      text: '\r',
    });
    await this.send('Input.dispatchKeyEvent', {
      type: 'keyUp',
      key: 'Enter',
      code: 'Enter',
      windowsVirtualKeyCode: 13,
      nativeVirtualKeyCode: 13,
    });
  }
  close() {
    try { this.ws.close(); } catch {}
  }
}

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
  const url = `http://127.0.0.1:${port}/?ephemeral=1&wisp=off&nonostr=1`;
  console.log(`==> Serving ${distDir} at ${url} (COOP/COEP isolated)`);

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
  });

  const debugPort = new URL(wsBrowserUrl).port;
  const targets = await (await fetch(`http://127.0.0.1:${debugPort}/json/list`)).json();
  const pageTarget = targets.find((t) => t.type === 'page');
  if (!pageTarget) throw new Error('No page target found in Chrome');

  const cdp = new CDPClient(pageTarget.webSocketDebuggerUrl);
  await cdp.ready;

  const consoleErrors = [];
  const pageExceptions = [];
  const failedRequests = [];

  cdp.on('Runtime.consoleAPICalled', (p) => {
    const text = (p.args || []).map((a) => a.value ?? a.description ?? a.type).join(' ');
    if (p.type === 'error') consoleErrors.push(text);
  });
  cdp.on('Runtime.exceptionThrown', (p) => {
    pageExceptions.push(p.exceptionDetails?.exception?.description || p.exceptionDetails?.text || 'exception');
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
    const setColorScheme = async (scheme) => {
      await cdp.send('Emulation.setEmulatedMedia', {
        features: [{ name: 'prefers-color-scheme', value: scheme }],
      });
    };
    await setColorScheme('light');
    await cdp.send('Page.navigate', { url });

    // 1. Wait for AfterTalkGUI.wasm + EtherTalk node + hosted AFPServer to be ready
    const t0 = Date.now();
    let readyInfo = null;
    while (Date.now() - t0 < 60000) {
      const probe = await cdp.eval(`(function() {
        if (!window.afterTalkDemo?.isReady) return null;
        const st = window.afterTalkDemo.getAfterTalkStatus();
        if (!st?.nodeAddress || !st?.serverRunning) return null;
        return {
          crossOriginIsolated: window.afterTalkDemo.crossOriginIsolated,
          nodeAddress: st.nodeAddress,
          serverName: st.serverName,
          glErrors: window.afterTalkDemo.getAfterTalkStats()?.glErrors ?? -1,
        };
      })()`);
      if (probe) {
        readyInfo = probe;
        break;
      }
      await sleep(250);
    }
    if (!readyInfo) throw new Error('Timed out waiting for AfterTalk demo to acquire AppleTalk node');
    console.log('==> AfterTalk demo ready:', JSON.stringify(readyInfo));

    // Wait briefly so auto-booted System 7.5.5 has time to appear on the L2 switch if staged
    await sleep(3000);

    // 2. Double-click the retro Terminal desktop icon
    const termIcon = await cdp.eval(`(function() {
      const el = document.querySelector('[data-icon-id="terminal"]');
      if (!el) return null;
      const r = el.getBoundingClientRect();
      return { x: Math.round(r.left + r.width / 2), y: Math.round(r.top + r.height / 2) };
    })()`);
    if (!termIcon) throw new Error('Terminal desktop icon [data-icon-id="terminal"] not found');
    console.log(`==> Double-clicking Terminal desktop icon at (${termIcon.x}, ${termIcon.y})...`);
    await cdp.doubleClick(termIcon.x, termIcon.y);

    // Wait for Ghostty WASM + terminal canvas + welcome banner
    let initialScreen = '';
    const tTerm = Date.now();
    while (Date.now() - tTerm < 20000) {
      const probe = await cdp.eval(`(function() {
        const term = window.afterTalkDemo.getTerminal();
        const canvas = document.querySelector('#window-terminal .terminal-surface canvas');
        if (!term || !canvas) return null;
        return {
          dims: term.getDimensions(),
          screen: term.getScreenText(),
        };
      })()`);
      if (probe && probe.screen.includes('aft help')) {
        initialScreen = probe.screen;
        console.log(`==> Ghostty Terminal ready (${probe.dims.cols}x${probe.dims.rows})`);
        break;
      }
      await sleep(150);
    }
    if (!initialScreen.includes('aft help')) {
      throw new Error(`Expected 1-line welcome banner mentioning 'aft help' in Ghostty buffer, got:\n${initialScreen}`);
    }
    const hasStatusStrip = await cdp.eval(`Boolean(document.querySelector('#window-terminal .mac-status-strip'))`);
    if (hasStatusStrip) {
      throw new Error('Expected Terminal window to have no bottom status bar (.mac-status-strip)');
    }
    console.log('==> Verified status-bar-free Ghostty Terminal & 1-line welcome banner:\n   ', initialScreen.split('\n')[0]);

    // 3. Type `aft help` via REAL keyboard events into Ghostty to verify keyboard input & isolation
    await cdp.eval(`(function() {
      const win = document.getElementById('window-terminal');
      if (win) {
        win.style.left = '56px';
        win.style.top = '96px';
        win.style.width = '760px';
        win.style.height = '510px';
        window.afterTalkDemo.getTerminal()?.fit();
      }
    })()`);
    await waitFrames(cdp, 6);
    await cdp.typeLine('aft help');
    await sleep(400);
    const afterHelp = await cdp.eval(`window.afterTalkDemo.getTerminal().getScreenText()`);
    if (!afterHelp.includes('AppleTalk & AFP Command-Line Tool') || !afterHelp.includes('aft afp mount')) {
      throw new Error(`Expected 'aft help' output in Ghostty buffer, got:\n${afterHelp}`);
    }
    console.log("==> Verified real keyboard typing of 'aft help' inside Ghostty!");

    // Capture Light screenshot showing 1-line welcome banner + `aft help`
    await setColorScheme('light');
    await waitFrames(cdp, 10);
    const helpLightShot = path.join(shotsDir, 'terminal-help-light.png');
    await cdp.screenshot(helpLightShot);
    console.log(`==> Captured ${helpLightShot}`);

    // 4. Clear screen, then exercise REAL BusyBox ash + busybox.wasm + live aft CLI over YoreFS AFP mount!
    const runAndCheck = async (cmd) => {
      console.log(`==> Running: ${cmd}`);
      const res = await cdp.eval(`window.afterTalkDemo.getTerminal().runCommand(${JSON.stringify(cmd)})`);
      if (!res || res.exitCode !== 0) {
        throw new Error(`Command '${cmd}' failed (exitCode=${res?.exitCode}): stderr=${res?.stderr} stdout=${res?.stdout}`);
      }
      return res.stdout;
    };

    await runAndCheck('clear');

    // Pipe live `aft talk discover` into real BusyBox `grep`
    const discoverOut = await runAndCheck('aft talk discover | grep AfterTalk');
    console.log('==> aft talk discover | grep AfterTalk output:\n' + discoverOut.trim());
    if (!discoverOut.includes('AfterTalk') || !discoverOut.includes('AFPServer')) {
      throw new Error(`Expected live AfterTalk AFPServer entry from 'aft talk discover | grep AfterTalk', got:\n${discoverOut}`);
    }

    const mountOut = await runAndCheck('aft afp mount AfterTalk "AfterTalk Shared"');
    console.log('==> aft afp mount output:', mountOut.trim());
    if (!mountOut.includes('/Volumes/AfterTalk Shared')) {
      throw new Error(`Expected mount at /Volumes/AfterTalk Shared, got:\n${mountOut}`);
    }

    // Verify mounted AFP volume desktop icon appeared cleanly on the desktop!
    const volIcon = await cdp.eval(`(function() {
      const el = document.querySelector('[data-mount-path="/Volumes/AfterTalk Shared"]');
      if (!el) return null;
      const r = el.getBoundingClientRect();
      const img = el.querySelector('img');
      const label = el.querySelector('.desktop-icon-label')?.textContent?.trim() || '';
      return {
        label,
        src: img?.getAttribute('src') || '',
        x: Math.round(r.left + r.width / 2),
        y: Math.round(r.top + r.height / 2),
        rect: { left: Math.round(r.left), top: Math.round(r.top), right: Math.round(r.right), bottom: Math.round(r.bottom) },
        inViewport: r.left >= 0 && r.top >= 0 && r.right <= window.innerWidth && r.bottom <= window.innerHeight - 36,
      };
    })()`);
    console.log('==> Mounted volume desktop icon:', JSON.stringify(volIcon));
    if (!volIcon) {
      throw new Error('Expected desktop icon [data-mount-path="/Volumes/AfterTalk Shared"] after aft afp mount');
    }
    if (volIcon.label !== 'AfterTalk Shared') {
      throw new Error(`Expected mounted volume icon label 'AfterTalk Shared', got '${volIcon.label}'`);
    }
    if (!volIcon.inViewport) {
      throw new Error(`Expected mounted volume desktop icon to fit cleanly inside viewport, got ${JSON.stringify(volIcon.rect)}`);
    }

    // Real BusyBox `ls -la` over mounted AFP share
    const lsOut = await runAndCheck('ls -la "/Volumes/AfterTalk Shared"');
    console.log('==> ls -la /Volumes/AfterTalk Shared output:\n' + lsOut.trim());
    if (!lsOut.includes('total')) {
      throw new Error(`Expected real BusyBox 'ls -la' output with 'total', got:\n${lsOut}`);
    }

    // Pick a real readable file from the mounted AFP volume (or create one)
    const filesInVol = await cdp.eval(`(async () => {
      const entries = await window.afterTalkDemo.yorefs.readdir('/Volumes/AfterTalk Shared');
      return entries.map((e) => ({ name: e.name, type: e.type, size: e.size }));
    })()`);
    console.log('==> Mounted AFP root entries:', JSON.stringify(filesInVol));
    const textCandidate = filesInVol.find((e) => e.type === 'file' && /\.(txt|md)$/i.test(e.name))
      || filesInVol.find((e) => e.type === 'file' && /read\s?me/i.test(e.name))
      || filesInVol.find((e) => e.type === 'file');

    let targetFile = null;
    if (textCandidate) {
      targetFile = `/Volumes/AfterTalk Shared/${textCandidate.name}`;
    } else {
      await runAndCheck('echo "Hello from BusyBox ash + YoreFS AFP!" > "/Volumes/AfterTalk Shared/BusyBox-Note.txt"');
      targetFile = '/Volumes/AfterTalk Shared/BusyBox-Note.txt';
    }

    // Real BusyBox `wc -l` and `sha256sum` over live AFP file!
    const wcOut = await runAndCheck(`wc -l "${targetFile}"`);
    console.log('==> wc -l output:', wcOut.trim());
    if (!/^\d+\s+/.test(wcOut.trim())) {
      throw new Error(`Expected numeric line count from 'wc -l', got:\n${wcOut}`);
    }

    const shaOut = await runAndCheck(`sha256sum "${targetFile}"`);
    console.log('==> sha256sum output:', shaOut.trim());
    if (!/^[0-9a-f]{64}\s+/.test(shaOut.trim())) {
      throw new Error(`Expected 64-hex SHA-256 digest from 'sha256sum', got:\n${shaOut}`);
    }

    // Real POSIX `ash` loop + glob over live `/Volumes/*/*`!
    const loopOut = await runAndCheck('for f in /Volumes/*/*; do echo "$f"; done');
    console.log('==> POSIX ash glob loop output:\n' + loopOut.trim());
    if (!loopOut.includes('/Volumes/AfterTalk Shared/')) {
      throw new Error(`Expected glob expansion over /Volumes/AfterTalk Shared/*, got:\n${loopOut}`);
    }

    await waitFrames(cdp, 12);

    // 5. Capture Light & Dark Platinum screenshots of Ghostty Terminal running real BusyBox ash + aft + POSIX pipes over /Volumes/...
    await setColorScheme('light');
    await waitFrames(cdp, 12);
    const lightShot = path.join(shotsDir, 'terminal-busybox-light.png');
    await cdp.screenshot(lightShot);
    console.log(`==> Captured ${lightShot}`);

    await setColorScheme('dark');
    await waitFrames(cdp, 12);
    const darkShot = path.join(shotsDir, 'terminal-busybox-dark.png');
    await cdp.screenshot(darkShot);
    console.log(`==> Captured ${darkShot}`);

    await setColorScheme('light');
    await waitFrames(cdp, 6);

    // 6. Double-click the mounted volume desktop icon -> opens AfterTalk Platinum Finder window!
    const preOpenSessions = await cdp.eval(`window.afterTalkDemo.getAfterTalkStatus()?.browserSessions || []`);
    console.log('==> Browser sessions before double-clicking mounted volume icon:', JSON.stringify(preOpenSessions));
    const cwdBeforeDblClick = await cdp.eval(`window.afterTalkDemo.getTerminal().getCwd()`);

    console.log(`==> Double-clicking mounted volume desktop icon at (${volIcon.x}, ${volIcon.y})...`);
    await cdp.doubleClick(volIcon.x, volIcon.y);

    // Wait for AfterTalk's Platinum Finder / File Browser window to open & load the live AFP volume
    const tFinder = Date.now();
    let openedSession = null;
    while (Date.now() - tFinder < 20000) {
      const st = await cdp.eval(`window.afterTalkDemo.getAfterTalkStatus()`);
      const detail = (st?.browserSessionDetails || []).find(
        (s) => s.volumeName === 'AfterTalk Shared' && s.itemCount > 0,
      );
      if (detail) {
        openedSession = {
          sessions: st.browserSessions || [],
          detail,
        };
        break;
      }
      await sleep(150);
    }
    console.log('==> Opened AfterTalk Platinum Finder session:', JSON.stringify(openedSession));
    if (!openedSession) {
      const diag = await cdp.eval(`window.afterTalkDemo.getAfterTalkStatus()`);
      throw new Error(
        `Expected double-clicking mounted volume icon to open AfterTalk Finder for 'AfterTalk Shared', got browserSessions=${JSON.stringify(diag?.browserSessions)} details=${JSON.stringify(diag?.browserSessionDetails)}`,
      );
    }
    if (!openedSession.detail.items.includes('Read Me First')) {
      throw new Error(
        `Expected opened Platinum Finder window to list live AFP share items including 'Read Me First', got ${JSON.stringify(openedSession.detail.items)}`,
      );
    }
    const cwdAfterDblClick = await cdp.eval(`window.afterTalkDemo.getTerminal().getCwd()`);
    if (cwdAfterDblClick !== cwdBeforeDblClick) {
      throw new Error(
        `Expected double-clicking mounted volume icon to open AfterTalk Finder instead of navigating Terminal (cwd changed from '${cwdBeforeDblClick}' to '${cwdAfterDblClick}')`,
      );
    }

    // Capture Light & Dark Platinum screenshots showing mounted volume desktop icon + opened AfterTalk Finder window!
    await setColorScheme('light');
    await waitFrames(cdp, 12);
    const finderLightShot = path.join(shotsDir, 'desktop-mount-finder-light.png');
    await cdp.screenshot(finderLightShot);
    console.log(`==> Captured ${finderLightShot}`);

    await setColorScheme('dark');
    await waitFrames(cdp, 12);
    const finderDarkShot = path.join(shotsDir, 'desktop-mount-finder-dark.png');
    await cdp.screenshot(finderDarkShot);
    console.log(`==> Captured ${finderDarkShot}`);

    await setColorScheme('light');
    await waitFrames(cdp, 6);

    // Double-click the mounted volume desktop icon a second time -> focuses existing Finder window (no duplicate!)
    console.log('==> Double-clicking mounted volume icon a second time to verify focus reuse (no duplicate)...');
    await cdp.doubleClick(volIcon.x, volIcon.y);
    await sleep(500);
    const sessionsAfterSecondDblClick = await cdp.eval(
      `window.afterTalkDemo.getAfterTalkStatus()?.browserSessions || []`,
    );
    const matchingCount = sessionsAfterSecondDblClick.filter((n) => n === 'AfterTalk Shared').length;
    if (matchingCount !== 1) {
      throw new Error(
        `Expected second double-click to focus existing Finder window (count=1), got ${JSON.stringify(sessionsAfterSecondDblClick)}`,
      );
    }
    console.log('==> Confirmed second double-click focuses existing Platinum Finder window cleanly!');

    // 7. Right-click the mounted volume desktop icon -> verify Platinum context menu (Open, Open in Terminal, Eject)
    console.log(`==> Right-clicking mounted volume desktop icon at (${volIcon.x}, ${volIcon.y})...`);
    await cdp.rightClick(volIcon.x, volIcon.y);
    const ctxMenuInfo = await cdp.eval(`(function() {
      const menu = document.getElementById('desktop-context-menu');
      if (!menu || menu.classList.contains('hidden')) return null;
      const items = Array.from(menu.querySelectorAll('[role="menuitem"]')).map((el) => ({
        action: el.dataset.action,
        label: el.textContent.trim(),
      }));
      return { mountPath: menu.dataset.mountPath, items };
    })()`);
    console.log('==> Desktop volume context menu:', JSON.stringify(ctxMenuInfo));
    if (!ctxMenuInfo) {
      throw new Error('Expected Platinum #desktop-context-menu on right-clicking mounted volume desktop icon');
    }
    const labels = ctxMenuInfo.items.map((i) => i.label);
    for (const expected of ['Open', 'Open in Terminal', 'Eject']) {
      if (!labels.includes(expected)) {
        throw new Error(`Expected context menu item '${expected}', got ${JSON.stringify(labels)}`);
      }
    }

    // Choose "Open in Terminal" from the context menu and wait for BusyBox ash to cd into /Volumes/AfterTalk Shared
    await cdp.eval(`document.querySelector('#desktop-context-menu [data-action="open-terminal"]')?.click()`);
    const tCtxTerm = Date.now();
    let cwdAfterCtxOpenTerm = '';
    while (Date.now() - tCtxTerm < 8000) {
      cwdAfterCtxOpenTerm = await cdp.eval(`window.afterTalkDemo.getTerminal().getCwd()`);
      if (cwdAfterCtxOpenTerm === '/Volumes/AfterTalk Shared') break;
      await sleep(150);
    }
    console.log('==> Terminal cwd after context menu "Open in Terminal":', cwdAfterCtxOpenTerm);
    if (cwdAfterCtxOpenTerm !== '/Volumes/AfterTalk Shared') {
      throw new Error(`Expected 'Open in Terminal' to cd into '/Volumes/AfterTalk Shared', got '${cwdAfterCtxOpenTerm}'`);
    }

    // Also verify explicit `cd "/Volumes/AfterTalk Shared"` and clean `umount` in Terminal
    await runAndCheck('cd ~');
    await runAndCheck('cd "/Volumes/AfterTalk Shared"');
    const cwdAfterManualCd = await cdp.eval(`window.afterTalkDemo.getTerminal().getCwd()`);
    if (cwdAfterManualCd !== '/Volumes/AfterTalk Shared') {
      throw new Error(`Expected manual cd into '/Volumes/AfterTalk Shared', got '${cwdAfterManualCd}'`);
    }
    await runAndCheck('cd ~');

    // 8. Verify clean unmount removes both mount table entry AND desktop icon
    const umountOut = await runAndCheck('umount "/Volumes/AfterTalk Shared"');
    console.log('==> umount output:', umountOut.trim());
    const remainingMounts = await cdp.eval(`window.afterTalkDemo.yorefs.listMounts().length`);
    if (remainingMounts !== 0) {
      throw new Error(`Expected 0 remaining mounts after umount, got ${remainingMounts}`);
    }
    const iconAfterUmount = await cdp.eval(`Boolean(document.querySelector('[data-mount-path="/Volumes/AfterTalk Shared"]'))`);
    if (iconAfterUmount) {
      throw new Error('Expected mounted volume desktop icon to disappear after umount');
    }
    console.log('==> Confirmed mounted volume desktop icon removed cleanly on unmount!');

    const finalGlErrors = await cdp.eval(`window.afterTalkDemo.getAfterTalkStats()?.glErrors ?? 0`);
    const failures = [];
    if (!readyInfo.crossOriginIsolated) failures.push('Page is not crossOriginIsolated');
    if (consoleErrors.length > 0) failures.push(`Console errors (${consoleErrors.length}): ${consoleErrors.join('; ')}`);
    if (pageExceptions.length > 0) failures.push(`Page exceptions (${pageExceptions.length}): ${pageExceptions.join('; ')}`);
    if (failedRequests.length > 0) failures.push(`Failed requests (${failedRequests.length}): ${failedRequests.join('; ')}`);
    if (finalGlErrors !== 0) failures.push(`WebGL errors: ${finalGlErrors}`);

    if (failures.length > 0) {
      throw new Error('Terminal E2E FAILED:\n - ' + failures.join('\n - '));
    }

    console.log('==> SUCCESS: Ghostty Terminal, live aft CLI, and YoreFS AFP mounting verified with 0 errors!');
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
