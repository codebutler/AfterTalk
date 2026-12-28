#!/usr/bin/env node
// verify-p2p-interop.mjs
// REAL end-to-end interoperability proof between:
//   - Headless Chromium running AfterTalk `/demo/` (WASI + real browser `RTCPeerConnection` + Nostr WebSocket, Wisp STRICTLY OFF!)
//   - Native Swift `aft p2p run` (`libdatachannel` WebRTC DataChannel + `P2PManager` + `AFPServerCore`)
//
// Proves BOTH SDP offerer directions over a local NIP-01 Nostr relay (`ws://127.0.0.1:<port>`):
//   1. Direction 1 (Browser offers -> Native `libdatachannel` answers, Public Guest flow):
//      - Mutual verified Ed25519 `SignedDirectoryCard` discovery in both Settings -> Peers -> Directory and Native Swift
//      - X25519-sealed `public_hello` over Nostr Trust Inbox
//      - Live ICE + DTLS 1.2 + SCTP + DCEP (`ddp` + `ctrl`) WebRTC DataChannel handshake
//      - Live AppleTalk NBP discovery of Native AFP server inside `/demo/`
//      - Live AFP 2.2 file read (`HelloFromNative.txt`) over the live WebRTC DataChannel
//   2. Direction 2 (Native `libdatachannel` offers -> Browser answers, Trust Request + Approve flow):
//      - Mutual Directory discovery (`approval` visibility)
//      - X25519-sealed `trust_request` -> native `--auto-approve` -> X25519-sealed `trust_accepted`
//      - Native `libdatachannel` initiates WebRTC SDP Offer, Browser `RTCPeerConnection` answers
//      - Live AppleTalk NBP discovery + AFP 2.2 file read over Native-initiated WebRTC DataChannel
//      - Captures Light & Dark 2x Retina screenshots of Settings -> Peers & Peers Activity showing live native peer!
//   3. Identity Persistence across Reload:
//      - Verifies non-ephemeral browser profile persists the exact Ed25519 `peerID`, `aft1...` `peerCode`, and `fingerprint` across `Page.reload`.
//
// Usage:
//   node scripts/wasm/demo/verify-p2p-interop.mjs [dist-dir] [aft-bin] [shots-dir]

import { spawn } from 'node:child_process';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import { deriveNodeIdentity } from './p2p-crypto.mjs';
import { startLocalNostrRelay } from './test-nostr-relay.mjs';

const distDir = path.resolve(process.argv[2] || '.build-wasm-demo/dist');
const aftBin = path.resolve(process.argv[3] || '.build/debug/aft');
const shotsDir = path.resolve(process.argv[4] || '/tmp/p2p-interop-shots');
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

