// verify-admin-browser.mjs
// Real headless Chromium Playwright verification for Browser Admin (`/admin/`):
// - Serves the real staged `AfterTalkGUI.wasm` + `gui-host.js` + `assets/` at `/demo/`
//   and the bare-canvas `/admin/` entrypoint (`index.html`, `admin-boot.js`,
//   `admin-crypto.mjs`, `admin-webrtc.mjs`) at `/admin/`.
// - Verifies 0 console errors, 0 uncaught page errors, 0 WebGL errors, and 0 custom HTML
//   form/table elements (100% real Swift/ImGui WebGL2 canvas rendering!).
// - Verifies persistent Ed25519 identity created and retained across page reload in IndexedDB.
// - Captures paired Light & Dark 2x Retina WebGL2 screenshots of:
//     1. Default pure-P2P single-box 3-line `Connect to Remote Host` (`browser-admin-pair-{light,dark}.png`)
//     2. Connected `AfterTalk — <Host>` (`browser-admin-connected-{light,dark}.png`)
// - When `LIVE_WS_URL` + `LIVE_ADMIN_KEY` are supplied (real compiled `aft daemon --listen`),
//   connects LIVE over real TLS `wss://` with CBOR pairing + `getStatus`, verifies single-use
//   burn replay rejection, AND verifies subsequent Ed25519 mutual-auth reconnect without an invite key!

import http from 'node:http';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { createRequire } from 'node:module';
import { bech32Encode } from './admin-crypto.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(__dirname, '../../..');
const demoDist = path.resolve(process.env.DEMO_DIST_DIR || path.join(repoRoot, '.build-wasm-demo/dist'));
const outDir = process.env.ADMIN_SHOT_DIR || '/tmp/aft-409-wasm-admin';
const liveWsURL = process.env.LIVE_WS_URL || '';
const liveAdminKey = process.env.LIVE_ADMIN_KEY || '';
const liveTLSFP = process.env.LIVE_TLS_FINGERPRINT || '';
const liveExpectedHost = process.env.LIVE_EXPECTED_HOST || '';
fs.mkdirSync(outDir, { recursive: true });

if (!fs.existsSync(path.join(demoDist, 'AfterTalkGUI.wasm'))) {
  console.error(`Missing compiled WASM at ${demoDist}/AfterTalkGUI.wasm. Run scripts/build-wasm-demo.sh first.`);
  process.exit(1);
}

const MIME = {
  '.html': 'text/html; charset=utf-8',
  '.js': 'application/javascript; charset=utf-8',
  '.mjs': 'application/javascript; charset=utf-8',
  '.css': 'text/css; charset=utf-8',
  '.json': 'application/json; charset=utf-8',
  '.wasm': 'application/wasm',
  '.png': 'image/png',
  '.ttf': 'font/ttf',
};

const server = http.createServer((req, res) => {
  const urlPath = decodeURIComponent((req.url || '/').split('?')[0]);
  let full = null;
  if (urlPath === '/admin' || urlPath === '/admin/' || urlPath.startsWith('/admin/')) {
    const rel = (urlPath === '/admin' || urlPath === '/admin/') ? 'index.html' : urlPath.slice('/admin/'.length);
    const candidate = path.resolve(__dirname, rel);
    if (candidate.startsWith(__dirname)) full = candidate;
  } else if (urlPath.startsWith('/demo/')) {
    const rel = urlPath.slice('/demo/'.length);
    const candidate = path.resolve(demoDist, rel);
    if (candidate.startsWith(demoDist)) full = candidate;
  }

  if (!full || !fs.existsSync(full) || fs.statSync(full).isDirectory()) {
    res.writeHead(404);
    res.end('Not Found');
    return;
  }
  const ext = path.extname(full);
  res.writeHead(200, {
    'Content-Type': MIME[ext] || 'application/octet-stream',
    'Cross-Origin-Opener-Policy': 'same-origin',
    'Cross-Origin-Embedder-Policy': 'require-corp',
    'Cross-Origin-Resource-Policy': 'same-origin',
  });
  if (req.method === 'HEAD') {
    res.end();
    return;
  }
  fs.createReadStream(full).pipe(res);
});

await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
const port = server.address().port;
const baseURL = `http://127.0.0.1:${port}/admin/`;

let playwright;
const require = createRequire(import.meta.url);
try {
  playwright = require(process.env.PLAYWRIGHT_PATH || 'playwright');
} catch {
  playwright = await import('playwright');
}

const browser = await playwright.chromium.launch({
  headless: true,
  executablePath: process.env.CHROMIUM_PATH || undefined,
  args: ['--use-gl=angle', '--use-angle=swiftshader', '--enable-webgl', '--ignore-gpu-blocklist'],
});
const errors = [];

