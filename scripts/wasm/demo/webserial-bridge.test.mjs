// webserial-bridge.test.mjs
// Unit tests for the AfterTalk browser WebSerial bridge (`webserial-bridge.mjs`),
// covering feature detection, ARAP dial-in modem byte streaming & unplug cleanup,
// TashTalk UART framing/SDLC FCS/unescaping, and LLAP <-> EtherTalk Phase 2
// bridging onto `L2EthernetSwitch`.
//
// Run with:
//   node --test scripts/wasm/demo/webserial-bridge.test.mjs

import test from 'node:test';
import assert from 'node:assert/strict';
import { L2EthernetSwitch, classifyFrame, formatMac } from './l2-switch.mjs';
import {
  ARAP_DEFAULT_BAUD_RATE,
  TASHTALK_DEFAULT_BAUD_RATE,
  TASHTALK_CMD_TRANSMIT_FRAME,
  TASHTALK_CMD_SET_NODE_IDS,
  TASHTALK_RESET_NOP_COUNT,
  TASHTALK_ESC_FRAMING_ERROR,
  TASHTALK_ESC_FRAME_ABORTED,
  TASHTALK_ESC_CRC_FAILED,
  LLAP_TYPE_DDP_SHORT,
  LLAP_TYPE_DDP_LONG,
  LLAP_TYPE_ENQ,
  computeLocalTalkFCS,
  verifyLocalTalkFCS,
  encodeTashTalkReset,
  encodeTashTalkSetNodeIDs,
  encodeTashTalkTransmit,
  encodeTashTalkEscapedRX,
  TashTalkEtherTalkBridge,
  TashTalkRXDecoder,
  syntheticLocalTalkMac,
  isWebSerialSupported,
  WebSerialBridge,
} from './webserial-bridge.mjs';

/**
 * Creates a mock WebSerial `SerialPort` backed by real Web `ReadableStream` & `WritableStream`
 * pairs so unit tests exercise the exact browser Streams API locking & cancellation lifecycle.
 */
function createVirtualSerialPort({ usbVendorId = 0x0403, usbProductId = 0x6001, failClose = false } = {}) {
  let rxController = null;
  const txChunks = [];
  const listeners = new Map();
  let openedWith = null;
  let closedCount = 0;

  const makeReadable = () => new ReadableStream({
    start(controller) {
      rxController = controller;
    },
  });

  const makeWritable = () => new WritableStream({
    write(chunk) {
      txChunks.push(new Uint8Array(chunk));
    },
  });

  const port = {
    readable: makeReadable(),
    writable: makeWritable(),
    getInfo() {
      return { usbVendorId, usbProductId };
    },
    async open(options) {
      if (openedWith && closedCount === 0) throw new Error('The port is already open.');
      // A port that is opened again has new streams (Web Serial API, §4.4 and §4.5).
      if (closedCount > 0) {
        port.readable = makeReadable();
        port.writable = makeWritable();
      }
      openedWith = options;
    },
    async close() {
      closedCount++;
      if (failClose) throw new Error('Simulated USB already unplugged');
    },
    addEventListener(type, fn) {
      if (!listeners.has(type)) listeners.set(type, new Set());
      listeners.get(type).add(fn);
    },
    removeEventListener(type, fn) {
      listeners.get(type)?.delete(fn);
    },
  };

  return {
    port,
    get openedWith() { return openedWith; },
    get closedCount() { return closedCount; },
    get txChunks() { return txChunks; },
    txBytesConcat() {
      const total = txChunks.reduce((acc, c) => acc + c.byteLength, 0);
      const out = new Uint8Array(total);
      let off = 0;
      for (const c of txChunks) {
        out.set(c, off);
        off += c.byteLength;
      }
      return out;
    },
    pushRx(bytes) {
      const data = typeof bytes === 'string' ? new TextEncoder().encode(bytes) : new Uint8Array(bytes);
      rxController.enqueue(data);
    },
    endRx() {
      try { rxController.close(); } catch {}
    },
    errorRx(err) {
      try { rxController.error(err); } catch {}
    },
    dispatchDisconnect() {
      const ev = { target: port, port };
      for (const fn of listeners.get('disconnect') || []) fn(ev);
    },
  };
}

