#!/usr/bin/env node
// verify-vnet-p2p.mjs
// Headless Chromium (1440x900 @ 2x) end-to-end verification & Retina screenshot
// capture for GitHub Issue #292:
//   - Virtual TCP/IP stack on `l2-switch.mjs` (`10.0.2.1/24`, DHCP, DNS)
//   - AFP over TCP/IP DSI (`10.0.2.1:548`) live `DSIGetStatus`
//   - Retro HTTP Proxy (`10.0.2.1:8080`) live virtual TCP HTTP request & Activity log
//   - MacIP Gateway (`10.0.2.1`) live start + raw IPv4 forwarding
//   - Multi-tab Browser P2P peering (`BroadcastChannel` + live `RTCPeerConnection` offer/answer)
//   - Zero console errors, zero page exceptions, zero CORS/network errors, zero WebGL errors
//
// Usage:
//   node scripts/wasm/demo/verify-vnet-p2p.mjs [dist-dir] [shots-dir]

import { spawn } from 'node:child_process';
import fs from 'node:fs';
import http from 'node:http';
import path from 'node:path';
import { startLocalNostrRelay } from './test-nostr-relay.mjs';

const distDir = path.resolve(process.argv[2] || '.build-wasm-demo/dist');
const shotsDir = path.resolve(process.argv[3] || '/tmp/aftertalk-vnet-shots');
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
    if (st && st.nodeAddress && st.serverRunning && st.dsiTCPRunning) return st;
    await sleep(200);
  }
  throw new Error('Timed out waiting for AfterTalk demo + virtual TCP/IP DSI server to boot');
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

