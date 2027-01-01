// wisp.test.mjs
// Pure headless Node unit tests for Wisp v1/v2 framing, handshake, flow control,
// UDP conntrack, URL validation, and `VirtualTCPIPRouter` outbound Wisp TCP/UDP
// + DNS + MacIP integration. Zero external network access!
//
// Run with:
//   node --test scripts/wasm/demo/vnet/wisp.test.mjs

import test from 'node:test';
import assert from 'node:assert/strict';
import { L2EthernetSwitch } from '../l2-switch.mjs';
import {
  ETHERTYPE_IPV4,
  IPV4_PROTO_TCP,
  IPV4_PROTO_UDP,
  encodeEthernetFrame,
  encodeIpv4Packet,
  formatIpv4,
  parseEthernet,
  parseIpv4,
  parseIpv4Packet,
  parseMac,
} from './codecs.mjs';
import { DNS_PORT, DNS_TYPE_A, encodeDnsQuery, parseDnsResponse } from './dns.mjs';
import { VirtualTCPIPRouter, getPrivateTargetRejectionMessage, isPrivateOrLocalIpv4 } from './router.mjs';
import {
  DEFAULT_WISP_PRESET,
  WISP_CLOSE,
  WISP_EXT,
  WISP_PRESETS,
  WISP_STREAM_TYPE,
  WISP_TYPE,
  WispClient,
  WispUdpConntrack,
  encodeClose,
  encodeConnect,
  encodeContinue,
  encodeData,
  encodeInfo,
  encodePasswordAuth,
  parseInfo,
  parseWispFrame,
  resolveWispBootConfig,
  validateWispUrl,
} from './wisp.mjs';

const enc = new TextEncoder();
const dec = new TextDecoder();

/** Deterministic injectable fake WispSocket for zero-network unit tests. */
function makeFakeSocket() {
  const sent = [];
  const sock = {
    binaryType: 'arraybuffer',
    closed: false,
    sent,
    onopen: null,
    onmessage: null,
    onclose: null,
    onerror: null,
    send(data) {
      sent.push(new Uint8Array(data));
    },
    close() {
      if (this.closed) return;
      this.closed = true;
      this.onclose?.();
    },
    emitOpen() {
      this.onopen?.();
    },
    emitFrame(bytes) {
      const copy = new Uint8Array(bytes);
      this.onmessage?.({ data: copy.buffer });
    },
  };
  return sock;
}

test('Wisp v1/v2 frame codecs round-trip CONNECT, DATA, CONTINUE, CLOSE, INFO, and PASSWORD auth', () => {
  // CONNECT TCP
  const connTcp = encodeConnect(7, WISP_STREAM_TYPE.TCP, 'info.cern.ch', 80);
  const pConn = parseWispFrame(connTcp);
  assert.equal(pConn.type, WISP_TYPE.CONNECT);
  assert.equal(pConn.streamId, 7);
  assert.equal(pConn.streamType, WISP_STREAM_TYPE.TCP);
  assert.equal(pConn.port, 80);
  assert.equal(pConn.host, 'info.cern.ch');

  // CONNECT UDP
  const connUdp = encodeConnect(9, WISP_STREAM_TYPE.UDP, '1.1.1.1', 53);
  const pUdp = parseWispFrame(connUdp);
  assert.equal(pUdp.streamType, WISP_STREAM_TYPE.UDP);
  assert.equal(pUdp.port, 53);
  assert.equal(pUdp.host, '1.1.1.1');

  // DATA
  const dataFrame = encodeData(7, enc.encode('HELLO'));
  const pData = parseWispFrame(dataFrame);
  assert.equal(pData.type, WISP_TYPE.DATA);
  assert.equal(pData.streamId, 7);
  assert.equal(dec.decode(pData.data), 'HELLO');

  // CONTINUE
  const contFrame = encodeContinue(7, 256);
  const pCont = parseWispFrame(contFrame);
  assert.equal(pCont.type, WISP_TYPE.CONTINUE);
  assert.equal(pCont.streamId, 7);
  assert.equal(pCont.bufferRemaining, 256);

  // CLOSE
  const closeFrame = encodeClose(7, WISP_CLOSE.VOLUNTARY);
  const pClose = parseWispFrame(closeFrame);
  assert.equal(pClose.type, WISP_TYPE.CLOSE);
  assert.equal(pClose.reason, WISP_CLOSE.VOLUNTARY);

  // v2 INFO / PROTOEXT + MOTD + PASSWORD auth
  const authPayload = encodePasswordAuth('eric', 's3cr3t');
  assert.equal(authPayload[0], 4);
  assert.equal(dec.decode(authPayload.subarray(1, 5)), 'eric');
  assert.equal(dec.decode(authPayload.subarray(5)), 's3cr3t');

  const infoFrame = encodeInfo(2, 0, [
    { id: WISP_EXT.UDP, payload: new Uint8Array(0) },
    { id: WISP_EXT.MOTD, payload: enc.encode('Welcome to Wisp v2') },
    { id: WISP_EXT.PASSWORD, payload: authPayload },
  ]);
  const parsed = parseInfo(infoFrame);
  assert.equal(parsed.major, 2);
  assert.equal(parsed.minor, 0);
  assert.equal(parsed.extensions.length, 3);
  assert.equal(parsed.extensions[0].id, WISP_EXT.UDP);
  assert.equal(dec.decode(parsed.extensions[1].payload), 'Welcome to Wisp v2');
  assert.equal(parsed.extensions[2].id, WISP_EXT.PASSWORD);
});