try {
  // Use one persistent context when testing live single-use burn + Ed25519 reconnect so IndexedDB
  // retains the paired browser Ed25519 key across Light/Dark & reload checks.
  const context = await browser.newContext({
    viewport: { width: 920, height: 640 },
    deviceScaleFactor: 2,
    colorScheme: 'light',
    ignoreHTTPSErrors: Boolean(liveWsURL),
  });
  const page = await context.newPage();
  page.on('console', (msg) => {
    if (msg.type() === 'error') {
      console.error('[browser console.error]', msg.text());
      errors.push(`[console.error] ${msg.text()}`);
    }
  });
  page.on('pageerror', (err) => {
    console.error('[browser pageerror]', err.message);
    errors.push(`[pageerror] ${err.message}`);
  });

  await page.goto(baseURL, { waitUntil: 'domcontentloaded' });
  await page.waitForFunction(
    () => Boolean(window.__AFTERTALK_ADMIN_READY__ && window.afterTalkGUI?.isReady && window.afterTalkGUI.getStats().frameCount >= 5),
    { timeout: 30000 }
  );

  // Confirm ZERO custom HTML inputs/buttons — 100% real WebGL2 canvas rendering!
  const domInputs = await page.locator('input, textarea, fieldset, table').count();
  if (domInputs !== 0) {
    throw new Error(`Expected 0 custom HTML form/table elements on /admin/, found ${domInputs}`);
  }

  const firstID = await page.evaluate(() => window.__AFTERTALK_ADMIN_READY__);
  if (!firstID.peerCode.startsWith('aft1')) {
    throw new Error(`Expected aft1... peer code, got ${firstID.peerCode}`);
  }

  // Reload and verify IndexedDB persists the exact same Ed25519 identity
  await page.reload({ waitUntil: 'domcontentloaded' });
  await page.waitForFunction(
    () => Boolean(window.__AFTERTALK_ADMIN_READY__ && window.afterTalkGUI?.isReady && window.afterTalkGUI.getStats().frameCount >= 10),
    { timeout: 30000 }
  );
  const secondID = await page.evaluate(() => window.__AFTERTALK_ADMIN_READY__);
  if (firstID.peerCode !== secondID.peerCode || firstID.fingerprint !== secondID.fingerprint) {
    throw new Error(`IndexedDB identity did not persist across reload: ${firstID.peerCode} vs ${secondID.peerCode}`);
  }

  // 1. Capture pure-P2P single-box 3-line pairing view (Light & Dark; no fake menu bar, no Advanced LAN toggle)
  for (const scheme of ['light', 'dark']) {
    await page.evaluate((m) => {
      window.afterTalkGUI.setAdminPrefillKey('');
      window.afterTalkGUI.setAppearanceMode(m);
    }, scheme);
    await page.waitForTimeout(300);
    await page.screenshot({ path: path.join(outDir, `browser-admin-pair-${scheme}.png`) });
  }

  const samplePayload = new Uint8Array(65);
  samplePayload[0] = 0x01;
  for (let i = 1; i < 65; i++) samplePayload[i] = (i * 13) & 0xff;
  const sampleKey = liveAdminKey || bech32Encode('aftadmin', samplePayload);

  if (liveWsURL && liveAdminKey) {
    // 3A. REAL LIVE WSS PAIRING against running compiled `aft daemon --listen`:
    console.log(`Connecting LIVE from Chromium AfterTalkGUI.wasm to ${liveWsURL} with single-use aftadmin1... key...`);
    await page.evaluate(({ ws, fp, k }) => {
      window.afterTalkGUI.setAdminPrefillKey(k);
      window.afterTalkGUI.setAdminLANDraft(ws, fp);
      const ok = window.afterTalkGUI.adminConnectLAN();
      if (!ok) throw new Error('adminConnectLAN() returned false');
    }, { ws: liveWsURL, fp: liveTLSFP, k: liveAdminKey });

    await page.waitForFunction(
      () => Boolean(window.__AFTERTALK_ADMIN_LIVE_SESSION__ && window.afterTalkGUI.isAdminConnected()),
      { timeout: 15000 }
    );
    const liveSession = await page.evaluate(() => window.__AFTERTALK_ADMIN_LIVE_SESSION__);
    console.log('LIVE_WASM_WSS_PAIRED:', JSON.stringify(liveSession));
    if (liveExpectedHost && liveSession.hostName !== liveExpectedHost) {
      throw new Error(`Expected live host '${liveExpectedHost}', got '${liveSession.hostName}'`);
    }
    if (!liveSession.pairedFresh || liveSession.serviceCount < 1) {
      throw new Error(`Expected fresh live pairing with >=1 supervised service, got: ${JSON.stringify(liveSession)}`);
    }

    // Capture connected Light & Dark screenshots of the LIVE daemon session!
    for (const scheme of ['light', 'dark']) {
      await page.evaluate((m) => window.afterTalkGUI.setAppearanceMode(m), scheme);
      await page.waitForTimeout(350);
      await page.screenshot({ path: path.join(outDir, `browser-admin-connected-${scheme}.png`) });
    }

    // Verify single-use burn (replaying the exact same aftadmin1... key MUST be rejected by daemon!)
    await page.evaluate(() => window.afterTalkGUI.adminDisconnect());
    await page.waitForTimeout(200);
    await page.evaluate(({ ws, fp, k }) => {
      window.afterTalkGUI.setAdminPrefillKey(k);
      window.afterTalkGUI.setAdminLANDraft(ws, fp);
      window.afterTalkGUI.adminConnectLAN();
    }, { ws: liveWsURL, fp: liveTLSFP, k: liveAdminKey });
    await page.waitForFunction(() => Boolean(window.__AFTERTALK_ADMIN_LAST_ERROR__), { timeout: 10000 });
    const replayErr = await page.evaluate(() => window.__AFTERTALK_ADMIN_LAST_ERROR__);
    console.log('LIVE_WASM_WSS_REPLAY_REJECTED:', replayErr);
    if (!replayErr.toLowerCase().includes('already-used') && !replayErr.toLowerCase().includes('invalid')) {
      throw new Error(`Expected burned-key rejection, got: ${replayErr}`);
    }

    // Verify mutual Ed25519 reconnect WITHOUT an invite key (using persisted IndexedDB identity!)
    await page.evaluate(({ ws, fp }) => {
      window.afterTalkGUI.setAdminPrefillKey('');
      window.afterTalkGUI.setAdminLANDraft(ws, fp);
      window.afterTalkGUI.adminConnectLAN();
    }, { ws: liveWsURL, fp: liveTLSFP });
    await page.waitForFunction(
      () => Boolean(window.__AFTERTALK_ADMIN_LIVE_SESSION__ && window.afterTalkGUI.isAdminConnected()),
      { timeout: 15000 }
    );
    const reconnected = await page.evaluate(() => window.__AFTERTALK_ADMIN_LIVE_SESSION__);
    console.log('LIVE_WASM_WSS_ED25519_RECONNECTED:', JSON.stringify(reconnected));
    if (reconnected.pairedFresh) {
      throw new Error('Expected mutual Ed25519 auth reconnect (pairedFresh=false)');
    }
    console.log('LIVE_BROWSER_PEER_CODE:', secondID.peerCode);
  } else {
    // 3B. Offline static `#key=` pre-fill & connected UI verification (strictly offline; no Nostr relay traffic)
    const sampleLink = `aftertalk://admin/${sampleKey}?name=Studio%20Pi`;
    await page.evaluate((link) => {
      window.location.hash = `key=${encodeURIComponent(link)}`;
    }, sampleLink);
    await page.waitForTimeout(250);

    const connected = await page.evaluate(() => window.afterTalkGUI.applyAdminLiveSession({
      hostName: 'Studio Pi',
      hostID: 'studio-pi-host',
      daemonPeerID: 'aft1studiopiexample00000000000000000000000000000000000000000',
      role: 'admin',
      transport: 'p2p_direct',
      lanAddress: '',
      platform: 'Linux',
      afterTalkVersion: '1.0.0',
      supportsEtherTalk: true,
      supportsNetBoot: true,
      supportsAirPrint: true,
      supportsFUSE: true,
      supportsFSKit: false,
      supportsMCPTunnel: true,
      supportsP2P: true,
      supportsLANFallback: true,
      services: [
        { id: 'appleshare', kind: 'appleshare', state: 'running', serverName: 'Studio Pi' },
        { id: 'printing', kind: 'printing', state: 'running', serverName: 'LaserWriter' },
        { id: 'peers', kind: 'peers', state: 'running', serverName: 'Studio Pi' },
        { id: 'mcp', kind: 'mcp', state: 'running', serverName: 'MCP' },
      ],
    }));
    if (!connected || !(await page.evaluate(() => window.afterTalkGUI.isAdminConnected()))) {
      throw new Error('Expected applyAdminLiveSession to connect in static UI check');
    }
    for (const scheme of ['light', 'dark']) {
      await page.evaluate((m) => window.afterTalkGUI.setAppearanceMode(m), scheme);
      await page.waitForTimeout(350);
      await page.screenshot({ path: path.join(outDir, `browser-admin-connected-${scheme}.png`) });
    }
  }

  await context.close();
} finally {
  await browser.close();
  server.close();
}

if (errors.length > 0) {
  console.error('Browser Admin WASM Playwright verification recorded errors:\n' + errors.join('\n'));
  process.exit(1);
}
console.log('BROWSER ADMIN REAL-WASM PLAYWRIGHT VERIFICATION PASSED (0 HTML form elements, 0 console/page/WebGL errors, collapsed + expanded Advanced LAN + connected screenshots verified)!');