async function main() {
  const chromeBin = findChrome();
  const { server, port } = await startServer(distDir);
  const nostrRelay = await startLocalNostrRelay();
  const userDataDir = fs.mkdtempSync('/tmp/aftertalk-vnet-chrome-');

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

  let tabA = null;
  let tabB = null;

  try {
    const relayParam = encodeURIComponent(nostrRelay.url);
    const tabAUrl = `http://127.0.0.1:${port}/?noautoboot=1&profile=peer-a&ephemeral=1&wisp=off&nostrRelays=${relayParam}&noice=1`;
    const tabBUrl = `http://127.0.0.1:${port}/?noautoboot=1&profile=peer-b&ephemeral=1&wisp=off&nostrRelays=${relayParam}&noice=1`;
    console.log(`==> Opening Tab A at ${tabAUrl}...`);
    tabA = await openTab(cdpPort, tabAUrl);
    attachWatchers(tabA.cdp, 'TabA');

    const initA = await waitForDemoReady(tabA.cdp);
    const initBridgeA = await tabA.cdp.eval(`window.afterTalkDemo.getP2PSnapshot()`);
    console.log('==> Tab A booted (zero clicks):', JSON.stringify({
      nodeAddress: initA.nodeAddress,
      mac: initA.mac,
      serverRunning: initA.serverRunning,
      dsiTCPRunning: initA.dsiTCPRunning,
      p2pRunning: initA.p2pRunning,
      p2pBridgeRunning: initBridgeA?.running,
      sharedVolumes: initA.sharedVolumes,
    }));
    if (!initA.p2pRunning || !initBridgeA?.running) {
      throw new Error(`Expected P2P enabled by default on Tab A boot (p2pRunning=${initA.p2pRunning}, bridge=${initBridgeA?.running})`);
    }
    const defaultVolA = (initA.sharedVolumes || []).find((v) => v.name === 'AfterTalk Shared');
    if (!defaultVolA || defaultVolA.p2pAudience !== 'public_ro') {
      throw new Error(`Expected AfterTalk Shared default p2pAudience === 'public_ro', got ${JSON.stringify(defaultVolA)}`);
    }

    // 1. Verify Virtual TCP/IP Router (`10.0.2.1`) + live AFP over TCP/IP DSI :548 GetStatus!
    const dsiReply = await tabA.cdp.eval(`(async () => {
      const vnet = window.afterTalkDemo.vnet;
      const snap = vnet.snapshot();
      if (snap.gatewayIp !== '10.0.2.1') throw new Error('Bad gatewayIp: ' + snap.gatewayIp);
      if (!snap.tcpListeners.some((l) => l.port === 548)) throw new Error('Missing DSI TCP listener on :548');

      // Send real 16-byte DSI GetStatus packet over virtual TCP to aftertalk.internal:548
      const dsiReq = new Uint8Array([
        0x00, 0x03, // flags=Request, cmd=DSIGetStatus (3)
        0x00, 0x01, // requestID=1
        0x00, 0x00, 0x00, 0x00, // error/offset
        0x00, 0x00, 0x00, 0x00, // length=0
        0x00, 0x00, 0x00, 0x00, // reserved
      ]);
      const respBytes = await new Promise((resolve, reject) => {
        const chunks = [];
        const timer = setTimeout(() => reject(new Error('DSI GetStatus timeout')), 5000);
        const cid = vnet.connectTcp('aftertalk.internal', 548, {
          onConnect: (ok) => {
            if (!ok) { clearTimeout(timer); reject(new Error('DSI connect failed')); return; }
            vnet.sendTcp(cid, dsiReq);
          },
          onData: (b) => {
            chunks.push(b);
            const total = chunks.reduce((s, c) => s + c.byteLength, 0);
            if (total >= 26) {
              clearTimeout(timer);
              const merged = new Uint8Array(total);
              let o = 0;
              for (const c of chunks) { merged.set(c, o); o += c.byteLength; }
              vnet.closeTcp(cid);
              resolve(merged);
            }
          },
          onClose: () => {},
        });
      });
      const text = new TextDecoder('latin1').decode(respBytes.subarray(16));
      return {
        flags: respBytes[0],
        cmd: respBytes[1],
        totalLen: respBytes.byteLength,
        containsAfterTalk: text.includes('AfterTalk'),
        containsAFP: text.includes('AFP'),
      };
    })()`);
    console.log('==> Live AFP over TCP/IP (DSI 10.0.2.1:548) GetStatus:', JSON.stringify(dsiReply));
    if (dsiReply.flags !== 1 || dsiReply.cmd !== 3 || !dsiReply.containsAfterTalk) {
      throw new Error(`Invalid DSI GetStatus reply: ${JSON.stringify(dsiReply)}`);
    }

    // 2. Start Retro HTTP Proxy (`10.0.2.1:8080`) via WASI service action & issue live virtual TCP HTTP GET!
    await tabA.cdp.eval(`window.afterTalkDemo.serviceAction('retro-proxy', true, 2)`);
    await waitFrames(tabA.cdp, 25);

    const httpResult = await tabA.cdp.eval(`(async () => {
      const vnet = window.afterTalkDemo.vnet;
      const st = window.afterTalkDemo.getAfterTalkStatus();
      if (!st.retroProxyRunning) throw new Error('Retro HTTP Proxy not running: ' + st.retroProxyError);
      if (st.retroProxyError) throw new Error('Retro Proxy error: ' + st.retroProxyError);

      const enc = new TextEncoder();
      const dec = new TextDecoder();
      const body = await new Promise((resolve, reject) => {
        const chunks = [];
        const timer = setTimeout(() => reject(new Error('HTTP Proxy timeout')), 5000);
        const cid = vnet.connectTcp('10.0.2.1', st.retroProxyPort, {
          onConnect: (ok) => {
            if (!ok) { clearTimeout(timer); reject(new Error('HTTP connect failed')); return; }
            vnet.sendTcp(cid, enc.encode('GET http://aftertalk.internal/ HTTP/1.0\\r\\nHost: aftertalk.internal\\r\\n\\r\\n'));
          },
          onData: (b) => chunks.push(dec.decode(b)),
          onClose: () => {
            clearTimeout(timer);
            resolve(chunks.join(''));
          },
        });
      });
      // Give WASI one frame to flush logBuffer into RetroProxyService
      await new Promise((r) => setTimeout(r, 150));
      const after = window.afterTalkDemo.getAfterTalkStatus();
      return {
        port: st.retroProxyPort,
        statusLine: body.split('\\r\\n')[0],
        hasGatewayTitle: body.includes('AfterTalk In-Browser Virtual TCP/IP Gateway'),
        requestsAfter: after.retroProxyRequests,
      };
    })()`);
    console.log('==> Live Retro HTTP Proxy (10.0.2.1:8080):', JSON.stringify(httpResult));
    if (!httpResult.statusLine.includes('200 OK') || !httpResult.hasGatewayTitle || httpResult.requestsAfter < 1) {
      throw new Error(`Retro HTTP Proxy verification failed: ${JSON.stringify(httpResult)}`);
    }

    // 3. Start MacIP Gateway (`10.0.2.1`) & verify live MacIP status + raw IPv4 routing!
    await tabA.cdp.eval(`window.afterTalkDemo.serviceAction('macip', true, 0)`);
    await waitFrames(tabA.cdp, 25);
    const macipStatus = await tabA.cdp.eval(`(async () => {
      const st = window.afterTalkDemo.getAfterTalkStatus();
      if (!st.macIPRunning) throw new Error('MacIP Gateway not running: ' + st.macIPError);
      if (st.macIPError) throw new Error('MacIP Gateway error: ' + st.macIPError);
      // Verify raw IPv4 packet injection for a MacIP host 10.0.2.201 pings 10.0.2.1
      const vnet = window.afterTalkDemo.vnet;
      const { encodeIpv4Packet, parseIpv4Packet, parseIpv4, IPV4_PROTO_ICMP, ICMP_ECHO_REQUEST, ICMP_ECHO_REPLY } = await import('./vnet/codecs.mjs');
      const replies = [];
      vnet.registerMacIPHost('10.0.2.201', (raw) => replies.push(parseIpv4Packet(raw)));
      vnet.injectRawIPv4(encodeIpv4Packet({
        ipv4: { proto: IPV4_PROTO_ICMP, src: parseIpv4('10.0.2.201'), dest: parseIpv4('10.0.2.1') },
        icmp: { type: ICMP_ECHO_REQUEST, code: 0, data: new Uint8Array([0xde, 0xad, 0xbe, 0xef]) },
      }));
      vnet.unregisterMacIPHost('10.0.2.201');
      return {
        macIPRunning: st.macIPRunning,
        macIPGatewayIP: st.macIPGatewayIP,
        icmpReplyReceived: replies.length === 1 && replies[0].icmp?.type === ICMP_ECHO_REPLY,
      };
    })()`);
    console.log('==> Live MacIP Gateway (10.0.2.1):', JSON.stringify(macipStatus));
    if (!macipStatus.macIPRunning || !macipStatus.icmpReplyReceived) {
      throw new Error(`MacIP verification failed: ${JSON.stringify(macipStatus)}`);
    }

    // 3b. Verify `?wisp=off` keeps Wisp disabled while default boot config enables Mercury,
    //     and when enabled (using a deterministic in-memory mock Wisp socket with zero external
    //     internet access) routes real outbound TCP from AfterTalk's WASI Retro HTTP Proxy cleanly!
    const wispCheck = await tabA.cdp.eval(`(async () => {
      const defStatus = window.afterTalkDemo.wisp.status();
      if (defStatus.enabled !== false) throw new Error('Expected ?wisp=off to keep Wisp disabled');

      const { parseWispFrame, encodeData, encodeClose, resolveWispBootConfig, WISP_TYPE, WISP_CLOSE } = await import('./vnet/wisp.mjs');
      const bootDefault = resolveWispBootConfig('');
      const bootOptOut = resolveWispBootConfig('?wisp=off');
      const bootNoWisp = resolveWispBootConfig('?nowisp=1');
      if (!bootDefault.enabled || bootDefault.url !== 'mercury') throw new Error('Expected default Wisp boot config to enable mercury');
      if (bootOptOut.enabled || bootNoWisp.enabled) throw new Error('Expected ?wisp=off and ?nowisp=1 to disable Wisp');
      const enc = new TextEncoder();
      const dec = new TextDecoder();
      let mockSock = null;
      const streams = new Map();

      window.afterTalkDemo.wisp.enable({
        url: 'wss://local-mock-wisp.test/',
        wispVersion: 1,
        reconnectMs: 0,
        connect: () => {
          mockSock = {
            binaryType: 'arraybuffer',
            onopen: null, onmessage: null, onclose: null, onerror: null,
            send(bytes) {
              const f = parseWispFrame(new Uint8Array(bytes));
              if (!f) return;
              if (f.type === WISP_TYPE.CONNECT) {
                streams.set(f.streamId, { host: f.host, port: f.port });
              } else if (f.type === WISP_TYPE.DATA) {
                const meta = streams.get(f.streamId);
                if (meta) {
                  const html = '<html><body><h1>Wisp Retro Page from ' + meta.host + '</h1><script>alert(1)</script></body></html>';
                  const resp = 'HTTP/1.0 200 OK\\r\\nContent-Type: text/html\\r\\nContent-Length: ' + html.length + '\\r\\n\\r\\n' + html;
                  const out = encodeData(f.streamId, enc.encode(resp));
                  mockSock.onmessage?.({ data: out.buffer });
                  const fin = encodeClose(f.streamId, WISP_CLOSE.VOLUNTARY);
                  mockSock.onmessage?.({ data: fin.buffer });
                }
              }
            },
            close() { this.onclose?.(); },
          };
          queueMicrotask(() => mockSock.onopen?.());
          return mockSock;
        },
      });
      await new Promise((r) => setTimeout(r, 40));
      const enabledStatus = window.afterTalkDemo.wisp.status();

      // Connect through WASI Retro HTTP Proxy (10.0.2.1:8080) to an external .invalid domain
      // so browser fetch() fails immediately and falls back to Wisp raw TCP!
      const vnet = window.afterTalkDemo.vnet;
      const proxyResp = await new Promise((resolve, reject) => {
        const chunks = [];
        const timer = setTimeout(() => reject(new Error('Wisp RetroProxy timeout')), 5000);
        const cid = vnet.connectTcp('10.0.2.1', 8080, {
          onConnect: (ok) => {
            if (!ok) { clearTimeout(timer); reject(new Error('Proxy connect failed')); return; }
            vnet.sendTcp(cid, enc.encode('GET http://wisp-demo.invalid/hello HTTP/1.0\\r\\nHost: wisp-demo.invalid\\r\\n\\r\\n'));
          },
          onData: (b) => chunks.push(dec.decode(b)),
          onClose: () => { clearTimeout(timer); resolve(chunks.join('')); },
        });
      });

      window.afterTalkDemo.wisp.disable();
      return {
        defaultEnabled: defStatus.enabled,
        wispConnected: enabledStatus.connected,
        statusLine: proxyResp.split('\\r\\n')[0],
        containsWispBody: proxyResp.includes('Wisp Retro Page from wisp-demo.invalid'),
        disabledAfter: window.afterTalkDemo.wisp.status().enabled === false,
      };
    })()`);
    console.log('==> Live Wisp v1/v2 Outbound Uplink (self-contained mock):', JSON.stringify(wispCheck));
    if (wispCheck.defaultEnabled !== false || !wispCheck.wispConnected || !wispCheck.containsWispBody || !wispCheck.disabledAfter) {
      throw new Error(`Wisp uplink verification failed: ${JSON.stringify(wispCheck)}`);
    }

    // 3c. Start Network Time Server with SNTP enabled (`UDP :123`) & verify live RFC 4330 SNTP sync!
    await tabA.cdp.eval(`window.afterTalkDemo.serviceAction('time-sntp', true, 1)`);
    await waitFrames(tabA.cdp, 25);
    const sntpCheck = await tabA.cdp.eval(`(async () => {
      const vnet = window.afterTalkDemo.vnet;
      const before = window.afterTalkDemo.getAfterTalkStatus()?.timeServer;
      if (!before?.isRunning || !before?.sntpRunning || before?.sntpBoundPort !== 123) {
        throw new Error('SNTP server not running on UDP :123: ' + JSON.stringify(before));
      }
      // Send a 48-byte RFC 4330 SNTPv4 client mode request (LI=0, VN=4, Mode=3 -> 0x23)
      const req = new Uint8Array(48);
      req[0] = 0x23;
      const replyBytes = await new Promise((resolve, reject) => {
        const timer = setTimeout(() => reject(new Error('SNTP UDP :123 reply timeout')), 5000);
        const sid = vnet.openUdp({
          port: 0,
          onDatagram: (dg) => {
            clearTimeout(timer);
            vnet.closeUdp(sid);
            resolve(dg.data);
          },
        });
        vnet.sendUdp(sid, '10.0.2.1', 123, req);
      });
      await new Promise((r) => setTimeout(r, 150));
      const after = window.afterTalkDemo.getAfterTalkStatus()?.timeServer;
      const mode = replyBytes[0] & 0x07;
      const stratum = replyBytes[1];
      return {
        sntpBoundPort: after?.sntpBoundPort,
        replyLen: replyBytes.byteLength,
        mode,
        stratum,
        sntpRequests: after?.sntpRequests ?? 0,
      };
    })()`);
    console.log('==> Live SNTP Time Server (UDP 10.0.2.1:123):', JSON.stringify(sntpCheck));
    if (sntpCheck.replyLen !== 48 || sntpCheck.mode !== 4 || sntpCheck.stratum < 1 || sntpCheck.sntpRequests < 1) {
      throw new Error(`SNTP verification failed: ${JSON.stringify(sntpCheck)}`);
    }

    // 3d. Restart Virtual Printers with RFC 1179 LPR TCP (`10.0.2.1:515`) & submit a real LPR PostScript job!
    await tabA.cdp.eval(`window.afterTalkDemo.serviceAction('printing-lpr', false, 0)`);
    await waitFrames(tabA.cdp, 20);
    await sleep(150);
    await tabA.cdp.eval(`window.afterTalkDemo.serviceAction('printing-lpr', true, 1)`);
    await waitFrames(tabA.cdp, 30);
    const lprCheck = await tabA.cdp.eval(`(async () => {
      const vnet = window.afterTalkDemo.vnet;
      const st = window.afterTalkDemo.getAfterTalkStatus()?.printServer;
      if (!st?.isRunning || st?.boundLPRPort !== 515) {
        throw new Error('LPR server not running on TCP :515: ' + JSON.stringify(st));
      }
      const enc = new TextEncoder();
      const psBody = '%!PS-Adobe-3.0\\n%%Title: Virtual LPR Test\\n%%Pages: 1\\n/Helvetica findfont 18 scalefont setfont\\n72 720 moveto (AfterTalk Virtual LPR :515) show\\nshowpage\\n%%EOF\\n';
      const cfBody = 'H10.0.2.100\\nPmacuser\\nJVirtual LPR Test\\nfdfA001mac9\\nUdfA001mac9\\nNVirtual LPR Test.ps\\n';
      const cfBytes = enc.encode(cfBody);
      const psBytes = enc.encode(psBody);

      const ackCount = await new Promise((resolve, reject) => {
        const timer = setTimeout(() => reject(new Error('LPR TCP :515 transaction timeout')), 8000);
        let stage = 0;
        let acks = 0;
        const cid = vnet.connectTcp('10.0.2.1', 515, {
          onConnect: (ok) => {
            if (!ok) { clearTimeout(timer); reject(new Error('LPR connect failed')); return; }
            vnet.sendTcp(cid, enc.encode('\\x02lp\\n'));
          },
          onData: (chunk) => {
            for (const b of chunk) {
              if (b !== 0) {
                clearTimeout(timer);
                reject(new Error('LPR NAK received: ' + b));
                return;
              }
              acks++;
              stage++;
              if (stage === 1) {
                vnet.sendTcp(cid, enc.encode('\\x02' + cfBytes.byteLength + ' cfA001mac9\\n'));
              } else if (stage === 2) {
                const payload = new Uint8Array(cfBytes.byteLength + 1);
                payload.set(cfBytes, 0);
                payload[cfBytes.byteLength] = 0;
                vnet.sendTcp(cid, payload);
              } else if (stage === 3) {
                vnet.sendTcp(cid, enc.encode('\\x03' + psBytes.byteLength + ' dfA001mac9\\n'));
              } else if (stage === 4) {
                const payload = new Uint8Array(psBytes.byteLength + 1);
                payload.set(psBytes, 0);
                payload[psBytes.byteLength] = 0;
                vnet.sendTcp(cid, payload);
              } else if (stage === 5) {
                vnet.closeTcp(cid);
                clearTimeout(timer);
                resolve(acks);
              }
            }
          },
          onClose: () => {},
        });
      });

      // Wait briefly for the LPR job to appear in PrintSharingService & Ghostscript queue
      const deadline = Date.now() + 8000;
      let matchedJob = null;
      while (Date.now() < deadline) {
        const ps = window.afterTalkDemo.getAfterTalkStatus()?.printServer;
        matchedJob = (ps?.jobs || []).find((j) => j.title === 'Virtual LPR Test');
        if (matchedJob) break;
        await new Promise((r) => setTimeout(r, 150));
      }
      return {
        boundLPRAddress: st.boundLPRAddress,
        ackCount,
        jobReceived: Boolean(matchedJob),
        jobTitle: matchedJob?.title || null,
        jobFormat: matchedJob?.format || null,
      };
    })()`);
    console.log('==> Live RFC 1179 LPR Print Server (TCP 10.0.2.1:515):', JSON.stringify(lprCheck));
    if (lprCheck.ackCount !== 5 || !lprCheck.jobReceived) {
      throw new Error(`LPR verification failed: ${JSON.stringify(lprCheck)}`);
    }

    // 3e. Start Dial-In Server in Virtual TCP mode (`10.0.2.1:2323`) & verify Hayes AT -> OK over TCP!
    await tabA.cdp.eval(`window.afterTalkDemo.serviceAction('arap-tcp', true, 1)`);
    await waitFrames(tabA.cdp, 30);
    const arapCheck = await tabA.cdp.eval(`(async () => {
      const vnet = window.afterTalkDemo.vnet;
      const ws = window.afterTalkDemo.getAfterTalkStatus()?.webSerial;
      if (!ws?.arapServerRunning || ws?.arapTCPBoundPort !== 2323) {
        throw new Error('ARAP TCP server not running on :2323: ' + JSON.stringify(ws));
      }
      const enc = new TextEncoder();
      const dec = new TextDecoder();
      const replyText = await new Promise((resolve, reject) => {
        let collected = '';
        const timer = setTimeout(() => reject(new Error('ARAP TCP :2323 AT timeout (got=' + JSON.stringify(collected) + ')')), 5000);
        const cid = vnet.connectTcp('10.0.2.1', 2323, {
          onConnect: (ok) => {
            if (!ok) { clearTimeout(timer); reject(new Error('ARAP TCP connect failed')); return; }
            vnet.sendTcp(cid, enc.encode('AT\\r'));
          },
          onData: (chunk) => {
            collected += dec.decode(chunk);
            if (collected.includes('OK')) {
              clearTimeout(timer);
              vnet.closeTcp(cid);
              resolve(collected);
            }
          },
          onClose: () => {},
        });
      });
      return {
        arapServerRunning: ws.arapServerRunning,
        arapTCPBoundAddress: ws.arapTCPBoundAddress,
        arapTCPBoundPort: ws.arapTCPBoundPort,
        modemOK: replyText.includes('OK'),
      };
    })()`);
    console.log('==> Live ARAP Dial-In TCP Server (10.0.2.1:2323):', JSON.stringify(arapCheck));
    if (!arapCheck.arapServerRunning || arapCheck.arapTCPBoundPort !== 2323 || !arapCheck.modemOK) {
      throw new Error(`ARAP TCP verification failed: ${JSON.stringify(arapCheck)}`);
    }

    // 4. Open Tab B in same browser context with ZERO clicks and verify both tabs
    //    automatically discover and peer over BroadcastChannel + live RTCPeerConnection SDP!
    console.log(`==> Opening Tab B at ${tabBUrl} for ZERO-CLICK auto multi-tab BroadcastChannel + WebRTC peering...`);
    tabB = await openTab(cdpPort, tabBUrl);
    attachWatchers(tabB.cdp, 'TabB');
    const initB = await waitForDemoReady(tabB.cdp);
    console.log('==> Tab B booted (zero clicks):', JSON.stringify({
      nodeAddress: initB.nodeAddress,
      mac: initB.mac,
      p2pRunning: initB.p2pRunning,
    }));
    if (!initB.p2pRunning) {
      throw new Error('Expected P2P enabled by default on Tab B boot');
    }
    if (initA.mac === initB.mac) {
      throw new Error(`Expected distinct per-tab virtual MACs to avoid L2 switch collisions, both got ${initA.mac}`);
    }

    // Wait up to 8s for both tabs to auto-peer over BroadcastChannel with ZERO clicks!
    let peerCheck = null;
    const peerDeadline = Date.now() + 8000;
    await tabA.cdp.send('Page.bringToFront');
    while (Date.now() < peerDeadline) {
      await waitFrames(tabA.cdp, 6);
      await sleep(150);
      peerCheck = await tabA.cdp.eval(`({
        status: window.afterTalkDemo.getAfterTalkStatus(),
        p2p: window.afterTalkDemo.getP2PSnapshot(),
      })`);
      if (peerCheck.status.p2pRunning && peerCheck.p2p.peers.length >= 1 && peerCheck.status.p2pPeerCount >= 1) {
        break;
      }
      await sleep(200);
    }
    console.log('==> ZERO-CLICK Multi-Tab P2P Peering (Tab A <-> Tab B):', JSON.stringify({
      p2pRunning: peerCheck.status.p2pRunning,
      p2pPeerCount: peerCheck.status.p2pPeerCount,
      p2pRelayCount: peerCheck.status.p2pRelayCount,
      bridgePeers: peerCheck.p2p.peers.length,
      bridgeStats: peerCheck.p2p.stats,
    }));
    if (!peerCheck.status.p2pRunning || peerCheck.p2p.peers.length < 1 || peerCheck.status.p2pPeerCount < 1) {
      throw new Error(`Zero-click multi-tab BroadcastChannel peering failed: ${JSON.stringify(peerCheck)}`);
    }

    // 4b. Verify explicit Stop disables P2P cleanly and re-starting re-peers cleanly!
    await tabA.cdp.eval(`window.afterTalkDemo.serviceAction('p2p', false, 0)`);
    await waitFrames(tabA.cdp, 15);
    await sleep(150);
    const stoppedCheck = await tabA.cdp.eval(`({
      status: window.afterTalkDemo.getAfterTalkStatus(),
      p2p: window.afterTalkDemo.getP2PSnapshot(),
    })`);
    console.log('==> Explicit Stop P2P check:', JSON.stringify({
      p2pRunning: stoppedCheck.status.p2pRunning,
      bridgeRunning: stoppedCheck.p2p.running,
      peers: stoppedCheck.p2p.peers.length,
    }));
    if (stoppedCheck.status.p2pRunning || stoppedCheck.p2p.running) {
      throw new Error(`Expected explicit Stop to halt P2P cleanly: ${JSON.stringify(stoppedCheck)}`);
    }

    // Re-start P2P on Tab A and confirm immediate re-peering with Tab B
    await tabA.cdp.eval(`window.afterTalkDemo.serviceAction('p2p', true, 2)`);
    const rePeerDeadline = Date.now() + 6000;
    let rePeerCheck = null;
    while (Date.now() < rePeerDeadline) {
      await waitFrames(tabA.cdp, 6);
      await sleep(150);
      rePeerCheck = await tabA.cdp.eval(`({
        status: window.afterTalkDemo.getAfterTalkStatus(),
        p2p: window.afterTalkDemo.getP2PSnapshot(),
      })`);
      if (rePeerCheck.status.p2pRunning && rePeerCheck.p2p.peers.length >= 1 && rePeerCheck.status.p2pPeerCount >= 1) {
        break;
      }
    }
    if (!rePeerCheck?.status?.p2pRunning || (rePeerCheck?.p2p?.peers?.length || 0) < 1 || (rePeerCheck?.status?.p2pPeerCount || 0) < 1) {
      throw new Error(`Re-peering after explicit Stop/Start failed: ${JSON.stringify(rePeerCheck)}`);
    }

    // 4c. Verify `?nop2p=1` opt-out URL parameter keeps P2P stopped at boot!
    const noP2PUrl = `http://127.0.0.1:${port}/?noautoboot=1&nop2p=1&nonostr=1&profile=peer-nop2p&ephemeral=1&wisp=off`;
    const tabNoP2P = await openTab(cdpPort, noP2PUrl);
    attachWatchers(tabNoP2P.cdp, 'TabNoP2P');
    try {
      const noP2PInit = await waitForDemoReady(tabNoP2P.cdp);
      await waitFrames(tabNoP2P.cdp, 12);
      const noP2PBridge = await tabNoP2P.cdp.eval(`window.afterTalkDemo.getP2PSnapshot()`);
      console.log('==> ?nop2p=1 opt-out check:', JSON.stringify({
        p2pRunning: noP2PInit.p2pRunning,
        bridgeRunning: noP2PBridge?.running,
      }));
      if (noP2PInit.p2pRunning || noP2PBridge?.running) {
        throw new Error(`Expected ?nop2p=1 to keep P2P off on boot (p2pRunning=${noP2PInit.p2pRunning}, bridge=${noP2PBridge?.running})`);
      }
    } finally {
      tabNoP2P.cdp.close();
      await fetch(`http://127.0.0.1:${cdpPort}/json/close/${tabNoP2P.targetId}`, { method: 'GET' }).catch(() => {});
    }
    await tabA.cdp.send('Page.bringToFront');

    // Verify Browser <-> Browser Nostr Directory discovery & automatic WebRTC peering (Wisp OFF)!
    const nostrDirCheck = await tabA.cdp.eval(`(async () => {
      const deadline = Date.now() + 8000;
      let st = null;
      while (Date.now() < deadline) {
        st = window.afterTalkDemo.getAfterTalkStatus();
        if (st.p2pRelayCount >= 1 && st.p2pDirectoryPeerCount >= 1) break;
        await new Promise((r) => setTimeout(r, 150));
      }
      return {
        wispEnabled: window.afterTalkDemo.wisp.status().enabled,
        p2pRelayCount: st?.p2pRelayCount ?? 0,
        p2pDirectoryPeerCount: st?.p2pDirectoryPeerCount ?? 0,
        p2pFingerprint: st?.p2pFingerprint ?? '',
        p2pPeerCode: st?.p2pPeerCode ?? '',
      };
    })()`);
    console.log('==> Live Browser <-> Browser Nostr Directory (Wisp OFF):', JSON.stringify(nostrDirCheck));
    if (nostrDirCheck.wispEnabled !== false || nostrDirCheck.p2pRelayCount < 1 || nostrDirCheck.p2pDirectoryPeerCount < 1 || !nostrDirCheck.p2pPeerCode.startsWith('aft1')) {
      throw new Error(`Browser <-> Browser Nostr Directory check failed: ${JSON.stringify(nostrDirCheck)}`);
    }

    // Verify real browser WebRTC SDP offer -> answer round-trip between Tab A and Tab B!
    const offerCode = await tabA.cdp.eval(`window.afterTalkDemo.p2p.createWebRTCOffer(1500)`);
    const answerRes = await tabB.cdp.eval(`window.afterTalkDemo.p2p.acceptWebRTCSignal(${JSON.stringify(offerCode)}, 1500)`);
    const doneRes = await tabA.cdp.eval(`window.afterTalkDemo.p2p.acceptWebRTCSignal(${JSON.stringify(answerRes.answerCode)}, 1500)`);
    console.log('==> Live Chromium WebRTC SDP Offer/Answer:', JSON.stringify({
      offerLen: offerCode.length,
      answerKind: answerRes.kind,
      answerLen: answerRes.answerCode?.length || 0,
      doneKind: doneRes.kind,
    }));
    if (!offerCode.startsWith('aftertalk-offer:') || answerRes.kind !== 'answer' || doneRes.kind !== 'connected') {
      throw new Error('WebRTC SDP offer/answer round-trip failed');
    }

    // 5. Capture Light & Dark Retina screenshots of AfterTalk running the new virtual TCP/IP & P2P services!
    const setColorScheme = async (scheme) => {
      await tabA.cdp.send('Emulation.setEmulatedMedia', {
        features: [{ name: 'prefers-color-scheme', value: scheme }],
      });
      await waitFrames(tabA.cdp, 18);
    };

    // Shot 1: Retro Proxy Activity showing live `GET http://aftertalk.internal/ 200 OK` (Light & Dark)
    await tabA.cdp.eval(`window.afterTalkDemo.serviceAction('retro-proxy', true, 2)`);
    await setColorScheme('light');
    await tabA.cdp.screenshot(path.join(shotsDir, 'vnet-proxy-activity-light.png'));
    await setColorScheme('dark');
    await tabA.cdp.screenshot(path.join(shotsDir, 'vnet-proxy-activity-dark.png'));
    console.log('==> Captured vnet-proxy-activity-light.png & vnet-proxy-activity-dark.png');

    // Shot 2: Peers Activity showing live connected sibling browser tab peer (Light & Dark)
    await tabA.cdp.eval(`window.afterTalkDemo.serviceAction('p2p', true, 2)`);
    await setColorScheme('light');
    await tabA.cdp.screenshot(path.join(shotsDir, 'vnet-peers-activity-light.png'));
    await setColorScheme('dark');
    await tabA.cdp.screenshot(path.join(shotsDir, 'vnet-peers-activity-dark.png'));
    console.log('==> Captured vnet-peers-activity-light.png & vnet-peers-activity-dark.png');

    // Shot 3: Settings -> MacIP Gateway active on 10.0.2.1 (Light & Dark)
    await tabA.cdp.eval(`window.afterTalkDemo.serviceAction('macip', true, 1)`);
    await setColorScheme('light');
    await tabA.cdp.screenshot(path.join(shotsDir, 'vnet-macip-settings-light.png'));
    await setColorScheme('dark');
    await tabA.cdp.screenshot(path.join(shotsDir, 'vnet-macip-settings-dark.png'));
    console.log('==> Captured vnet-macip-settings-light.png & vnet-macip-settings-dark.png');

    // Shot 4: Settings -> Time with SNTP checkbox unlocked & live on UDP 123 (Light & Dark)
    await tabA.cdp.eval(`window.afterTalkDemo.serviceAction('time-sntp', true, 1)`);
    await setColorScheme('light');
    await tabA.cdp.screenshot(path.join(shotsDir, 'vnet-time-sntp-light.png'));
    await setColorScheme('dark');
    await tabA.cdp.screenshot(path.join(shotsDir, 'vnet-time-sntp-dark.png'));
    console.log('==> Captured vnet-time-sntp-light.png & vnet-time-sntp-dark.png');

    // Shot 5: Settings -> Printing with RFC 1179 LPR active on 10.0.2.1:515 (Light & Dark)
    await tabA.cdp.eval(`window.afterTalkDemo.serviceAction('printing-lpr', true, 1)`);
    await setColorScheme('light');
    await tabA.cdp.screenshot(path.join(shotsDir, 'vnet-printing-lpr-light.png'));
    await setColorScheme('dark');
    await tabA.cdp.screenshot(path.join(shotsDir, 'vnet-printing-lpr-dark.png'));
    console.log('==> Captured vnet-printing-lpr-light.png & vnet-printing-lpr-dark.png');

    // Shot 6: Settings -> Dial-In with ARAP TCP active on 10.0.2.1:2323 (Light & Dark)
    await tabA.cdp.eval(`window.afterTalkDemo.serviceAction('arap-tcp', true, 1)`);
    await setColorScheme('light');
    await tabA.cdp.screenshot(path.join(shotsDir, 'vnet-arap-tcp-light.png'));
    await setColorScheme('dark');
    await tabA.cdp.screenshot(path.join(shotsDir, 'vnet-arap-tcp-dark.png'));
    console.log('==> Captured vnet-arap-tcp-light.png & vnet-arap-tcp-dark.png');

    const finalStats = await tabA.cdp.eval(`({
      atStats: window.afterTalkDemo.getAfterTalkStats(),
      vnet: window.afterTalkDemo.getVNetSnapshot(),
      p2p: window.afterTalkDemo.getP2PSnapshot(),
    })`);
    console.log('==> Final VNet Snapshot:', JSON.stringify(finalStats.vnet.stats));

    const failures = [];
    if (consoleErrors.length > 0) failures.push(`Console errors: ${consoleErrors.join('; ')}`);
    if (pageExceptions.length > 0) failures.push(`Page exceptions: ${pageExceptions.join('; ')}`);
    if (failedRequests.length > 0) failures.push(`Failed network requests: ${failedRequests.join('; ')}`);
    if (finalStats.atStats?.glErrors !== 0) failures.push(`WebGL errors: ${finalStats.atStats?.glErrors}`);
    if (failures.length > 0) {
      throw new Error('VNet/P2P verification FAILED:\n - ' + failures.join('\n - '));
    }

    console.log('==> SUCCESS: Virtual TCP/IP stack, AFP/DSI :548, Retro HTTP Proxy :8080, MacIP Gateway, and Multi-Tab + WebRTC P2P verified in headless Chromium with 0 errors!');
  } finally {
    tabB?.cdp?.close();
    tabA?.cdp?.close();
    chrome.kill('SIGTERM');
    server.close();
    await nostrRelay.close().catch(() => {});
    try { fs.rmSync(userDataDir, { recursive: true, force: true }); } catch {}
  }
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