test('validateWispUrl accepts ws/wss/wisp/wisps/http/https/presets and rejects invalid URLs', () => {
  assert.deepEqual(validateWispUrl('mercury').url, 'wss://wisp.mercurywork.shop/');
  assert.deepEqual(validateWispUrl('anura').url, 'wss://anura.pro/');
  assert.equal(validateWispUrl('wss://relay.example.com/wisp/').url, 'wss://relay.example.com/wisp/');
  assert.equal(validateWispUrl('wisps://relay.example.com').url, 'wss://relay.example.com/');
  assert.equal(validateWispUrl('wisp://127.0.0.1:4000').url, 'ws://127.0.0.1:4000/');
  assert.equal(validateWispUrl('https://relay.example.com/').url, 'wss://relay.example.com/');
  assert.equal(validateWispUrl('ftp://relay.example.com/').ok, false);
  assert.equal(validateWispUrl('not a url').ok, false);
  assert.equal(validateWispUrl('').ok, false);
});

test('resolveWispBootConfig defaults to mercury and honors ?wisp=off, ?wisp=0, ?nowisp=1, and overrides', () => {
  assert.deepEqual(resolveWispBootConfig(''), {
    enabled: true,
    url: DEFAULT_WISP_PRESET,
    wispVersion: 1,
  });
  assert.deepEqual(resolveWispBootConfig('?noautoboot=1'), {
    enabled: true,
    url: 'mercury',
    wispVersion: 1,
  });
  assert.deepEqual(resolveWispBootConfig('?wisp=off'), {
    enabled: false,
    url: null,
    wispVersion: 1,
  });
  assert.deepEqual(resolveWispBootConfig('?wisp=0'), {
    enabled: false,
    url: null,
    wispVersion: 1,
  });
  assert.deepEqual(resolveWispBootConfig('?nowisp=1'), {
    enabled: false,
    url: null,
    wispVersion: 1,
  });
  assert.deepEqual(resolveWispBootConfig('?nowisp=1&wisp=mercury'), {
    enabled: false,
    url: null,
    wispVersion: 1,
  });
  assert.deepEqual(resolveWispBootConfig('?wisp=anura'), {
    enabled: true,
    url: 'anura',
    wispVersion: 1,
  });
  assert.deepEqual(resolveWispBootConfig('?wisp=wss://relay.example/wisp&wispVersion=2'), {
    enabled: true,
    url: 'wss://relay.example/wisp',
    wispVersion: 2,
  });
});

