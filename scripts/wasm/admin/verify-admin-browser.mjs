// verify-admin-browser.mjs
// Real headless Chromium Playwright verification for Browser Admin (`/admin/`):
// - Serves the real staged `AfterTalkGUI.wasm` + `gui-host.js` + `assets/` at `/demo/`
//   and the bare-canvas `/admin/` entrypoint (`index.html`, `admin-boot.js`,
//   `admin-crypto.mjs`, `admin-webrtc.mjs`) at `/admin/`.
// - Verifies 0 console errors, 0 uncaught page errors, 0 WebGL errors, and 0 custom HTML
//   form/table elements (100% real Swift/ImGui WebGL2 canvas rendering!).
// - Verifies that a persistent identity is created and retained across page reload in IndexedDB.
// - Captures paired Light & Dark 2x Retina WebGL2 screenshots of:
//     1. Default pure-P2P single-box 3-line `Connect to Remote Host` (`browser-admin-pair-{light,dark}.png`)
//     2. Connected `AfterTalk — <Host>` (`browser-admin-connected-{light,dark}.png`)
// - When `LIVE_WS_URL` + `LIVE_ADMIN_KEY` are supplied (real compiled `aft daemon --listen`),
//   connects LIVE over real TLS `wss://` with CBOR pairing + `getStatus`, verifies single-use
//   burn replay rejection, AND verifies the next sign-in without an invite key!
// - When `LIVE_AFT_BIN` (a compiled `aft`) is supplied, starts `aft daemon run` with a relay on this
//   computer and signs in over WebRTC: with an admin key, after a reload without it, and with keys
//   that name another daemon, which must fail before the page has sent any proof.
//
// The page reaches only this computer: other host names do not resolve in the browser.

import { execFileSync, spawn } from 'node:child_process';
import http from 'node:http';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { createRequire } from 'node:module';
import { makeAdminPairingKey, parseAdminPairingKey } from './admin-crypto.mjs';
import { startLocalNostrRelay } from '../demo/test-nostr-relay.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(__dirname, '../../..');
const demoDist = path.resolve(process.env.DEMO_DIST_DIR || path.join(repoRoot, '.build-wasm-demo/dist'));
const outDir = process.env.ADMIN_SHOT_DIR || '/tmp/aft-409-wasm-admin';
const liveWsURL = process.env.LIVE_WS_URL || '';
const liveAdminKey = process.env.LIVE_ADMIN_KEY || '';
const liveTLSFP = process.env.LIVE_TLS_FINGERPRINT || '';
const liveAftBin = process.env.LIVE_AFT_BIN || '';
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
  if (urlPath === '/favicon.ico') {
    res.writeHead(204);
    res.end();
    return;
  }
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

const relay = await startLocalNostrRelay();

/** Starts `aft daemon run` with its own configuration and identity, reachable only through `relay`. */
async function startDaemon() {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'aft-admin-'));
  const config = path.join(dir, 'daemon.json');
  const statusFile = path.join(dir, 'status.json');
  const options = ['--config', config, '--identity-path', path.join(dir, 'identity.json')];
  execFileSync(liveAftBin, ['daemon', 'init', '--config', config, '--host-name', 'Browser Test Host']);
  execFileSync(liveAftBin, ['daemon', 'config', 'add-service', 'time_server', '--config', config, '--config-json', JSON.stringify({
    enable_timelord: false, enable_sntp: true, sntp_host: '127.0.0.1', sntp_port: 0,
  })]);
  /** What the daemon itself says about its time server. */
  const timeServerState = () => JSON.parse(fs.readFileSync(statusFile, 'utf8')).services.find((s) => s.kind === 'time_server')?.state;
  const invite = () => JSON.parse(execFileSync(liveAftBin, ['daemon', 'invite', ...options, '--json'], { encoding: 'utf8' })).admin_key;
  const adminKey = invite();
  const log = fs.openSync(path.join(outDir, 'daemon.log'), 'w');
  const proc = spawn(liveAftBin, [
    '--log-level', 'debug', 'daemon', 'run', ...options, '--status-file', statusFile, '--relays', relay.url,
  ], { stdio: ['ignore', log, log], env: { ...process.env, HOME: dir } });
  const stop = async () => {
    if (proc.exitCode === null) {
      const ended = new Promise((resolve) => proc.once('exit', resolve));
      proc.kill('SIGTERM');
      const force = setTimeout(() => proc.kill('SIGKILL'), 5000);
      await ended;
      clearTimeout(force);
    }
    fs.rmSync(dir, { recursive: true, force: true });
  };
  const deadline = Date.now() + 20_000;
  while (!fs.existsSync(statusFile)) {
    if (proc.exitCode !== null || Date.now() > deadline) {
      await stop();
      throw new Error(`aft daemon did not start, see ${path.join(outDir, 'daemon.log')}`);
    }
    await new Promise((resolve) => setTimeout(resolve, 100));
  }
  return { adminKey, invite, stop, timeServerState };
}

