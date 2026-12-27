#!/usr/bin/env node
// Headless Chromium (CDP) end-to-end verification for the WebAssembly AfterTalk GUI.
// Zero external npm dependencies (uses Node 22+ built-in WebSocket + http + child_process).
//
// Usage:
//   node scripts/wasm/gui/verify-browser.mjs [dist-dir] [shots-dir]
//
// Environment:
//   CHROME_PATH   Path to Chromium/Chrome executable (auto-detected if unset)

import { spawn } from 'node:child_process';
import fs from 'node:fs';
import http from 'node:http';
import path from 'node:path';

const distDir = path.resolve(process.argv[2] || '.build-wasm-gui/dist');
const shotsDir = path.resolve(process.argv[3] || '/tmp/aftertalk-wasm-shots');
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
  '.svg': 'image/svg+xml',
};

function findChrome() {
  const candidates = [
    process.env.CHROME_PATH,
    '/ms-playwright/chromium-1208/chrome-linux/chrome',
    '/usr/bin/chromium',
    '/usr/bin/chromium-browser',
    '/usr/bin/google-chrome',
    '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
  ].filter(Boolean);
  for (const p of candidates) {
    if (fs.existsSync(p)) return p;
  }
  // Glob fallback inside /ms-playwright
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

function startStaticServer(rootDir) {
  return new Promise((resolve, reject) => {
    const server = http.createServer((req, res) => {
      const urlPath = (req.url || '/').split('?')[0];
      const rel = urlPath === '/' ? 'index.html' : urlPath.replace(/^\/+/, '');
      const full = path.resolve(rootDir, rel);
      if (!full.startsWith(rootDir) || !fs.existsSync(full) || fs.statSync(full).isDirectory()) {
        res.writeHead(404);
        res.end('Not found');
        return;
      }
      const ext = path.extname(full).toLowerCase();
      res.writeHead(200, {
        'Content-Type': MIME[ext] || 'application/octet-stream',
        'Cache-Control': 'no-store',
      });
      fs.createReadStream(full).pipe(res);
    });
    server.on('error', reject);
    server.listen(0, '127.0.0.1', () => {
      const addr = server.address();
      resolve({ server, port: addr.port });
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
  async click(x, y, { button = 'left', clickCount = 1 } = {}) {
    await this.send('Input.dispatchMouseEvent', { type: 'mouseMoved', x, y, buttons: 0 });
    await sleep(40);
    await this.send('Input.dispatchMouseEvent', {
      type: 'mousePressed', x, y, button, buttons: 1, clickCount,
    });
    await sleep(40);
    await this.send('Input.dispatchMouseEvent', {
      type: 'mouseReleased', x, y, button, buttons: 0, clickCount,
    });
    await sleep(80);
  }
  async doubleClick(x, y) {
    await this.send('Input.dispatchMouseEvent', { type: 'mouseMoved', x, y, buttons: 0 });
    await sleep(30);
    for (let c = 1; c <= 2; c++) {
      await this.send('Input.dispatchMouseEvent', {
        type: 'mousePressed', x, y, button: 'left', buttons: 1, clickCount: c,
      });
      await sleep(30);
      await this.send('Input.dispatchMouseEvent', {
        type: 'mouseReleased', x, y, button: 'left', buttons: 0, clickCount: c,
      });
      await sleep(50);
    }
    await sleep(150);
  }
  close() {
    try { this.ws.close(); } catch {}
  }
}

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

async function waitFrames(cdp, count = 6) {
  await cdp.eval(`new Promise(r => {
    let n = ${count};
    function tick() { if (--n <= 0) r(); else requestAnimationFrame(tick); }
    requestAnimationFrame(tick);
  })`);
}

async function main() {
  const chromePath = findChrome();
  const { server, port } = await startStaticServer(distDir);
  const url = `http://127.0.0.1:${port}/`;
  console.log(`==> Serving ${distDir} at ${url}`);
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
    const timer = setTimeout(() => reject(new Error(`Timed out waiting for Chrome DevTools:\n${chromeStderr}`)), 20000);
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

    // Wait for WASM module + virtual AFP session + first 20 frames
    const start = Date.now();
    let stats = null;
    while (Date.now() - start < 90000) {
      try {
        const ready = await cdp.eval(`
          (function() {
            const title = document.getElementById('loading-title');
            const status = document.getElementById('loading-status');
            if (title && title.textContent.includes('Failed')) {
              return { error: status ? status.textContent.trim() : title.textContent.trim() };
            }
            if (!window.afterTalkGUI || !window.afterTalkGUI.isReady) return null;
            return { ready: true, ...window.afterTalkGUI.getStats() };
          })()
        `);
        if (ready && ready.error) {
          throw new Error(`Browser splash error: ${ready.error}`);
        }
        if (ready && ready.ready && ready.frameCount >= 25) {
          stats = ready;
          break;
        }
      } catch (e) {
        if (String(e).includes('Browser splash error')) throw e;
      }
      await sleep(250);
    }

    if (!stats) {
      throw new Error(`Timed out waiting for AfterTalk WASM GUI to boot.\nConsole:\n${consoleLogs.join('\n')}\nExceptions:\n${pageExceptions.join('\n')}`);
    }

    // Give the async virtual AFP mount a few extra frames to populate Macintosh HD
    await waitFrames(cdp, 25);
    stats = await cdp.eval(`window.afterTalkGUI.getStats()`);
    console.log('==> Booted stats (Light):', JSON.stringify(stats));

    await cdp.screenshot(path.join(shotsDir, '01-desktop-light.png'));
    console.log('==> Captured 01-desktop-light.png');

    // Interactive check 1: click Printers in Chooser (x=172, y=158), then back to AppleShare (x=84, y=158)
    await cdp.click(172, 158);
    await waitFrames(cdp, 10);
    await cdp.screenshot(path.join(shotsDir, '02-chooser-printers.png'));
    console.log('==> Captured 02-chooser-printers.png');
    await cdp.click(84, 158);
    await waitFrames(cdp, 10);

    // Interactive check 2: double-click "Read Me First" in Macintosh HD (x=1018, y=112)
    await cdp.doubleClick(1018, 112);
    await waitFrames(cdp, 20);
    await cdp.screenshot(path.join(shotsDir, '03-simpletext-viewer.png'));
    console.log('==> Captured 03-simpletext-viewer.png');

    // Close SimpleText viewer with Escape
    await cdp.send('Input.dispatchKeyEvent', { type: 'keyDown', key: 'Escape', code: 'Escape', windowsVirtualKeyCode: 27 });
    await sleep(40);
    await cdp.send('Input.dispatchKeyEvent', { type: 'keyUp', key: 'Escape', code: 'Escape', windowsVirtualKeyCode: 27 });
    await waitFrames(cdp, 10);

    // Interactive check 3: double-click "Classic Media" folder in Macintosh HD (x=928, y=112)
    await cdp.doubleClick(928, 112);
    await waitFrames(cdp, 20);
    await cdp.screenshot(path.join(shotsDir, '04-classic-media-folder.png'));
    console.log('==> Captured 04-classic-media-folder.png');

    // Double-click "Platinum Banner.pict" (1st icon inside Classic Media at ~776, 140)
    await cdp.doubleClick(776, 140);
    await waitFrames(cdp, 20);
    await cdp.screenshot(path.join(shotsDir, '05-pict-viewer.png'));
    console.log('==> Captured 05-pict-viewer.png');

    // Close PICT viewer with Escape
    await cdp.send('Input.dispatchKeyEvent', { type: 'keyDown', key: 'Escape', code: 'Escape', windowsVirtualKeyCode: 27 });
    await sleep(40);
    await cdp.send('Input.dispatchKeyEvent', { type: 'keyUp', key: 'Escape', code: 'Escape', windowsVirtualKeyCode: 27 });
    await waitFrames(cdp, 10);

    // Select "Scrapbook File" (3rd icon inside Classic Media at ~956, 140) & open Resource Fork Viewer via File -> View Resources
    await cdp.click(956, 140);
    await waitFrames(cdp, 8);
    // Open File menu (x=96, y=10) and click "View Resources" (x=115, y=190)
    await cdp.click(96, 10);
    await waitFrames(cdp, 8);
    await cdp.click(115, 190);
    await waitFrames(cdp, 25);
    await cdp.screenshot(path.join(shotsDir, '06-resource-fork-viewer.png'));
    console.log('==> Captured 06-resource-fork-viewer.png');

    // Switch to Dark Platinum with Chooser + Macintosh HD + Classic Media + Resource Fork Viewer open!
    await cdp.eval(`window.afterTalkGUI.setAppearanceMode('dark')`);
    await waitFrames(cdp, 15);
    await cdp.screenshot(path.join(shotsDir, '07-desktop-dark.png'));
    console.log('==> Captured 07-desktop-dark.png');

    // Close Resource Fork Viewer, switch back to Light Platinum & test browser drag-and-drop file bridge
    await cdp.send('Input.dispatchKeyEvent', { type: 'keyDown', key: 'Escape', code: 'Escape', windowsVirtualKeyCode: 27 });
    await sleep(40);
    await cdp.send('Input.dispatchKeyEvent', { type: 'keyUp', key: 'Escape', code: 'Escape', windowsVirtualKeyCode: 27 });
    await waitFrames(cdp, 10);

    await cdp.eval(`window.afterTalkGUI.setAppearanceMode('light')`);
    await waitFrames(cdp, 10);

    await cdp.eval(`window.afterTalkGUI.dropFile('Dropped.txt', new TextEncoder().encode('Hello from WebAssembly drag-and-drop!'))`);
    await waitFrames(cdp, 20);
    await cdp.screenshot(path.join(shotsDir, '08-after-drop.png'));
    console.log('==> Captured 08-after-drop.png');

    const finalStats = await cdp.eval(`window.afterTalkGUI.getStats()`);
    console.log('==> Final stats:', JSON.stringify(finalStats));

    if (consoleLogs.length > 0) {
      console.log('==> Browser console output:');
      for (const line of consoleLogs) console.log('   ', line);
    }

    const failures = [];
    if (consoleErrors.length > 0) failures.push(`Console errors (${consoleErrors.length}): ${consoleErrors.join('; ')}`);
    if (pageExceptions.length > 0) failures.push(`Uncaught page exceptions (${pageExceptions.length}): ${pageExceptions.join('; ')}`);
    if (failedRequests.length > 0) failures.push(`Failed network requests (${failedRequests.length}): ${failedRequests.join('; ')}`);
    if (finalStats.glErrors !== 0) failures.push(`WebGL errors: ${finalStats.glErrors}`);
    if (finalStats.drawCalls <= 0) failures.push(`Expected drawCalls > 0, got ${finalStats.drawCalls}`);
    if (finalStats.textures < 50) failures.push(`Expected >= 50 uploaded textures (fonts + Classic Mac icons), got ${finalStats.textures}`);

    if (failures.length > 0) {
      throw new Error('Browser verification FAILED:\n - ' + failures.join('\n - '));
    }

    console.log('==> SUCCESS: 0 console errors, 0 page errors, 0 WebGL errors!');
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