test('WispClient handles unreachable relays silently with unavailable state and recovers on reconnect', () => {
  // 1. Synchronous WebSocket constructor failure never throws
  const statesSync = [];
  const router = new VirtualTCPIPRouter();
  router.enableWisp({
    url: 'mercury',
    reconnectMs: 0,
    connect: () => { throw new Error('Network offline'); },
    onStateChange: (s) => statesSync.push(s),
  });
  const stSync = router.wispStatus();
  assert.equal(stSync.enabled, true);
  assert.equal(stSync.connected, false);
  assert.equal(stSync.state, 'unavailable');
  assert.equal(stSync.presetId, 'mercury');
  assert.equal(stSync.url, WISP_PRESETS.mercury.url);
  assert.ok(statesSync.includes('unavailable'));
  router.disableWisp();

  // 2. Socket closes before open -> unavailable, then reconnect succeeds -> connected
  const timers = [];
  const sockets = [];
  const states = [];
  router.enableWisp({
    url: 'mercury',
    reconnectMs: 1000,
    timers: {
      set: (fn, ms) => {
        timers.push({ fn, ms });
        return timers.length;
      },
      clear: () => {},
    },
    connect: () => {
      const s = makeFakeSocket();
      sockets.push(s);
      return s;
    },
    onStateChange: (s) => states.push(s),
  });
  assert.equal(router.wispStatus().state, 'connecting');
  sockets[0].close();
  assert.equal(router.wispStatus().state, 'unavailable');
  assert.equal(router.wispStatus().connected, false);
  assert.equal(timers.length, 1);

  // Trigger reconnect timer and open second socket
  timers[0].fn();
  assert.equal(sockets.length, 2);
  // Remains unavailable during background retry until handshake actually succeeds
  assert.equal(router.wispStatus().state, 'unavailable');
  sockets[1].emitOpen();
  assert.equal(router.wispStatus().state, 'connected');
  assert.equal(router.wispStatus().connected, true);
  assert.deepEqual(states, ['unavailable', 'connected']);
  router.destroy();
});

test('WispClient v2 handshake negotiates MOTD, UDP, PASSWORD auth, and falls back to v1 cleanly', () => {
  // 1. Full Wisp v2 handshake with MOTD + required password auth
  let seenSubprotocols = null;
  const sockV2 = makeFakeSocket();
  let readyState = false;
  const clientV2 = new WispClient({
    url: 'wss://relay.local/',
    wispVersion: 2,
    auth: { username: 'mac', password: 'pw' },
    connect: (_url, subprotocols) => {
      seenSubprotocols = subprotocols;
      return sockV2;
    },
    reconnectMs: 0,
    onReady: (r) => { readyState = r; },
  });

  assert.deepEqual(seenSubprotocols, ['wisp-v2']);
  // Open stream before handshake finishes -> queued in outbox
  const s = clientV2.open('tcp', 'example.com', 80);
  assert.equal(sockV2.sent.length, 0);

  sockV2.emitOpen();
  assert.equal(clientV2.connected, false); // still waiting for server INFO + CONTINUE

  // Server sends v2 INFO with MOTD + auth required
  sockV2.emitFrame(encodeInfo(2, 0, [
    { id: WISP_EXT.UDP, payload: new Uint8Array(0) },
    { id: WISP_EXT.MOTD, payload: enc.encode('AfterTalk Wisp') },
    { id: WISP_EXT.PASSWORD, payload: new Uint8Array([1]) },
  ]));

  // Client must immediately reply with client INFO containing UDP + PASSWORD
  assert.equal(sockV2.sent.length, 1);
  const clientInfo = parseInfo(sockV2.sent[0]);
  assert.equal(clientInfo.major, 2);
  assert.ok(clientInfo.extensions.some((e) => e.id === WISP_EXT.UDP));
  assert.ok(clientInfo.extensions.some((e) => e.id === WISP_EXT.PASSWORD));
  assert.equal(clientV2.serverMotd, 'AfterTalk Wisp');

  // Server accepts with stream-0 CONTINUE -> handshake finishes and queued CONNECT flushes!
  sockV2.emitFrame(encodeContinue(0, 64));
  assert.equal(clientV2.connected, true);
  assert.equal(readyState, true);
  assert.equal(clientV2.protocolVersion, 2);
  assert.equal(sockV2.sent.length, 2);
  assert.equal(parseWispFrame(sockV2.sent[1]).type, WISP_TYPE.CONNECT);
  s.close();
  clientV2.destroy();

  // 2. v2 requested against a v1 server (sends CONTINUE stream 0 first) -> graceful v1 fallback!
  const sockFallback = makeFakeSocket();
  const clientFallback = new WispClient({
    url: 'wss://v1-relay.local/',
    wispVersion: 2,
    connect: () => sockFallback,
    reconnectMs: 0,
  });
  sockFallback.emitOpen();
  sockFallback.emitFrame(encodeContinue(0, 128));
  assert.equal(clientFallback.connected, true);
  assert.equal(clientFallback.protocolVersion, 1);
  clientFallback.destroy();

  // 3. v2 server requires auth but client has no credentials -> closes cleanly
  const sockReject = makeFakeSocket();
  const clientNoAuth = new WispClient({
    url: 'wss://authed-relay.local/',
    wispVersion: 2,
    connect: () => sockReject,
    reconnectMs: 0,
  });
  sockReject.emitOpen();
  sockReject.emitFrame(encodeInfo(2, 0, [
    { id: WISP_EXT.PASSWORD, payload: new Uint8Array([1]) },
  ]));
  assert.equal(sockReject.closed, true);
  clientNoAuth.destroy();
});