function createMockSerialProvider(ports) {
  let idx = 0;
  const listeners = new Map();
  return {
    requestCalls: [],
    async requestPort(options = {}) {
      this.requestCalls.push(options);
      const p = ports[idx++];
      if (!p) throw new Error('No mock serial port available');
      return p;
    },
    addEventListener(type, fn) {
      if (!listeners.has(type)) listeners.set(type, new Set());
      listeners.get(type).add(fn);
    },
    removeEventListener(type, fn) {
      listeners.get(type)?.delete(fn);
    },
    dispatchDisconnect(port) {
      const ev = { target: port, port };
      for (const fn of listeners.get('disconnect') || []) fn(ev);
    },
  };
}

const flush = (ms = 20) => new Promise((r) => setTimeout(r, ms));

test('feature detection reports false without provider and true with mock provider', async () => {
  assert.equal(isWebSerialSupported(null), false);
  const bridge = new WebSerialBridge({ serialProvider: null });
  assert.equal(bridge.isSupported(), false);
  assert.equal(bridge.getStatus().supported, false);

  await assert.rejects(
    () => bridge.openArap(),
    /Chromium-based browser/,
  );
  await assert.rejects(
    () => bridge.openTashTalk(),
    /Chromium-based browser/,
  );

  const provider = createMockSerialProvider([]);
  assert.equal(isWebSerialSupported(provider), true);
});

test('ARAP modem mode streams bytes bidirectionally and tracks counters cleanly', async () => {
  const virtual = createVirtualSerialPort({ usbVendorId: 0x067b, usbProductId: 0x2303 });
  const provider = createMockSerialProvider([virtual.port]);
  const receivedChunks = [];
  const disconnectReasons = [];

  const bridge = new WebSerialBridge({
    serialProvider: provider,
    onArapRx: (bytes) => receivedChunks.push(bytes.slice()),
    onArapDisconnect: (reason) => disconnectReasons.push(reason),
  });

  const opened = await bridge.openArap({ baudRate: 57_600, hardwareFlowControl: true });
  assert.equal(opened.baudRate, ARAP_DEFAULT_BAUD_RATE);
  assert.equal(opened.hardwareFlowControl, true);
  assert.match(opened.label, /067b:2303/);
  assert.deepEqual(virtual.openedWith, {
    baudRate: 57_600,
    dataBits: 8,
    stopBits: 1,
    parity: 'none',
    flowControl: 'hardware',
  });
  assert.equal(bridge.getStatus().arapPortOpen, true);

  // Incoming Hayes AT commands from dial-in Mac -> WASI
  virtual.pushRx('ATZ\r');
  virtual.pushRx('ATDT5551212\r');
  await flush();

  const rxText = new TextDecoder().decode(
    new Uint8Array(receivedChunks.flatMap((c) => Array.from(c))),
  );
  assert.equal(rxText, 'ATZ\rATDT5551212\r');

  // Outbound modem responses + binary AR2 frame from WASI -> dial-in Mac
  assert.equal(await bridge.writeArap(new TextEncoder().encode('\r\nOK\r\n')), true);
  assert.equal(await bridge.writeArap(new TextEncoder().encode('\r\nCONNECT 57600\r\n')), true);
  const ar2Frame = new Uint8Array([0x01, 0x1b, 0x02, 0x05, 0x01, 0x02, 0x1b, 0x03]);
  assert.equal(await bridge.writeArap(ar2Frame), true);

  const txAll = virtual.txBytesConcat();
  const txPrefix = new TextDecoder().decode(txAll.subarray(0, txAll.length - ar2Frame.length));
  assert.equal(txPrefix, '\r\nOK\r\n\r\nCONNECT 57600\r\n');
  assert.deepEqual(txAll.subarray(txAll.length - ar2Frame.length), ar2Frame);

  const st = bridge.getStatus();
  assert.equal(st.arapRxBytes, 'ATZ\rATDT5551212\r'.length);
  assert.equal(st.arapTxBytes, txAll.length);
  assert.equal(st.rxBytes, st.arapRxBytes);
  assert.equal(st.txBytes, st.arapTxBytes);

  await bridge.closeArap('Test done');
  assert.equal(bridge.getStatus().arapPortOpen, false);
  assert.equal(virtual.closedCount, 1);
  assert.equal(disconnectReasons.length, 1);
  assert.equal(virtual.port.readable.locked, false);
  assert.equal(virtual.port.writable.locked, false);

  // Subsequent writes return false cleanly and idempotent close does not throw
  assert.equal(await bridge.writeArap(new Uint8Array([0x41])), false);
  await bridge.closeArap('Idempotent');
});