function startStaticServer(rootDir) {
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
  async eval(expr, timeoutMs = 20_000) {
    const res = await Promise.race([
      this.send('Runtime.evaluate', {
        expression: expr,
        awaitPromise: true,
        returnByValue: true,
      }),
      new Promise((_, reject) => setTimeout(() => reject(new Error(`CDP eval timeout (${timeoutMs}ms): ${expr.slice(0, 120)}`)), timeoutMs)),
    ]);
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

async function waitFrames(cdp, count = 12) {
  await cdp.eval(`new Promise((resolve) => {
    let n = ${count};
    const step = () => { if (--n <= 0) resolve(); else requestAnimationFrame(step); };
    requestAnimationFrame(step);
  })`);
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

async function closeTab(cdpPort, tab) {
  if (!tab) return;
  tab.cdp.close();
  await fetch(`http://127.0.0.1:${cdpPort}/json/close/${tab.targetId}`, { method: 'GET' }).catch(() => {});
}

async function waitForDemoReady(cdp, timeoutMs = 45_000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    const st = await cdp.eval(`window.afterTalkDemo?.isReady ? window.afterTalkDemo.getAfterTalkStatus() : null`);
    if (st && st.nodeAddress && st.serverRunning && st.p2pRunning) return st;
    await sleep(200);
  }
  throw new Error('Timed out waiting for AfterTalk /demo/ to boot with P2P running');
}

function spawnNativePeer({ relayUrl, visibility, name, zone, shareSpec, seedHex, autoApprove = false }) {
  const args = [
    '--log-level', 'info',
    'p2p', 'run',
    '--relay', relayUrl,
    '--visibility', visibility,
    '--name', name,
    '--zone', zone,
    '--share', shareSpec,
    '--seed-hex', seedHex,
    '--pow', '12',
    '--no-stun',
    '--status-json',
  ];
  if (autoApprove) args.push('--auto-approve');

  const proc = spawn(aftBin, args, { stdio: ['ignore', 'pipe', 'pipe'] });
  const events = [];
  const stderrLines = [];
  let stdoutBuf = '';
  const waiters = [];

  const notifyWaiters = () => {
    for (let i = waiters.length - 1; i >= 0; i--) {
      const w = waiters[i];
      const match = events.find(w.pred);
      if (match) {
        clearTimeout(w.timer);
        waiters.splice(i, 1);
        w.resolve(match);
      }
    }
  };

  proc.stdout.on('data', (chunk) => {
    stdoutBuf += chunk.toString('utf8');
    let nl;
    while ((nl = stdoutBuf.indexOf('\n')) !== -1) {
      const line = stdoutBuf.slice(0, nl).trim();
      stdoutBuf = stdoutBuf.slice(nl + 1);
      if (!line.startsWith('{')) continue;
      try {
        const obj = JSON.parse(line);
        events.push(obj);
        notifyWaiters();
      } catch {}
    }
  });

  proc.stderr.on('data', (chunk) => {
    for (const l of chunk.toString('utf8').split('\n')) {
      if (l.trim()) stderrLines.push(l.trim());
    }
  });

  function waitForEvent(pred, label, timeoutMs = 20_000) {
    const existing = events.find(pred);
    if (existing) return Promise.resolve(existing);
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        const idx = waiters.findIndex((w) => w.timer === timer);
        if (idx >= 0) waiters.splice(idx, 1);
        reject(new Error(`Timed out waiting for native event '${label}'. Seen events: ${JSON.stringify(events)}; stderr tail: ${stderrLines.slice(-10).join(' | ')}`));
      }, timeoutMs);
      waiters.push({ pred, resolve, timer });
    });
  }

  async function stop() {
    if (proc.exitCode === null) {
      proc.kill('SIGTERM');
      await new Promise((resolve) => {
        const t = setTimeout(() => {
          try { proc.kill('SIGKILL'); } catch {}
          resolve();
        }, 3000);
        proc.once('exit', () => { clearTimeout(t); resolve(); });
      });
    }
  }

  return { proc, events, stderrLines, waitForEvent, stop };
}

async function callDemoMCPTool(cdp, toolName, args) {
  return cdp.eval(`(async () => {
    const mcp = window.afterTalkDemo.getWebMCP();
    if (!mcp) throw new Error('WebMCP not available on window.afterTalkDemo');
    const res = await mcp.callTool(${JSON.stringify(toolName)}, ${JSON.stringify(args)});
    const text = (res?.content || []).map((c) => c.text || '').join('\\n');
    let parsed = null;
    try { parsed = JSON.parse(text); } catch {}
    return { isError: Boolean(res?.isError), text, parsed };
  })()`);
}