test('WispClient enforces per-stream CONTINUE congestion window and flushes queued DATA', () => {
  const sock = makeFakeSocket();
  const client = new WispClient({
    url: 'wss://relay.local/',
    wispVersion: 1,
    initialBuffer: 2,
    connect: () => sock,
    reconnectMs: 0,
  });
  sock.emitOpen();

  const stream = client.open('tcp', '1.1.1.1', 80);
  // 1 CONNECT + 2 DATA fit in initial window of 2; 3rd DATA must wait for CONTINUE
  stream.send(enc.encode('pkt1'));
  stream.send(enc.encode('pkt2'));
  stream.send(enc.encode('pkt3'));

  assert.equal(sock.sent.length, 3); // CONNECT + pkt1 + pkt2
  assert.equal(dec.decode(parseWispFrame(sock.sent[2]).data), 'pkt2');

  // Server replenishes window with CONTINUE -> pkt3 flushes immediately
  sock.emitFrame(encodeContinue(stream.streamId, 2));
  assert.equal(sock.sent.length, 4);
  assert.equal(dec.decode(parseWispFrame(sock.sent[3]).data), 'pkt3');

  // Incoming DATA & CLOSE route back to stream callbacks
  const got = [];
  let closedReason = null;
  stream.onData = (d) => got.push(dec.decode(d));
  stream.onClose = (r) => { closedReason = r; };

  sock.emitFrame(encodeData(stream.streamId, enc.encode('reply')));
  sock.emitFrame(encodeClose(stream.streamId, WISP_CLOSE.VOLUNTARY));
  assert.deepEqual(got, ['reply']);
  assert.equal(closedReason, WISP_CLOSE.VOLUNTARY);
  client.destroy();
});

test('WispUdpConntrack reuses 4-tuple streams, delivers replies, and reaps idle flows', () => {
  let fakeNow = 1000;
  const opened = [];
  const replies = [];
  const conntrack = new WispUdpConntrack({
    now: () => fakeNow,
    idleMs: 5000,
    openUdpStream: (host, port) => {
      const rec = { host, port, sent: [], closed: false, onData: null, onClose: null };
      rec.send = (d) => rec.sent.push(d);
      rec.close = () => { rec.closed = true; };
      opened.push(rec);
      return rec;
    },
    deliverReply: (flow, data) => replies.push({ flow, text: dec.decode(data) }),
  });

  conntrack.handle({ srcIp: '10.0.2.100', srcPort: 5000, dstIp: '1.1.1.1', dstPort: 53, data: enc.encode('q1') });
  conntrack.handle({ srcIp: '10.0.2.100', srcPort: 5000, dstIp: '1.1.1.1', dstPort: 53, data: enc.encode('q2') });
  assert.equal(opened.length, 1); // same 4-tuple reused
  assert.equal(opened[0].sent.length, 2);

  opened[0].onData(enc.encode('a1'));
  assert.equal(replies.length, 1);
  assert.equal(replies[0].text, 'a1');

  fakeNow = 7000; // past idleMs (5000)
  conntrack.reap();
  assert.equal(opened[0].closed, true);
  assert.equal(conntrack.size, 0);
});