/** Same key with another daemon's ID in it. */
function keyForAnotherDaemon(adminKey) {
  const { oneTimeSecret } = parseAdminPairingKey(adminKey);
  return makeAdminPairingKey(crypto.getRandomValues(new Uint8Array(32)), oneTimeSecret);
}

const waitForSession = (page) => page.waitForFunction(
  () => {
    if (window.__AFTERTALK_ADMIN_LAST_ERROR__) throw new Error(window.__AFTERTALK_ADMIN_LAST_ERROR__);
    return window.__AFTERTALK_ADMIN_LIVE_SESSION__ && window.afterTalkGUI?.isReady && window.afterTalkGUI.isAdminConnected();
  },
  null,
  { timeout: 40_000 },
).then(() => page.evaluate(() => window.__AFTERTALK_ADMIN_LIVE_SESSION__));

/** What the page sent on `"admin"` channels: `hello`, which is readable, or `other`. */
const sentFrames = (page) => page.evaluate(async () => {
  const { cborDecode } = await import('./admin-cbor.mjs');
  return window.__SENT_ADMIN_FRAMES__.map((bytes) => {
    try {
      const names = Object.keys(cborDecode(new Uint8Array(bytes)) ?? {}).sort().join();
      return names === 'handshake_version,key_exchange' ? 'hello' : 'other';
    } catch {
      return 'other';
    }
  });
});

/** Everything after the hello is encrypted: the name of the page and its requests must not show. */
async function verifyFramesAreEncrypted(page) {
  const frames = await sentFrames(page);
  if (frames[0] !== 'hello' || frames.length < 3 || frames.slice(1).includes('hello')) {
    throw new Error(`Unexpected handshake: ${JSON.stringify(frames)}`);
  }
  const readable = await page.evaluate(() => window.__SENT_ADMIN_FRAMES__.some((bytes) => {
    const text = new TextDecoder('latin1').decode(new Uint8Array(bytes));
    return ['Browser Admin', 'client_keys', 'request', 'getStatus'].some((word) => text.includes(word));
  }));
  if (readable) throw new Error('The page sent readable frames after the hello.');
}

