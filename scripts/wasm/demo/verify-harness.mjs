// verify-harness.mjs
// Shared headless Chromium (CDP) + COOP/COEP HTTP server + console/page/network/WebGL
// error-tracking harness reused by `verify-demo.mjs`, `verify-terminal.mjs`,
// `verify-persistence-lock.mjs`, `verify-vnet-p2p.mjs`, and `verify-p2p-interop.mjs`.
//
// Zero external npm dependencies (Node 22+ built-in WebSocket + http + child_process).

import { spawn } from 'node:child_process';
import fs from 'node:fs';
import http from 'node:http';
import path from 'node:path';

export const MIME = {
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

export const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

export function findChrome() {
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

export function startIsolatedServer(rootDir) {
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

export class CDPClient {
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
        if (msg.error) reject(new Error(`CDP ${msg.error.code ?? ''}: ${msg.error.message || JSON.stringify(msg.error)}`));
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

  async eval(expression, timeoutMs = 0) {
    const call = this.send('Runtime.evaluate', {
      expression,
      awaitPromise: true,
      returnByValue: true,
    });
    const res = timeoutMs > 0
      ? await Promise.race([
          call,
          new Promise((_, reject) => setTimeout(
            () => reject(new Error(`CDP eval timeout (${timeoutMs}ms): ${expression.slice(0, 120)}`)),
            timeoutMs,
          )),
        ])
      : await call;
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

export async function waitFrames(cdp, count = 8) {
  await cdp.eval(`new Promise((resolve) => {
    let n = ${count};
    const step = () => { if (--n <= 0) resolve(); else requestAnimationFrame(step); };
    requestAnimationFrame(step);
  })`);
}

export async function setColorScheme(cdp, scheme, { settleFrames = 0 } = {}) {
  await cdp.send('Emulation.setEmulatedMedia', {
    features: [{ name: 'prefers-color-scheme', value: scheme }],
  });
  if (settleFrames > 0) {
    await waitFrames(cdp, settleFrames);
  }
}

export function attachErrorTrackers(cdp, {
  label = '',
  consoleErrors = [],
  consoleLogs = null,
  pageExceptions = [],
  failedRequests = [],
  ignoreCanceled = true,
} = {}) {
  const prefix = label ? `[${label}] ` : '';
  cdp.on('Runtime.consoleAPICalled', (p) => {
    const text = (p.args || []).map((a) => a.value ?? a.description ?? a.type).join(' ');
    if (consoleLogs) consoleLogs.push(`${prefix}[${p.type}] ${text}`);
    if (p.type === 'error') consoleErrors.push(`${prefix}${text}`);
  });
  cdp.on('Runtime.exceptionThrown', (p) => {
    const text = p.exceptionDetails?.exception?.description || p.exceptionDetails?.text || JSON.stringify(p);
    pageExceptions.push(`${prefix}${text}`);
  });
  cdp.on('Network.loadingFailed', (p) => {
    if (ignoreCanceled && p.canceled) return;
    failedRequests.push(`${prefix}${p.errorText || 'failed'} (${p.type || 'unknown'})`);
  });
  return { consoleErrors, consoleLogs, pageExceptions, failedRequests };
}

export async function getWebGLErrorCount(cdp) {
  return (await cdp.eval('window.afterTalkDemo?.getAfterTalkStats?.()?.webglErrors ?? 0')) || 0;
}

export async function openTab(cdpPort, url, { width = 1440, height = 900, deviceScaleFactor = 2 } = {}) {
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
    width,
    height,
    deviceScaleFactor,
    mobile: false,
  });
  return { cdp, targetId: target.id };
}

export async function closeTab(cdpPort, tab) {
  if (!tab) return;
  tab.cdp.close();
  await fetch(`http://127.0.0.1:${cdpPort}/json/close/${tab.targetId}`, { method: 'GET' }).catch(() => {});
}

export async function launchHeadlessChrome({
  userDataDir = null,
  width = 1440,
  height = 900,
  deviceScaleFactor = 2,
  swiftshaderWebgl = false,
  backgroundThrottlingDisabled = false,
  timeoutMs = 20_000,
} = {}) {
  const chromePath = findChrome();
  const args = [
    '--headless=new',
    '--no-sandbox',
    '--disable-setuid-sandbox',
    '--disable-dev-shm-usage',
    '--disable-gpu-sandbox',
    '--use-gl=angle',
    swiftshaderWebgl ? '--use-angle=swiftshader-webgl' : '--use-angle=swiftshader',
    swiftshaderWebgl ? '--enable-unsafe-swiftshader' : '--enable-webgl',
    '--ignore-gpu-blocklist',
    `--window-size=${width},${height}`,
    '--remote-debugging-port=0',
  ];
  if (userDataDir) {
    args.push(`--user-data-dir=${userDataDir}`, '--no-first-run', '--no-default-browser-check');
  }
  if (backgroundThrottlingDisabled) {
    args.push(
      '--disable-background-timer-throttling',
      '--disable-backgrounding-occluded-windows',
      '--disable-renderer-backgrounding',
    );
  }
  args.push('about:blank');

  const chrome = spawn(chromePath, args, { stdio: ['ignore', 'pipe', 'pipe'] });

  let wsBrowserUrl = null;
  let chromeStderr = '';
  await new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error(`Timed out waiting for Chrome:\n${chromeStderr}`)), timeoutMs);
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

  const cdpPort = Number(new URL(wsBrowserUrl).port);

  async function connectInitialPage() {
    const targets = await (await fetch(`http://127.0.0.1:${cdpPort}/json/list`)).json();
    const pageTarget = targets.find((t) => t.type === 'page');
    if (!pageTarget) throw new Error('No page target found in Chrome');
    const cdp = new CDPClient(pageTarget.webSocketDebuggerUrl);
    await cdp.ready;
    return cdp;
  }

  async function openTab(url) {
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
      width,
      height,
      deviceScaleFactor,
      mobile: false,
    });
    return { cdp, targetId: target.id };
  }

  async function closeTab(tab) {
    if (!tab) return;
    tab.cdp.close();
    await fetch(`http://127.0.0.1:${cdpPort}/json/close/${tab.targetId}`, { method: 'GET' }).catch(() => {});
  }

  return {
    chrome,
    chromePath,
    wsBrowserUrl,
    cdpPort,
    connectInitialPage,
    openTab,
    closeTab,
  };
}