test('VirtualTCPIPRouter routes off-LAN guest TCP/UDP, MacIP, DNS, and host connectTcp through Wisp', async () => {
  const sw = new L2EthernetSwitch();
  const router = new VirtualTCPIPRouter();
  router.attachToSwitch(sw);
  const guestMac = parseMac('b2:22:33:44:55:66');
  const guestIp = parseIpv4('10.0.2.100');
  const extIp = parseIpv4('93.184.216.34');
  const guestRx = [];
  sw.attach('guest', (f) => guestRx.push(parseEthernet(f)));

  // Fake Wisp server handling CONNECT & echoing TCP/UDP payloads + DNS A answer
  const sock = makeFakeSocket();
  const wispStreams = new Map();
  const origSend = sock.send.bind(sock);
  sock.send = (bytes) => {
    origSend(bytes);
    const f = parseWispFrame(bytes);
    if (f.type === WISP_TYPE.CONNECT) {
      wispStreams.set(f.streamId, { host: f.host, port: f.port, streamType: f.streamType });
    } else if (f.type === WISP_TYPE.DATA) {
      const meta = wispStreams.get(f.streamId);
      if (!meta) return;
      if (meta.streamType === WISP_STREAM_TYPE.UDP && meta.port === 53) {
        // Return fake DNS A record (93.184.216.34) for forwarded external query
        const q = f.data;
        const resp = new Uint8Array(q.byteLength + 16);
        resp.set(q, 0);
        resp[2] = 0x81; resp[3] = 0x80; // QR=1, NOERROR
        resp[6] = 0x00; resp[7] = 0x01; // ANCOUNT=1
        const o = q.byteLength;
        resp.set([0xc0, 0x0c, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00, 0x3c, 0x00, 0x04, 93, 184, 216, 34], o);
        sock.emitFrame(encodeData(f.streamId, resp));
      } else {
        sock.emitFrame(encodeData(f.streamId, enc.encode(`WISP(${meta.host}:${meta.port}):${dec.decode(f.data)}`)));
      }
    }
  };

  router.enableWisp({
    url: 'wss://mock-wisp.local/',
    wispVersion: 1,
    connect: () => sock,
    reconnectMs: 0,
  });
  sock.emitOpen();
  assert.equal(router.wispStatus().connected, true);

  // 1. Off-LAN Ethernet guest TCP -> 93.184.216.34:80 through Wisp
  sw.send('guest', encodeEthernetFrame({
    eth: { dest: router.gatewayMac, src: guestMac, ethertype: ETHERTYPE_IPV4 },
    ipv4: { proto: IPV4_PROTO_TCP, src: guestIp, dest: extIp },
    tcp: { sport: 45000, dport: 80, seq: 1000, ackn: 0, winsize: 32768, syn: true },
  }));
  const synAck = guestRx[guestRx.length - 1];
  assert.equal(synAck.tcp.syn, true);
  assert.equal(synAck.tcp.ack, true);
  assert.equal(formatIpv4(synAck.ipv4.src), '93.184.216.34');

  sw.send('guest', encodeEthernetFrame({
    eth: { dest: router.gatewayMac, src: guestMac, ethertype: ETHERTYPE_IPV4 },
    ipv4: { proto: IPV4_PROTO_TCP, src: guestIp, dest: extIp },
    tcp: { sport: 45000, dport: 80, seq: 1001, ackn: (synAck.tcp.seq + 1) >>> 0, winsize: 32768, ack: true, psh: true },
    tcpData: enc.encode('GET /'),
  }));
  const tcpReply = guestRx.find((p) => p.tcp && p.tcpData && p.tcpData.byteLength > 0);
  assert.ok(tcpReply);
  assert.equal(dec.decode(tcpReply.tcpData), 'WISP(93.184.216.34:80):GET /');

  // 2. MacIP guest (10.0.2.201) off-LAN UDP -> 1.1.1.1:123 through Wisp -> raw IPv4 reply back!
  const macipRx = [];
  router.registerMacIPHost('10.0.2.201', (raw) => macipRx.push(parseIpv4Packet(raw)));
  router.injectRawIPv4(encodeIpv4Packet({
    ipv4: { proto: IPV4_PROTO_UDP, src: parseIpv4('10.0.2.201'), dest: parseIpv4('1.1.1.1') },
    udp: { sport: 6000, dport: 123, data: enc.encode('NTP') },
  }));
  assert.equal(macipRx.length, 1);
  assert.equal(dec.decode(macipRx[0].udp.data), 'WISP(1.1.1.1:123):NTP');

  // 3. External DNS query forwarded over Wisp UDP :53 (while aftertalk.internal stays local!)
  sw.send('guest', encodeEthernetFrame({
    eth: { dest: router.gatewayMac, src: guestMac, ethertype: ETHERTYPE_IPV4 },
    ipv4: { proto: IPV4_PROTO_UDP, src: guestIp, dest: parseIpv4('10.0.2.1') },
    udp: { sport: 53001, dport: DNS_PORT, data: encodeDnsQuery('example.com', 0x4242, DNS_TYPE_A) },
  }));
  const dnsReply = parseDnsResponse(guestRx[guestRx.length - 1].udp.data);
  assert.equal(dnsReply.id, 0x4242);
  assert.equal(dnsReply.rcode, 0);
  assert.equal(dnsReply.answers[0].ip, '93.184.216.34');

  // 4. Host/WASI `connectTcp('info.cern.ch', 80)` routes directly through Wisp TCP!
  const hostReply = await new Promise((resolve) => {
    const cid = router.connectTcp('info.cern.ch', 80, {
      onConnect: (ok) => {
        assert.equal(ok, true);
        router.sendTcp(cid, enc.encode('HEAD /'));
      },
      onData: (b) => {
        router.closeTcp(cid);
        resolve(dec.decode(b));
      },
    });
  });
  assert.equal(hostReply, 'WISP(info.cern.ch:80):HEAD /');

  router.destroy();
});