test('ARAP modem handles abrupt USB disconnect event without throwing and releases locks', async () => {
  const virtual = createVirtualSerialPort({ failClose: true });
  const provider = createMockSerialProvider([virtual.port]);
  const disconnectReasons = [];

  const bridge = new WebSerialBridge({
    serialProvider: provider,
    onArapDisconnect: (reason) => disconnectReasons.push(reason),
  });

  await bridge.openArap({ baudRate: 19_200, hardwareFlowControl: false });
  assert.equal(virtual.openedWith.flowControl, 'none');
  assert.equal(bridge.getStatus().arapPortOpen, true);

  // Simulate physical USB cable yank via navigator.serial disconnect event
  provider.dispatchDisconnect(virtual.port);
  await flush();

  assert.equal(bridge.getStatus().arapPortOpen, false);
  assert.equal(disconnectReasons.length, 1);
  assert.match(disconnectReasons[0], /disconnected/i);
  assert.equal(virtual.port.readable.locked, false);
  assert.equal(virtual.port.writable.locked, false);
});

test('the dial-in port opens again after a call without asking the user', async () => {
  const virtual = createVirtualSerialPort({ usbVendorId: 0x067b, usbProductId: 0x2303 });
  const provider = createMockSerialProvider([virtual.port]);
  let asked = 0;
  const { requestPort } = provider;
  provider.requestPort = (...args) => { asked++; return requestPort.apply(provider, args); };
  const ended = [];
  const bridge = new WebSerialBridge({ serialProvider: provider, onArapDisconnect: (reason) => ended.push(reason) });
  await assert.rejects(bridge.openArap({ again: true }), /No serial port/);

  await bridge.openArap({ baudRate: 19_200 });
  // The port is still closing when the next call is awaited.
  void bridge.closeArap('Closed by AfterTalk', { quietly: true });
  const opened = await bridge.openArap({ baudRate: 19_200, again: true });
  assert.equal(asked, 1);
  assert.deepEqual(ended, []);
  assert.equal(opened.baudRate, 19_200);
  assert.equal(bridge.getStatus().arapPortOpen, true);
  await bridge.closeAll();
});

test('TashTalk SDLC CRC-16 FCS, bitmap encoding, and streaming 1-byte RX unescaping match spec', () => {
  // 1. Control frame ENQ (node 42 -> dst=42, src=42, type=0x81)
  const enq = { destinationNode: 42, sourceNode: 42, lapType: LLAP_TYPE_ENQ, payload: new Uint8Array(0) };
  const txCmd = encodeTashTalkTransmit(enq);
  assert.equal(txCmd[0], TASHTALK_CMD_TRANSMIT_FRAME);
  assert.equal(txCmd.length, 6); // 1 cmd + 3 header + 2 FCS
  assert.equal(verifyLocalTalkFCS(txCmd.subarray(1)), true);

  // Corrupting 1 bit must fail FCS verification
  const corrupted = txCmd.subarray(1).slice();
  corrupted[0] ^= 0x01;
  assert.equal(verifyLocalTalkFCS(corrupted), false);

  // 2. Node ID bitmap ignores 0 and 255, sets LSB-first bits for 1..254
  const bm = encodeTashTalkSetNodeIDs([0, 1, 8, 42, 254, 255]);
  assert.equal(bm.length, 33);
  assert.equal(bm[0], TASHTALK_CMD_SET_NODE_IDS);
  assert.equal(bm[1] & 0x01, 0); // bit 0 clear
  assert.equal((bm[1] & 0x02) !== 0, true); // bit 1 set
  assert.equal((bm[2] & 0x01) !== 0, true); // bit 8 set
  assert.equal((bm[1 + (42 >>> 3)] & (1 << (42 & 7))) !== 0, true); // bit 42 set
  assert.equal((bm[32] & 0x40) !== 0, true); // bit 254 set
  assert.equal((bm[32] & 0x80) === 0, true); // bit 255 clear

  // 3. Reset sequence is 1024 zero bytes
  const reset = encodeTashTalkReset();
  assert.equal(reset.length, TASHTALK_RESET_NOP_COUNT);
  assert.equal(reset.every((b) => b === 0), true);

  // 4. Streaming RX unescaping handles embedded 0x00 bytes, 1-byte fragmentation, and error escapes
  const shortDDP = new Uint8Array([0x00, 0x09, 0x02, 0xfe, 0x02, 0x21, 0x00, 0x00, 0xaa]);
  const dataFrame = { destinationNode: 0xff, sourceNode: 17, lapType: LLAP_TYPE_DDP_SHORT, payload: shortDDP };
  const escaped = encodeTashTalkEscapedRX(dataFrame);

  const decoder = new TashTalkRXDecoder();
  const events = [];
  // Feed framing error, abort, CRC error, then our valid frame 1 byte at a time
  events.push(...decoder.feed(new Uint8Array([0x11, 0x22, 0x00, TASHTALK_ESC_FRAMING_ERROR])));
  events.push(...decoder.feed(new Uint8Array([0x33, 0x00, TASHTALK_ESC_FRAME_ABORTED])));
  events.push(...decoder.feed(new Uint8Array([0x44, 0x00, TASHTALK_ESC_CRC_FAILED])));
  for (let i = 0; i < escaped.length; i++) {
    events.push(...decoder.feed(escaped.subarray(i, i + 1)));
  }

  assert.equal(events.length, 4);
  assert.equal(events[0].type, 'framingError');
  assert.equal(events[1].type, 'frameAborted');
  assert.equal(events[2].type, 'crcError');
  assert.equal(events[3].type, 'frame');
  assert.equal(events[3].frame.destinationNode, 0xff);
  assert.equal(events[3].frame.sourceNode, 17);
  assert.equal(events[3].frame.lapType, LLAP_TYPE_DDP_SHORT);
  assert.deepEqual(events[3].frame.payload, shortDDP);
  assert.equal(decoder.framesReceived, 1);
  assert.equal(computeLocalTalkFCS(new Uint8Array([42, 42, 0x81])) >= 0, true);
});