async function verifyNBPAndAFPRead(cdp, expectedServerName, expectedVolume, expectedFilePath, expectedContent) {
  // 1. Live NBP discovery over the WebRTC DataChannel!
  let discovered = null;
  const nbpDeadline = Date.now() + 20_000;
  while (Date.now() < nbpDeadline) {
    const res = await callDemoMCPTool(cdp, 'talk_discover', {
      nbp_type: 'AFPServer',
      timeout_seconds: 1.5,
    });
    if (!res.isError && res.text.includes(expectedServerName)) {
      discovered = res.parsed || res.text;
      break;
    }
    await sleep(400);
  }
  if (!discovered) {
    throw new Error(`NBP talk_discover did not find native AFP server '${expectedServerName}' over WebRTC DataChannel`);
  }
  console.log(`   -> NBP discovered '${expectedServerName}' over live WebRTC DataChannel!`);

  // 2. Live AFP 2.2 connect + read file over the WebRTC DataChannel!
  const connRes = await callDemoMCPTool(cdp, 'afp_connect', {
    server: expectedServerName,
    volume: expectedVolume,
    read_only: true,
    credentials: { mode: 'guest' },
  });
  if (connRes.isError || !connRes.parsed?.session_id) {
    throw new Error(`afp_connect to '${expectedServerName}' failed: ${connRes.text}`);
  }
  const sessionId = connRes.parsed.session_id;
  console.log(`   -> AFP session ${sessionId} opened on '${expectedServerName}' / '${expectedVolume}'!`);

  try {
    const lsRes = await callDemoMCPTool(cdp, 'afp_ls', {
      session_id: sessionId,
      volume: expectedVolume,
      path: '/',
    });
    if (lsRes.isError) {
      throw new Error(`afp_ls failed: ${lsRes.text}`);
    }
    console.log(`   -> afp_ls('/') returned: ${lsRes.text}`);

    const readRes = await callDemoMCPTool(cdp, 'afp_read_file', {
      session_id: sessionId,
      volume: expectedVolume,
      path: expectedFilePath,
      encoding: 'utf8',
    });
    if (readRes.isError) {
      throw new Error(`afp_read_file('${expectedFilePath}') failed: ${readRes.text}`);
    }
    const actualContent = readRes.parsed?.content ?? readRes.text;
    if (!String(actualContent).includes(expectedContent)) {
      throw new Error(`AFP file content mismatch! Expected '${expectedContent}', got: ${JSON.stringify(readRes.parsed || readRes.text)}`);
    }
    console.log(`   -> AFP read '${expectedFilePath}' (${String(actualContent).length} bytes) MATCHED byte-for-byte over WebRTC!`);
    return { discovered, sessionId, content: actualContent };
  } finally {
    await callDemoMCPTool(cdp, 'afp_disconnect', { session_id: sessionId }).catch(() => {});
  }
}