test('VirtualTCPIPRouter Wisp uplink refuses to forward private, loopback, link-local, CGNAT, ULA, and .local targets', () => {
  const sw = new L2EthernetSwitch();
  const router = new VirtualTCPIPRouter();
  router.attachToSwitch(sw);
  const guestMac = parseMac('b2:22:33:44:55:66');
  const guestIp = parseIpv4('10.0.2.100');
  const guestRx = [];
  sw.attach('guest', (f) => guestRx.push(parseEthernet(f)));

  const sock = makeFakeSocket();
  router.enableWisp({
    url: 'wss://mock-wisp.local/',
    wispVersion: 1,
    connect: () => sock,
    reconnectMs: 0,
  });
  sock.emitOpen();

  // Classifier allows virtual LAN (10.0.2.0/24, *.internal) and public hosts
  for (const allowed of ['10.0.2.1', '10.0.2.100', 'aftertalk.internal', 'example.com', '8.8.8.8', '93.184.216.34']) {
    assert.equal(getPrivateTargetRejectionMessage(allowed), null, `Expected allowed: ${allowed}`);
  }
  assert.equal(isPrivateOrLocalIpv4(parseIpv4('10.0.2.1')), false);
  assert.equal(isPrivateOrLocalIpv4(parseIpv4('8.8.8.8')), false);

  // Host connectTcp & sendUdp must refuse every private/local/loopback target even when Wisp is active
  const blockedTargets = [
    '192.168.1.50',
    '10.0.0.5',
    '172.16.0.1',
    '127.0.0.1',
    'localhost',
    'mac.localhost',
    'mac9.local',
    '169.254.1.1',
    '100.64.0.1',
    '0.0.0.0',
    '::1',
    '[::1]:548',
    'fe80::1',
    'fc00::1',
    '::ffff:192.168.1.50',
  ];
  const udpSock = router.openUdp({ port: 0, onDatagram: () => {} });
  for (const target of blockedTargets) {
    let errMsg = '';
    const cid = router.connectTcp(target, 548, {
      onError: (e) => { errMsg = e.message; },
    });
    assert.equal(cid, -1, `Expected connectTcp blocked for ${target}`);
    assert.match(errMsg, /Cannot connect to ".*" from the web demo\./);
    assert.match(errMsg, /10\.0\.2\.0\/24/);
    assert.equal(router.sendUdp(udpSock, target, 3283, enc.encode('probe')), false, `Expected sendUdp blocked for ${target}`);
  }

  // Off-LAN private IPv4 TCP SYN from guest Mac must NOT open a Wisp stream and should receive TCP RST
  for (const privIp of ['192.168.1.50', '10.0.0.5', '172.16.0.1', '169.254.1.1', '100.64.0.1']) {
    const beforeRx = guestRx.length;
    sw.send('guest', encodeEthernetFrame({
      eth: { dest: router.gatewayMac, src: guestMac, ethertype: ETHERTYPE_IPV4 },
      ipv4: { proto: IPV4_PROTO_TCP, src: guestIp, dest: parseIpv4(privIp) },
      tcp: { sport: 46000, dport: 548, seq: 1000, ackn: 0, winsize: 8192, syn: true },
    }));
    assert.equal(guestRx.length, beforeRx + 1, `Expected immediate TCP RST for blocked private IP ${privIp}`);
    assert.equal(guestRx[guestRx.length - 1].tcp.rst, true);
  }

  // Zero Wisp frames should have been transmitted for any blocked private/local target!
  assert.equal(sock.sent.length, 0);
  assert.equal(router.stats.wispTcpStreams, 0);
  assert.equal(router.stats.wispUdpStreams, 0);
  assert.ok(router.stats.wispPrivateBlocked > 0);

  router.destroy();
});