test('TashTalk WebSerial bridge translates LLAP <-> EtherTalk Phase 2 over L2EthernetSwitch', async () => {
  const virtual = createVirtualSerialPort({ usbVendorId: 0x0403, usbProductId: 0x6015 });
  const provider = createMockSerialProvider([virtual.port]);
  const sw = new L2EthernetSwitch();

  const receivedByAfterTalk = [];
  sw.attach('aftertalk', (frame) => receivedByAfterTalk.push(frame));

  const bridge = new WebSerialBridge({
    serialProvider: provider,
    ethSwitch: sw,
  });

  const opened = await bridge.openTashTalk({ defaultNetwork: 0xFF10 });
  assert.equal(opened.baudRate, TASHTALK_DEFAULT_BAUD_RATE);
  assert.equal(virtual.openedWith.baudRate, 1_000_000);
  assert.equal(virtual.openedWith.flowControl, 'hardware');
  assert.equal(bridge.getStatus().tashtalkPortOpen, true);

  // Verify 1024-byte NOP reset + 33-byte empty node bitmap were sent on open
  const initBytes = virtual.txBytesConcat();
  assert.equal(initBytes.length, 1024 + 33);
  assert.equal(initBytes[1024], TASHTALK_CMD_SET_NODE_IDS);

  // 1. Physical Classic Mac (LocalTalk node 19) sends Short DDP NBP LkUp (socket 2, type 2)
  const nbpPayload = new Uint8Array([0x21, 0x07, 0x00, 0x00, 19, 0xfe, 0x00, 0x01, 0x3d, 0x01, 0x3d, 0x01, 0x2a]);
  const shortLen = 5 + nbpPayload.length;
  const shortDDP = new Uint8Array(shortLen);
  shortDDP[0] = (shortLen >>> 8) & 0x03;
  shortDDP[1] = shortLen & 0xFF;
  shortDDP[2] = 0x02; // dstSocket (NIS)
  shortDDP[3] = 0xfe; // srcSocket
  shortDDP[4] = 0x02; // DDP type = NBP
  shortDDP.set(nbpPayload, 5);

  const rxBytes = encodeTashTalkEscapedRX({
    destinationNode: 0xff,
    sourceNode: 19,
    lapType: LLAP_TYPE_DDP_SHORT,
    payload: shortDDP,
  });
  virtual.pushRx(rxBytes);
  await flush();

  // AfterTalk on L2EthernetSwitch must receive an EtherTalk Phase 2 LLC/SNAP Long DDP frame!
  assert.equal(receivedByAfterTalk.length, 1);
  const ethFromLT = receivedByAfterTalk[0];
  const proto = classifyFrame(ethFromLT);
  assert.equal(proto.kind, 'ddp');
  assert.equal(proto.ddpType, 2);
  assert.equal(proto.nbpFunc, 2);
  assert.equal(formatMac(ethFromLT, 0), '09:00:07:ff:ff:ff');
  assert.equal(formatMac(ethFromLT, 6), formatMac(syntheticLocalTalkMac(19)));
  // Upgraded Long DDP header at offset 22..34 carries srcNet=0xFF10, srcNode=19, dstNode=0xFF
  assert.equal((ethFromLT[28] << 8) | ethFromLT[29], 0xFF10);
  assert.equal(ethFromLT[30], 0xFF);
  assert.equal(ethFromLT[31], 19);

  // 2. AfterTalk (MAC 02:af:7a:00:00:01, addr 0xFF10.42) sends AARP Request for 0xFF10.19
  const aarpReq = new Uint8Array(60);
  aarpReq.set([0x09, 0x00, 0x07, 0xff, 0xff, 0xff], 0);
  aarpReq.set([0x02, 0xaf, 0x7a, 0x00, 0x00, 0x01], 6);
  aarpReq[12] = 0x00; aarpReq[13] = 0x24; // 8 SNAP + 28 AARP
  aarpReq.set([0xaa, 0xaa, 0x03, 0x00, 0x00, 0x00, 0x80, 0xf3], 14);
  aarpReq.set([0x00, 0x01, 0x80, 0x9b, 0x06, 0x04, 0x00, 0x01], 22); // func = 1 (Request)
  aarpReq.set([0x02, 0xaf, 0x7a, 0x00, 0x00, 0x01], 30);
  aarpReq.set([0x00, 0xFF, 0x10, 42], 36);
  aarpReq.set([0x00, 0x00, 0x00, 0x00, 0x00, 0x00], 40);
  aarpReq.set([0x00, 0xFF, 0x10, 19], 46);
  sw.send('aftertalk', aarpReq);
  await flush();

  // Bridge must reply with AARP Response (func=2) mapping 0xFF10.19 -> 02:54:54:00:00:13!
  assert.equal(receivedByAfterTalk.length, 2);
  const aarpReply = receivedByAfterTalk[1];
  const aarpInfo = classifyFrame(aarpReply);
  assert.equal(aarpInfo.kind, 'aarp');
  assert.equal(aarpInfo.aarpFunc, 2);
  assert.equal(formatMac(aarpReply, 0), '02:af:7a:00:00:01');
  assert.equal(formatMac(aarpReply, 6), formatMac(syntheticLocalTalkMac(19)));

  // 3. AfterTalk sends EtherTalk Phase 2 Long DDP AEP Echo Request to LocalTalk node 19
  const ddpEcho = new Uint8Array(17); // 13B header + 4B AEP payload
  ddpEcho[0] = 0x00; ddpEcho[1] = 17;
  ddpEcho[4] = 0xFF; ddpEcho[5] = 0x10; // dstNet
  ddpEcho[6] = 0xFF; ddpEcho[7] = 0x10; // srcNet
  ddpEcho[8] = 19;                      // dstNode
  ddpEcho[9] = 42;                      // srcNode (AfterTalk)
  ddpEcho[10] = 4;                      // dstSocket (AEP)
  ddpEcho[11] = 128;                    // srcSocket
  ddpEcho[12] = 4;                      // DDP type (AEP)
  ddpEcho.set([0x01, 0xde, 0xad, 0xbe], 13);

  const ethToLT = new Uint8Array(60);
  ethToLT.set(syntheticLocalTalkMac(19), 0);
  ethToLT.set([0x02, 0xaf, 0x7a, 0x00, 0x00, 0x01], 6);
  const llcLen = 8 + ddpEcho.length;
  ethToLT[12] = (llcLen >>> 8) & 0xFF;
  ethToLT[13] = llcLen & 0xFF;
  ethToLT.set([0xaa, 0xaa, 0x03, 0x08, 0x00, 0x07, 0x80, 0x9b], 14);
  ethToLT.set(ddpEcho, 22);

  const txCountBefore = virtual.txChunks.length;
  sw.send('aftertalk', ethToLT);
  await flush();

  // Bridge must have claimed EtherTalk node 42 in TashTalk's 0x02 bitmap AND emitted 0x01 LLAP Long DDP!
  const newChunks = virtual.txChunks.slice(txCountBefore);
  const llapTx = newChunks.find((c) => c[0] === TASHTALK_CMD_TRANSMIT_FRAME);
  assert.ok(llapTx, 'Expected 0x01 Transmit Frame command to TashTalk');
  assert.equal(verifyLocalTalkFCS(llapTx.subarray(1)), true);
  assert.equal(llapTx[1], 19); // LLAP dstNode
  assert.equal(llapTx[2], 42); // LLAP srcNode
  assert.equal(llapTx[3], LLAP_TYPE_DDP_LONG);
  assert.deepEqual(llapTx.subarray(4, 4 + ddpEcho.length), ddpEcho);

  const st = bridge.getStatus();
  assert.equal(st.tashtalkFramesRx, 1);
  assert.equal(st.tashtalkFramesTx, 1);
  assert.deepEqual(st.localTalkNodes, [19]);
  assert.deepEqual(st.etherTalkNodes, [42]);

  await bridge.closeTashTalk();
  assert.equal(bridge.getStatus().tashtalkPortOpen, false);
  assert.equal(sw.snapshot().ports.includes('tashtalk-webserial'), false);
});