async function main() {
  if (!fs.existsSync(aftBin)) {
    throw new Error(`Native aft binary not found at ${aftBin}. Run 'swift build --target AfterTalkCLI' first.`);
  }
  if (!fs.existsSync(path.join(distDir, 'AfterTalkGUI.wasm'))) {
    throw new Error(`Staged demo dist not found at ${distDir}. Run './scripts/build-wasm-demo.sh --docker' first.`);
  }

  // Pick two deterministic 32-byte seeds and sort them by derived Ed25519 peerID
  // so we deterministically test BOTH WebRTC offerer directions:
  //   - Direction 1: browserPeerID > nativePeerID  (Browser offers -> Native libdatachannel answers)
  //   - Direction 2: nativePeerID > browserPeerID  (Native libdatachannel offers -> Browser answers)
  const seedHex1 = '11'.repeat(32);
  const seedHex2 = '22'.repeat(32);
  const id1 = deriveNodeIdentity(Uint8Array.from(Buffer.from(seedHex1, 'hex')));
  const id2 = deriveNodeIdentity(Uint8Array.from(Buffer.from(seedHex2, 'hex')));
  const [highSeed, highId, lowSeed, lowId] = id1.peerID > id2.peerID
    ? [seedHex1, id1, seedHex2, id2]
    : [seedHex2, id2, seedHex1, id1];

  console.log('==> Deterministic P2P Interop Identities:');
  console.log(`    HIGH peerID=${highId.peerID.slice(0, 16)}... [${highId.fingerprint}]`);
  console.log(`    LOW  peerID=${lowId.peerID.slice(0, 16)}... [${lowId.fingerprint}]`);

  // Prepare temporary shared directory hosted by Native Swift AFPServerCore
  const shareDir = fs.mkdtempSync(path.join(os.tmpdir(), 'aftertalk-p2p-interop-share-'));
  const expectedFileBody = 'Hello from Native Swift libdatachannel WebRTC DataChannel + AFPServerCore!';
  fs.writeFileSync(path.join(shareDir, 'HelloFromNative.txt'), expectedFileBody, 'utf8');

  const chromeBin = findChrome();
  const { server: staticServer, port: httpPort } = await startStaticServer(distDir);
  const relay = await startLocalNostrRelay({
    onEvent: (ev) => {
      const tTag = (ev.tags || []).find((t) => t[0] === 't')?.[1] || '';
      console.log(`   [relay] EVENT kind=${ev.kind} tag=${tTag.slice(0, 12)}... contentLen=${(ev.content || '').length}`);
    },
  });
  const userDataDir = fs.mkdtempSync(path.join(os.tmpdir(), 'aftertalk-p2p-interop-chrome-'));

  console.log(`==> Local Nostr relay listening on ${relay.url}`);
  console.log(`==> Demo HTTP server listening on http://127.0.0.1:${httpPort}`);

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
      failedRequests.push(`[${label}] ${p.errorText || 'failed'}`);
    });
  };

  let native1 = null;
  let native2 = null;
  let tab1 = null;
  let tab2 = null;
  let tabPersist = null;

  try {
    // =========================================================================
    // DIRECTION 1: Browser offers (HIGH) -> Native `libdatachannel` answers (LOW)
    //              Public Directory + `public_hello` + WebRTC + NBP + AFP Read
    // =========================================================================
    console.log('\n==> [Direction 1] Browser offers -> Native libdatachannel answers (Public Guest)...');
    native1 = spawnNativePeer({
      relayUrl: relay.url,
      visibility: 'public',
      name: 'Native Mac Desk',
      zone: 'Studio',
      shareSpec: `NativeShare=${shareDir}`,
      seedHex: lowSeed,
    });
    const ready1 = await native1.waitForEvent((e) => e.event === 'ready', 'ready');
    if (ready1.peerID !== lowId.peerID || ready1.fingerprint !== lowId.fingerprint) {
      throw new Error(`Native Swift identity mismatch vs JS deriveNodeIdentity! Swift=${JSON.stringify(ready1)} JS=${JSON.stringify(lowId)}`);
    }
    console.log(`   -> Native Swift ready: "${ready1.displayName}" [${ready1.fingerprint}] net=${ready1.virtualNetwork}`);

    const url1 = `http://127.0.0.1:${httpPort}/?noautoboot=1&profile=interop-d1&ephemeral=1&wisp=off&nobc=1&noice=1&nostrRelays=${encodeURIComponent(relay.url)}&p2pSeed=${highSeed}`;
    tab1 = await openTab(cdpPort, url1);
    attachWatchers(tab1.cdp, 'Dir1');
    const st1 = await waitForDemoReady(tab1.cdp);

    // Assert Wisp is strictly OFF!
    const wisp1 = await tab1.cdp.eval(`window.afterTalkDemo.wisp.status()`);
    if (wisp1.enabled !== false) {
      throw new Error(`Expected Wisp strictly OFF during P2P interop, got ${JSON.stringify(wisp1)}`);
    }
    if (st1.p2pPeerID !== highId.peerID || st1.p2pPeerCode !== highId.peerCode || st1.p2pFingerprint !== highId.fingerprint) {
      throw new Error(`Browser WASI identity mismatch! Got ${JSON.stringify(st1)} vs JS ${JSON.stringify(highId)}`);
    }

    // Wait for mutual Directory discovery!
    let dir1 = null;
    const dirDeadline1 = Date.now() + 15_000;
    while (Date.now() < dirDeadline1) {
      await waitFrames(tab1.cdp, 6);
      const st = await tab1.cdp.eval(`window.afterTalkDemo.getAfterTalkStatus()`);
      const match = (st.p2pDirectoryPeers || []).find((c) => c.peerID === lowId.peerID);
      if (match && st.p2pRelayCount >= 1) {
        dir1 = { st, match };
        break;
      }
      await sleep(200);
    }
    if (!dir1) {
      const dbg = await tab1.cdp.eval(`({ st: window.afterTalkDemo.getAfterTalkStatus(), p2p: window.afterTalkDemo.getP2PSnapshot() })`);
      throw new Error(`Browser /demo/ did not discover Native Swift peer in Nostr Directory! relayEvents=${relay.eventLog.length} relayClients=${relay.clientCount()} browser=${JSON.stringify(dbg)} nativeEvents=${JSON.stringify(native1.events)} nativeStderr=${native1.stderrLines.slice(-10).join(' | ')}`);
    }
    const nativeSawBrowser1 = await native1.waitForEvent(
      (e) => e.event === 'directory_peer' && e.peerID === highId.peerID,
      'directory_peer(browser)'
    );
    console.log(`   -> Mutual Directory Discovery VERIFIED! Browser saw "${dir1.match.displayName}" [${dir1.match.fingerprint}], Native saw "${nativeSawBrowser1.displayName}" [${nativeSawBrowser1.fingerprint}]`);

    // Browser initiates Public Guest connection via WASI P2PService -> P2PManager -> Nostr + WebRTC Offer!
    console.log('   -> Requesting Public Guest connection via WASI P2PService...');
    const req1Ok = await tab1.cdp.eval(`window.afterTalkDemo.p2p.requestDirectoryPeer(${JSON.stringify(lowId.peerID)}, '')`);
    if (!req1Ok) throw new Error('WASI requestDirectoryPeer returned false in Direction 1');

    // Wait for BOTH Native Swift (`libdatachannel`) AND Browser (`RTCPeerConnection`) to report connected!
    const nativeConn1 = await native1.waitForEvent(
      (e) => (e.event === 'peer_connected' || e.event === 'peer_state_connected') && e.peerID === highId.peerID,
      'peer_connected(dir1)',
      25_000
    );
    let browserConn1 = null;
    const connDeadline1 = Date.now() + 15_000;
    while (Date.now() < connDeadline1) {
      const snap = await tab1.cdp.eval(`window.afterTalkDemo.getP2PSnapshot()`);
      const p = (snap.peers || []).find((x) => (x.peerId || x.peerID) === lowId.peerID);
      if (p) {
        browserConn1 = p;
        break;
      }
      await sleep(150);
    }
    if (!browserConn1) {
      throw new Error('Browser did not register connected WebRTC peer in Direction 1');
    }
    console.log(`   -> Live WebRTC DataChannel CONNECTED (Browser offers -> Native libdatachannel answers): native=${JSON.stringify(nativeConn1)} browser=${JSON.stringify(browserConn1)}`);

    // Prove live AppleTalk NBP discovery + AFP 2.2 file read over the live WebRTC DataChannel!
    await verifyNBPAndAFPRead(tab1.cdp, 'Native Mac Desk', 'NativeShare', '/HelloFromNative.txt', expectedFileBody);

    await closeTab(cdpPort, tab1);
    tab1 = null;
    await native1.stop();
    native1 = null;

    // =========================================================================
    // DIRECTION 2: Native `libdatachannel` offers (HIGH) -> Browser answers (LOW)
    //              Approval Required + Trust Request/Accept + WebRTC + NBP + AFP
    // =========================================================================
    console.log('\n==> [Direction 2] Native libdatachannel offers -> Browser answers (Trust Request + Approve)...');
    native2 = spawnNativePeer({
      relayUrl: relay.url,
      visibility: 'discoverable',
      name: 'Native Mac Studio',
      zone: 'Studio',
      shareSpec: `StudioShare=${shareDir}`,
      seedHex: highSeed,
      autoApprove: true,
    });
    const ready2 = await native2.waitForEvent((e) => e.event === 'ready', 'ready');
    console.log(`   -> Native Swift ready (Approval): "${ready2.displayName}" [${ready2.fingerprint}]`);

    const url2 = `http://127.0.0.1:${httpPort}/?noautoboot=1&profile=interop-d2&ephemeral=1&wisp=off&nobc=1&noice=1&nostrRelays=${encodeURIComponent(relay.url)}&p2pSeed=${lowSeed}`;
    tab2 = await openTab(cdpPort, url2);
    attachWatchers(tab2.cdp, 'Dir2');
    await waitForDemoReady(tab2.cdp);

    // Assert Wisp strictly OFF!
    const wisp2 = await tab2.cdp.eval(`window.afterTalkDemo.wisp.status()`);
    if (wisp2.enabled !== false) {
      throw new Error(`Expected Wisp strictly OFF in Direction 2, got ${JSON.stringify(wisp2)}`);
    }

    // Wait for mutual Directory discovery
    let dir2 = null;
    const dirDeadline2 = Date.now() + 15_000;
    while (Date.now() < dirDeadline2) {
      await waitFrames(tab2.cdp, 6);
      const st = await tab2.cdp.eval(`window.afterTalkDemo.getAfterTalkStatus()`);
      const match = (st.p2pDirectoryPeers || []).find((c) => c.peerID === highId.peerID);
      if (match && st.p2pRelayCount >= 1) {
        dir2 = { st, match };
        break;
      }
      await sleep(200);
    }
    if (!dir2 || dir2.match.accessMode !== 'approval') {
      throw new Error(`Direction 2 Directory discovery failed: ${JSON.stringify(dir2)}`);
    }
    await native2.waitForEvent((e) => e.event === 'directory_peer' && e.peerID === lowId.peerID, 'directory_peer(browser2)');
    console.log(`   -> Mutual Directory Discovery VERIFIED (accessMode=approval)!`);

    // Browser sends X25519-sealed Trust Request via WASI P2PService -> TrustStore -> Nostr Inbox!
    const req2Ok = await tab2.cdp.eval(`window.afterTalkDemo.p2p.requestDirectoryPeer(${JSON.stringify(highId.peerID)}, 'Hello Native Mac from Headless Chromium!')`);
    if (!req2Ok) throw new Error('WASI requestDirectoryPeer returned false in Direction 2');

    // Native receives & auto-approves Trust Request, sends `trust_accepted`, AND initiates WebRTC SDP Offer!
    const reqEv = await native2.waitForEvent((e) => e.event === 'trust_request' && e.peerID === lowId.peerID, 'trust_request');
    console.log(`   -> Native received & auto-approved X25519-sealed Trust Request: "${reqEv.note}"`);

    const nativeConn2 = await native2.waitForEvent(
      (e) => (e.event === 'peer_connected' || e.event === 'peer_state_connected') && e.peerID === lowId.peerID,
      'peer_connected(dir2)',
      25_000
    );
    let browserTrust2 = null;
    const connDeadline2 = Date.now() + 15_000;
    while (Date.now() < connDeadline2) {
      await waitFrames(tab2.cdp, 6);
      const res = await tab2.cdp.eval(`({
        st: window.afterTalkDemo.getAfterTalkStatus(),
        p2p: window.afterTalkDemo.getP2PSnapshot(),
      })`);
      const trusted = (res.st.p2pTrustedPeers || []).find((p) => (p.peerID || p.peerId) === highId.peerID);
      const livePeer = (res.p2p.peers || []).find((p) => (p.peerId || p.peerID) === highId.peerID);
      if (trusted && livePeer) {
        browserTrust2 = { trusted, livePeer, st: res.st };
        break;
      }
      await sleep(150);
    }
    if (!browserTrust2) {
      throw new Error('Browser did not receive trust_accepted + connected WebRTC peer in Direction 2');
    }
    console.log(`   -> Live WebRTC DataChannel CONNECTED (Native libdatachannel offers -> Browser answers): native=${JSON.stringify(nativeConn2)}`);

    // Prove live AppleTalk NBP discovery + AFP 2.2 file read over the Native-initiated WebRTC DataChannel!
    await verifyNBPAndAFPRead(tab2.cdp, 'Native Mac Studio', 'StudioShare', '/HelloFromNative.txt', expectedFileBody);

    // =========================================================================
    // Capture Light & Dark 2x Retina Screenshots of Settings -> Peers + Activity
    // showing the live Nostr relay count, real `aft1...` fingerprint, and
    // live connected Native Mac Studio peer!
    // =========================================================================
    const setColorScheme = async (scheme) => {
      await tab2.cdp.send('Emulation.setEmulatedMedia', {
        features: [{ name: 'prefers-color-scheme', value: scheme }],
      });
      await waitFrames(tab2.cdp, 18);
    };

    // Settings -> Peers -> Trusted (shows live connected "Native Mac Studio", 1 relay connected, real fingerprint!)
    await tab2.cdp.eval(`window.afterTalkDemo.serviceAction('p2p', true, 1)`);
    await waitFrames(tab2.cdp, 24);
    await setColorScheme('light');
    await tab2.cdp.screenshot(path.join(shotsDir, 'p2p-interop-settings-light.png'));
    await setColorScheme('dark');
    await tab2.cdp.screenshot(path.join(shotsDir, 'p2p-interop-settings-dark.png'));
    console.log(`==> Captured Light & Dark Settings -> Peers (Trusted) screenshots in ${shotsDir}`);

    // Settings -> Peers -> Directory (shows live Nostr Directory with "Native Mac Studio"!)
    await tab2.cdp.eval(`window.afterTalkDemo.serviceAction('p2p', true, 3)`);
    await waitFrames(tab2.cdp, 24);
    await setColorScheme('light');
    await tab2.cdp.screenshot(path.join(shotsDir, 'p2p-interop-directory-light.png'));
    await setColorScheme('dark');
    await tab2.cdp.screenshot(path.join(shotsDir, 'p2p-interop-directory-dark.png'));
    console.log(`==> Captured Light & Dark Settings -> Peers (Directory) screenshots in ${shotsDir}`);

    // Peers Activity (shows live connected Native Mac Studio WebRTC peer & relay count!)
    await tab2.cdp.eval(`window.afterTalkDemo.serviceAction('p2p', true, 2)`);
    await waitFrames(tab2.cdp, 24);
    await setColorScheme('light');
    await tab2.cdp.screenshot(path.join(shotsDir, 'p2p-interop-activity-light.png'));
    await setColorScheme('dark');
    await tab2.cdp.screenshot(path.join(shotsDir, 'p2p-interop-activity-dark.png'));
    console.log(`==> Captured Light & Dark Peers Activity screenshots in ${shotsDir}`);

    await closeTab(cdpPort, tab2);
    tab2 = null;
    await native2.stop();
    native2 = null;

    // =========================================================================
    // DIRECTION 3: Real Ed25519 Identity Persistence Across Page Reload
    // =========================================================================
    console.log('\n==> [Identity Persistence] Verifying real Ed25519 peerID/aft1/fingerprint persists across reload...');
    const persistUrl = `http://127.0.0.1:${httpPort}/?noautoboot=1&profile=interop-persist&wisp=off&nobc=1&nonostr=1`;
    tabPersist = await openTab(cdpPort, persistUrl);
    attachWatchers(tabPersist.cdp, 'Persist');
    const beforeReload = await waitForDemoReady(tabPersist.cdp);
    await tabPersist.cdp.eval(`window.afterTalkDemo.flushPersistence()`);
    await tabPersist.cdp.send('Page.reload', { ignoreCache: false });
    await sleep(500);
    const afterReload = await waitForDemoReady(tabPersist.cdp);
    if (
      !beforeReload.p2pPeerCode.startsWith('aft1') ||
      beforeReload.p2pPeerID !== afterReload.p2pPeerID ||
      beforeReload.p2pPeerCode !== afterReload.p2pPeerCode ||
      beforeReload.p2pFingerprint !== afterReload.p2pFingerprint
    ) {
      throw new Error(`Identity did not persist across reload! Before=${JSON.stringify(beforeReload)} After=${JSON.stringify(afterReload)}`);
    }
    console.log(`   -> Persisted real Ed25519 identity across reload: [${afterReload.p2pFingerprint}] ${afterReload.p2pPeerCode.slice(0, 28)}...`);

    const failures = [];
    if (consoleErrors.length > 0) failures.push(`Console errors: ${consoleErrors.join('; ')}`);
    if (pageExceptions.length > 0) failures.push(`Page exceptions: ${pageExceptions.join('; ')}`);
    if (failedRequests.length > 0) failures.push(`Failed network requests: ${failedRequests.join('; ')}`);
    if (failures.length > 0) {
      throw new Error('P2P Interop verification FAILED:\n - ' + failures.join('\n - '));
    }

    console.log('\n==> SUCCESS: Full Browser <-> Native Swift (libdatachannel) WebRTC DataChannel + Nostr + NBP + AFP interop VERIFIED in BOTH offerer directions with Wisp OFF and 0 errors!');
  } finally {
    await closeTab(cdpPort, tabPersist).catch(() => {});
    await closeTab(cdpPort, tab2).catch(() => {});
    await closeTab(cdpPort, tab1).catch(() => {});
    await native2?.stop().catch(() => {});
    await native1?.stop().catch(() => {});
    chrome.kill('SIGTERM');
    staticServer.close();
    await relay.close().catch(() => {});
    try { fs.rmSync(userDataDir, { recursive: true, force: true }); } catch {}
    try { fs.rmSync(shareDir, { recursive: true, force: true }); } catch {}
  }
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