test('UDP streams are not held back by credit that only TCP streams get', () => {
  const sock = makeFakeSocket();
  const client = new WispClient({ url: 'wss://relay.local/', initialBuffer: 2, connect: () => sock, reconnectMs: 0 });
  sock.emitOpen();
  const stream = client.open('udp', '1.1.1.1', 123);
  for (let i = 0; i < 300; i++) stream.send(enc.encode('x'));
  assert.equal(sock.sent.length, 301);
  client.destroy();
});

/** A guest with an open TCP connection to an off-LAN host through a relay that grants `credit`. */
function guestThroughRelay(credit) {
  const sw = new L2EthernetSwitch();
  const router = new VirtualTCPIPRouter({ halfCloseGraceMs: 2000 });
  router.attachToSwitch(sw);
  const guestMac = parseMac('b2:22:33:44:55:66');
  const guestRx = [];
  sw.attach('guest', (f) => guestRx.push(parseEthernet(f)));
  const sock = makeFakeSocket();
  router.enableWisp({ url: 'wss://mock.local/', wispVersion: 1, connect: () => sock, reconnectMs: 0 });
  sock.emitOpen();
  router.wisp.client.initialBuffer = credit;
  let seq = 1000;
  let ackn = 0;
  const guestSend = (fields, data) => {
    sw.send('guest', encodeEthernetFrame({
      eth: { dest: router.gatewayMac, src: guestMac, ethertype: ETHERTYPE_IPV4 },
      ipv4: { proto: IPV4_PROTO_TCP, src: parseIpv4('10.0.2.100'), dest: parseIpv4('93.184.216.34') },
      tcp: { sport: 45000, dport: 21, seq, ackn, winsize: 32768, ack: true, ...fields },
      tcpData: data,
    }));
    seq += (data?.byteLength || 0) + (fields?.syn || fields?.fin ? 1 : 0);
  };
  guestSend({ syn: true, ack: false });
  ackn = guestRx.at(-1).tcp.seq + 1;
  guestSend({});
  const frames = (type) => sock.sent.map(parseWispFrame).filter((f) => f.type === type);
  const acknowledge = (n) => { ackn += n; guestSend({}); };
  return { router, sock, guestRx, guestSend, frames, acknowledge, streamId: frames(WISP_TYPE.CONNECT)[0].streamId };
}