test('only AARP and RTMP teach the TashTalk bridge the network number of its cable', () => {
  const sent = [];
  const bridge = new TashTalkEtherTalkBridge({ sendEtherTalk: (f) => sent.push(f), sendLLAP: () => {} });
  const peerMac = [0x02, 0, 0, 0, 0, 9];
  const snap = (oui, pid, payload) => Uint8Array.from([
    0x09, 0, 7, 0xff, 0xff, 0xff, ...peerMac, 0, 8 + payload.length, 0xaa, 0xaa, 3, ...oui, pid >> 8, pid & 0xff, ...payload,
  ]);
  const ddp = (net, socket, type) => snap([8, 0, 7], 0x809b, [
    0, 17, 0, 0, 0, 0, net >> 8, net & 0xff, 0xff, 7, socket, socket, type, 1, 2, 3, 4,
  ]);
  const aarp = (func, net) => snap([0, 0, 0], 0x80f3, [
    0, 1, 0x80, 0x9b, 6, 4, 0, func, ...peerMac, 0, net >> 8, net & 0xff, 7, 0, 0, 0, 0, 0, 0, 0, 0, 0, 9,
  ]);
  const networkOfShortPacket = () => {
    bridge.handleLLAPFromTashTalk({
      destinationNode: 20, sourceNode: 10, lapType: LLAP_TYPE_DDP_SHORT, payload: Uint8Array.from([0, 6, 2, 2, 4, 1]),
    });
    const frame = sent.at(-1);
    return [(frame[26] << 8) | frame[27], (frame[28] << 8) | frame[29]];
  };

  bridge.handleEtherTalkFromSwitch(ddp(40000, 4, 4)); // from another network, through a router or peer
  assert.deepEqual(networkOfShortPacket(), [0xff00, 0xff00]);
  bridge.handleEtherTalkFromSwitch(aarp(2, 1000));
  assert.deepEqual(networkOfShortPacket(), [1000, 1000]);
  bridge.handleEtherTalkFromSwitch(ddp(1001, 1, 1)); // RTMP data
  assert.deepEqual(networkOfShortPacket(), [1001, 1001]);
});