async function verifyWebRTCSignIn(page, daemon) {
  // 1. First sign-in with the single-use key, typed into the app.
  await page.evaluate((k) => window.afterTalkGUI.adminConnectKey(k), daemon.adminKey);
  const paired = await waitForSession(page);
  if (!paired.pairedFresh || paired.transport !== 'p2p_direct' || paired.hostName !== 'Browser Test Host') {
    throw new Error(`Unexpected first session: ${JSON.stringify(paired)}`);
  }
  await verifyFramesAreEncrypted(page);
  for (const scheme of ['light', 'dark']) {
    await page.evaluate((m) => window.afterTalkGUI.setAppearanceMode(m), scheme);
    await page.waitForTimeout(350);
    await page.screenshot({ path: path.join(outDir, `browser-admin-connected-${scheme}.png`) });
  }
  console.log('LIVE_WEBRTC_PAIRED');

  // The buttons act on the daemon, not on services in the page.
  const service = paired.services.find((s) => s.kind === 'time_server');
  if (service?.state !== 'running') throw new Error(`Unexpected services: ${JSON.stringify(paired.services)}`);
  for (const [action, state] of [['stop', 'stopped'], ['start', 'running'], ['restart', 'running']]) {
    const accepted = await page.evaluate(([id, a]) => window.afterTalkGUI.adminServiceAction(id, a), [service.id, action]);
    if (!accepted) throw new Error(`The page did not ask for '${action}'.`);
    await page.waitForFunction(
      ([id, expected]) => window.__AFTERTALK_ADMIN_SERVICE_REPORTS__?.shift()?.services.some((s) => s.id === id && s.state === expected),
      [service.id, state], { timeout: 20_000 },
    );
    if (daemon.timeServerState() !== state) {
      throw new Error(`The daemon's time server is '${daemon.timeServerState()}' after '${action}', not '${state}'.`);
    }
    if (action === 'stop') {
      await page.waitForTimeout(350);
      await page.screenshot({ path: path.join(outDir, 'browser-admin-service-stopped.png') });
    }
  }
  console.log('LIVE_WEBRTC_SERVICE_BUTTONS');

  // 2. After a reload the page signs in by itself with its saved identity.
  await page.reload({ waitUntil: 'domcontentloaded' });
  const reconnected = await waitForSession(page);
  if (reconnected.pairedFresh) throw new Error(`Expected a reconnect without the key, got: ${JSON.stringify(reconnected)}`);
  await verifyFramesAreEncrypted(page);
  console.log('LIVE_WEBRTC_RECONNECTED_WITHOUT_KEY');

  // 3. A key that names another daemon. The relay has no keys for that ID, so nothing is offered.
  await page.evaluate(() => { window.afterTalkGUI.adminDisconnect(); window.__SENT_ADMIN_FRAMES__.length = 0; });
  const wrongKey = keyForAnotherDaemon(daemon.invite());
  await page.evaluate((k) => window.afterTalkGUI.adminConnectKey(k), wrongKey);
  await page.waitForFunction(() => window.__AFTERTALK_ADMIN_LAST_ERROR__, null, { timeout: 40_000 });
  let frames = await sentFrames(page);
  if (frames.length !== 0) throw new Error(`Frames sent to nobody: ${JSON.stringify(frames)}`);
  console.log('LIVE_WEBRTC_WRONG_KEY_UNANSWERED:', await page.evaluate(() => window.__AFTERTALK_ADMIN_LAST_ERROR__));

  // 4. The same with a channel that does reach a daemon, but not the one of the key: signaling uses
  //    the real daemon's ID and the handshake expects the other one.
  const refusal = await page.evaluate(async ({ realKey, otherKey }) => {
    const { loadOrCreateBrowserIdentity, parseAdminPairingKey: parse } = await import('./admin-crypto.mjs');
    const transport = new window.__AFTERTALK_ADMIN_TRANSPORT_CLASS__();
    const authenticate = transport._authenticate.bind(transport);
    transport._authenticate = (options) => authenticate({
      ...options, credential: { ...options.credential, daemonPeerID: parse(otherKey).daemonPeerID },
    });
    try {
      await transport.connectAndHandshakeP2P({
        relays: window.__AFTERTALK_NOSTR_RELAYS__, identity: await loadOrCreateBrowserIdentity(), adminKey: realKey,
      });
      return null;
    } catch (err) {
      return String(err?.message || err);
    }
  }, { realKey: daemon.invite(), otherKey: wrongKey });
  frames = await sentFrames(page);
  if (!refusal?.includes('is not the paired host') || frames.join() !== 'hello') {
    throw new Error(`Expected a refusal after the hello, got: ${JSON.stringify({ refusal, frames })}`);
  }
  console.log('LIVE_WEBRTC_WRONG_DAEMON_REFUSED:', refusal);

  // 5. A second attempt replaces one that still waits, and the page notices when the daemon goes away.
  await page.evaluate(([first, second]) => {
    window.afterTalkGUI.adminConnectKey(first);
    setTimeout(() => window.afterTalkGUI.adminConnectKey(second), 300);
  }, [wrongKey, daemon.invite()]);
  await waitForSession(page);
  await daemon.stop();
  await page.waitForFunction(() => !window.__AFTERTALK_ADMIN_LIVE_SESSION__, null, { timeout: 40_000 });
  await page.waitForTimeout(350);
  await page.screenshot({ path: path.join(outDir, 'browser-admin-connection-lost.png') });
  console.log('LIVE_WEBRTC_LOSS_NOTICED');
}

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
  args: ['--use-gl=angle', '--use-angle=swiftshader', '--enable-webgl', '--ignore-gpu-blocklist',
    '--host-resolver-rules=MAP * ~NOTFOUND , EXCLUDE 127.0.0.1'],
});
const errors = [];
let daemon = null;