test('data queued for the relay is sent before the stream closes', (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const { router, sock, guestSend, frames, streamId } = guestThroughRelay(4);
  for (let i = 0; i < 10; i++) guestSend({ psh: true }, enc.encode('chunk'));
  guestSend({ fin: true });
  t.mock.timers.tick(10_000);
  assert.equal(frames(WISP_TYPE.DATA).length, 4);
  assert.equal(frames(WISP_TYPE.CLOSE).length, 0);

  sock.emitFrame(encodeContinue(streamId, 100));
  assert.equal(frames(WISP_TYPE.DATA).length, 10);
  t.mock.timers.tick(2000);
  assert.equal(frames(WISP_TYPE.CLOSE).length, 1);
  router.destroy();
});

test('a guest that closes only its sending side still gets the reply', (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const { router, sock, guestRx, guestSend, frames, acknowledge, streamId } = guestThroughRelay(100);
  guestSend({ psh: true }, enc.encode('GET /'));
  guestSend({ fin: true });
  t.mock.timers.tick(1500);
  sock.emitFrame(encodeData(streamId, enc.encode('part 1')));
  assert.equal(dec.decode(guestRx.at(-1).tcpData), 'part 1');
  acknowledge(6);
  t.mock.timers.tick(1500);
  sock.emitFrame(encodeData(streamId, enc.encode('part 2')));
  assert.equal(dec.decode(guestRx.at(-1).tcpData), 'part 2');
  acknowledge(6);
  assert.equal(frames(WISP_TYPE.CLOSE).length, 0);
  sock.emitFrame(encodeClose(streamId, WISP_CLOSE.VOLUNTARY));
  assert.equal(guestRx.at(-1).tcp.fin, true);
  router.destroy();
});

test('names are looked up over TCP when the relay carries no UDP', (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const sw = new L2EthernetSwitch();
  const router = new VirtualTCPIPRouter();
  t.after(() => router.destroy());
  router.attachToSwitch(sw);
  const replies = [];
  sw.attach('guest', (frame) => replies.push(parseEthernet(frame)));

  const sock = makeFakeSocket();
  const streams = new Map();
  const send = sock.send.bind(sock);
  sock.send = (bytes) => {
    send(bytes);
    const frame = parseWispFrame(bytes);
    if (frame.type === WISP_TYPE.CONNECT) streams.set(frame.streamId, frame.streamType);
    if (frame.type !== WISP_TYPE.DATA || streams.get(frame.streamId) !== WISP_STREAM_TYPE.TCP) return;
    const query = frame.data.subarray(2);
    assert.equal((frame.data[0] << 8) | frame.data[1], query.byteLength);
    const answer = new Uint8Array(query.byteLength + 18);
    new DataView(answer.buffer).setUint16(0, query.byteLength + 16);
    answer.set(query, 2);
    answer.set([0x81, 0x80], 4);
    answer[9] = 1;
    answer.set([0xc0, 0x0c, 0, 1, 0, 1, 0, 0, 0, 0x3c, 0, 4, 93, 184, 216, 34], query.byteLength + 2);
    // In two parts, the first of which has only one byte of the length.
    sock.emitFrame(encodeData(frame.streamId, answer.subarray(0, 1)));
    sock.emitFrame(encodeData(frame.streamId, answer.subarray(1)));
  };
  router.enableWisp({ url: 'wss://mock-wisp.local/', wispVersion: 1, connect: () => sock, reconnectMs: 0 });
  sock.emitOpen();

  const ask = (id) => sw.send('guest', encodeEthernetFrame({
    eth: { dest: router.gatewayMac, src: parseMac('b2:22:33:44:55:66'), ethertype: ETHERTYPE_IPV4 },
    ipv4: { proto: IPV4_PROTO_UDP, src: parseIpv4('10.0.2.100'), dest: parseIpv4('10.0.2.1') },
    udp: { sport: 53001, dport: DNS_PORT, data: encodeDnsQuery('example.com', id, DNS_TYPE_A) },
  }));
  ask(1);
  assert.equal(replies.length, 0);
  t.mock.timers.tick(3000);
  assert.equal(parseDnsResponse(replies[0].udp.data).answers[0].ip, '93.184.216.34');
  // The next one does not wait for UDP.
  ask(2);
  assert.equal(parseDnsResponse(replies[1].udp.data).id, 2);
});