test('a serial line error does not close the port, a fatal one does', async () => {
  const virtual = createVirtualSerialPort();
  const streams = [virtual.port.readable];
  const controllers = [];
  const nextStream = () => new ReadableStream({ start(c) { controllers.push(c); } });
  streams.push(nextStream(), null);
  // Web Serial: after an error, `readable` is a new stream, or null when the port is lost.
  Object.defineProperty(virtual.port, 'readable', { get: () => streams[0] });
  const received = [];
  const reasons = [];
  const bridge = new WebSerialBridge({
    serialProvider: createMockSerialProvider([virtual.port]),
    onArapRx: (bytes) => received.push(new TextDecoder().decode(bytes)),
    onArapDisconnect: (reason) => reasons.push(reason),
  });
  await bridge.openArap({ baudRate: 19_200, hardwareFlowControl: false });

  const fail = (failNow) => { streams.shift(); failNow(); };
  fail(() => virtual.errorRx(new DOMException('framing', 'FramingError')));
  await flush();
  controllers[0].enqueue(new TextEncoder().encode('ATZ'));
  await flush();
  assert.equal(bridge.getStatus().arapPortOpen, true);
  assert.deepEqual(received, ['ATZ']);

  fail(() => controllers[0].error(new DOMException('gone', 'NetworkError')));
  await flush();
  assert.equal(bridge.getStatus().arapPortOpen, false);
  assert.match(reasons[0], /gone/);
});