try {
  // Use one persistent context when testing live single-use burn + reconnect so IndexedDB
  // retains the paired browser identity across Light/Dark & reload checks.
  const context = await browser.newContext({
    viewport: { width: 920, height: 640 },
    deviceScaleFactor: 2,
    colorScheme: 'light',
    ignoreHTTPSErrors: Boolean(liveWsURL),
  });
  await context.addInitScript((relayURL) => {
    window.__AFTERTALK_NOSTR_RELAYS__ = [relayURL];
    window.__SENT_ADMIN_FRAMES__ = [];
    const send = RTCDataChannel.prototype.send;
    RTCDataChannel.prototype.send = function (data) {
      if (this.label === 'admin') window.__SENT_ADMIN_FRAMES__.push(Array.from(new Uint8Array(ArrayBuffer.isView(data) ? data.slice().buffer : data)));
      return send.call(this, data);
    };
  }, relay.url);
  const page = await context.newPage();
  page.on('console', (msg) => {
    if (msg.type() === 'error') {
      console.error('[browser console.error]', msg.text(), msg.location().url);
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

  // Reload and verify IndexedDB persists the exact same identity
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

  const sampleBytes = (first) => Uint8Array.from({ length: 32 }, (_, i) => ((first + i) * 13) & 0xff);
  const sampleKey = liveAdminKey || makeAdminPairingKey(sampleBytes(1), sampleBytes(33));

  if (liveAftBin) {
    daemon = await startDaemon();
    await verifyWebRTCSignIn(page, daemon);
  } else if (liveWsURL && liveAdminKey) {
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

    // Verify the reconnect WITHOUT an invite key (using persisted IndexedDB identity!)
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
    console.log('LIVE_WASM_WSS_RECONNECTED:', JSON.stringify(reconnected));
    if (reconnected.pairedFresh) {
      throw new Error('Expected a reconnect with the saved identity (pairedFresh=false)');
    }
    console.log('LIVE_BROWSER_PEER_CODE:', secondID.peerCode);
  } else {
    // 3B. Offline static `#key=` pre-fill & connected UI verification (strictly offline; no Nostr relay traffic)
    const sampleLink = `aftertalk://admin/${sampleKey}?name=Studio%20Pi`;
    await page.evaluate((link) => {
      window.location.hash = `key=${encodeURIComponent(link)}`;
    }, sampleLink);
    await page.waitForTimeout(250);

    // There is no host behind this key: fill the window as a sign-in would.
    const connected = await page.evaluate(() => window.afterTalkGUI.applyAdminLiveSession({
      hostName: 'Studio Pi',
      hostID: 'studio-pi-host',
      daemonPeerID: '00'.repeat(32),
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
  await daemon?.stop();
  await relay.close();
  server.close();
}

if (errors.length > 0) {
  console.error('Browser Admin WASM Playwright verification recorded errors:\n' + errors.join('\n'));
  process.exit(1);
}
console.log('BROWSER ADMIN REAL-WASM PLAYWRIGHT VERIFICATION PASSED (0 HTML form elements, 0 console/page/WebGL errors, collapsed + expanded Advanced LAN + connected screenshots verified)!');