test('a device that never accepts data gives an error, and its port can be closed', async () => {
  const createStuckPort = () => {
    const state = { closed: false };
    state.port = {
      getInfo: () => ({}),
      async open() {
        this.readable = new ReadableStream({});
        // As in Chrome: a write ends when the device takes the bytes, or when the stream is aborted.
        this.writable = new WritableStream({
          write: (_, controller) => new Promise((_resolve, reject) => {
            controller.signal.addEventListener('abort', () => reject(new Error('aborted')));
          }),
        });
      },
      async close() {
        if (this.readable.locked || this.writable.locked) throw new Error('The port is in use.');
        state.closed = true;
      },
    };
    return state;
  };

  const bridge = new WebSerialBridge({ serialProvider: createMockSerialProvider([]) });
  const adapter = createStuckPort();
  const modem = createStuckPort();
  await Promise.all([
    (async () => {
      await assert.rejects(bridge.openTashTalk({ port: adapter.port }), /does not accept data/);
      assert.equal(adapter.closed, true);
      assert.equal(bridge.getStatus().tashtalkPortOpen, false);
    })(),
    (async () => {
      await bridge.openArap({ port: modem.port });
      bridge.writeArap(new Uint8Array(20)).catch(() => {});
      await new Promise((r) => setTimeout(r, 20));
      await bridge.closeArap();
      assert.equal(modem.closed, true);
    })(),
  ]);
});

test('the TashTalk bridge tells Macs with the same node number on different networks apart', () => {
  const sentToEther = [];
  const sentToLocalTalk = [];
  const bridge = new TashTalkEtherTalkBridge({
    sendEtherTalk: (f) => sentToEther.push(f), sendLLAP: (f) => sentToLocalTalk.push(f),
  });
  const peerMac = [0x02, 0, 0, 0, 0, 9];
  const snap = (oui, pid, payload) => Uint8Array.from([
    0x09, 0, 7, 0xff, 0xff, 0xff, ...peerMac, 0, 8 + payload.length, 0xaa, 0xaa, 3, ...oui, pid >> 8, pid & 0xff, ...payload,
  ]);
  const passes = (net, node) => bridge.handleEtherTalkFromSwitch(snap([8, 0, 7], 0x809b, [
    0, 14, 0, 0, 0xff, 0, net >> 8, net & 0xff, 5, node, 4, 4, 4, 1,
  ]));
  const aarp = (func, srcNet, srcNode, dstNet, dstNode) => bridge.handleEtherTalkFromSwitch(snap([0, 0, 0], 0x80f3, [
    0, 1, 0x80, 0x9b, 6, 4, 0, func, ...peerMac, 0, srcNet >> 8, srcNet & 0xff, srcNode, 0, 0, 0, 0, 0, 0,
    0, dstNet >> 8, dstNet & 0xff, dstNode,
  ]));
  bridge.handleLLAPFromTashTalk({
    destinationNode: 20, sourceNode: 5, lapType: LLAP_TYPE_DDP_SHORT, payload: Uint8Array.from([0, 6, 2, 2, 4, 1]),
  });
  sentToEther.length = 0;

  assert.equal(passes(0xff00, 5), false, 'its own packets are not sent back');
  assert.equal(passes(3, 5), true);
  assert.equal(passes(65300, 5), true);
  assert.equal(sentToLocalTalk.length, 2);

  assert.equal(aarp(1, 65300, 9, 3, 5), false, 'another Mac has this address');
  assert.equal(aarp(1, 65300, 9, 0xff00, 5), true);
  assert.equal(sentToEther.length, 1);
  aarp(1, 65301, 5, 65300, 9);
  assert.equal(bridge.bridgeNetwork, 65300, 'the LocalTalk Mac must not move to a taken address');
});
