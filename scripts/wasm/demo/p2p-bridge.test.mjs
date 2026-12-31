// p2p-bridge.test.mjs
// Node unit tests for `BrowserP2PBridge` (`BroadcastChannel` multi-tab L2
// peering with split-horizon loop prevention + WebRTC offer/answer signaling).
//
// Run with:
//   node --test scripts/wasm/demo/p2p-bridge.test.mjs

import test from 'node:test';
import assert from 'node:assert/strict';
import { L2EthernetSwitch } from './l2-switch.mjs';
import {
  ANSWER_PREFIX,
  BrowserP2PBridge,
  OFFER_PREFIX,
  decodeSignalCode,
  encodeSignalCode,
} from './p2p-bridge.mjs';
import { P2P_PROTOCOL_VERSION } from './p2p-crypto.mjs';

/** Minimal in-process BroadcastChannel mock for deterministic unit testing. */
function createMockBroadcastChannelClass() {
  const rooms = new Map();
  return class MockBroadcastChannel {
    constructor(name) {
      this.name = name;
      this.onmessage = null;
      this.closed = false;
      if (!rooms.has(name)) rooms.set(name, new Set());
      rooms.get(name).add(this);
    }
    postMessage(data) {
      if (this.closed) return;
      const peers = rooms.get(this.name);
      if (!peers) return;
      for (const ch of peers) {
        if (ch === this || ch.closed) continue;
        // Clone Uint8Array payload like real BroadcastChannel structured clone
        const cloned = data && typeof data === 'object'
          ? { ...data, frame: data.frame ? data.frame.slice() : undefined }
          : data;
        ch.onmessage?.({ data: cloned });
      }
    }
    close() {
      this.closed = true;
      rooms.get(this.name)?.delete(this);
    }
  };
}

function makeEtherTalkNBP(srcMac) {
  const f = new Uint8Array(60);
  // EtherTalk multicast 09:00:07:ff:ff:ff
  f.set([0x09, 0x00, 0x07, 0xff, 0xff, 0xff], 0);
  f.set(srcMac, 6);
  f[12] = 0x00; f[13] = 0x24;
  f.set([0xaa, 0xaa, 0x03, 0x08, 0x00, 0x07, 0x80, 0x9b], 14);
  f[34] = 2; // DDP NBP
  f[35] = 0x21; // NBP LkUp
  return f;
}

test('BroadcastChannel peers two L2EthernetSwitch tabs and bridges EtherTalk frames without loops', () => {
  const MockBC = createMockBroadcastChannelClass();
  const swA = new L2EthernetSwitch();
  const swB = new L2EthernetSwitch();

  const rxA = [];
  const rxB = [];
  swA.attach('aftertalk', (f) => rxA.push(f));
  swB.attach('aftertalk', (f) => rxB.push(f));

  const p2pA = new BrowserP2PBridge({
    ethSwitch: swA,
    peerId: 'aaaa1111',
    displayName: 'Tab A',
    zoneName: 'ZoneA',
    BroadcastChannelImpl: MockBC,
  });
  const p2pB = new BrowserP2PBridge({
    ethSwitch: swB,
    peerId: 'bbbb2222',
    displayName: 'Tab B',
    zoneName: 'ZoneB',
    BroadcastChannelImpl: MockBC,
  });

  p2pA.start();
  p2pB.start();

  // Both tabs should have discovered each other immediately
  assert.equal(p2pA.snapshot().peers.length, 1);
  assert.equal(p2pA.snapshot().peers[0].peerId, 'bbbb2222');
  assert.equal(p2pA.snapshot().peers[0].displayName, 'Tab B');
  assert.equal(p2pB.snapshot().peers.length, 1);
  assert.equal(p2pB.snapshot().peers[0].peerId, 'aaaa1111');

  // Tab A sends EtherTalk NBP multicast -> arrives once at Tab B's AfterTalk, zero echo at Tab A
  const frameA = makeEtherTalkNBP([0x02, 0xaf, 0x7a, 0x00, 0x00, 0x01]);
  swA.send('aftertalk', frameA);

  assert.equal(rxB.length, 1);
  assert.equal(rxA.length, 0);
  assert.equal(p2pA.snapshot().stats.txFrames, 1);
  assert.equal(p2pB.snapshot().stats.rxFrames, 1);

  // Stop Tab B -> Tab A cleans up peer and detaches switch port
  p2pB.stop();
  assert.equal(p2pA.snapshot().peers.length, 0);
  p2pA.stop();
});

test('split-horizon prevents 3-tab broadcast storms', () => {
  const MockBC = createMockBroadcastChannelClass();
  const switches = [new L2EthernetSwitch(), new L2EthernetSwitch(), new L2EthernetSwitch()];
  const rxCounts = [0, 0, 0];
  switches.forEach((sw, i) => sw.attach('local', () => { rxCounts[i]++; }));

  const bridges = switches.map((sw, i) => new BrowserP2PBridge({
    ethSwitch: sw,
    peerId: `peer000${i}`,
    displayName: `Tab ${i}`,
    BroadcastChannelImpl: MockBC,
  }));
  bridges.forEach((b) => b.start());

  // Tab 0 sends one broadcast frame -> Tab 1 and Tab 2 each receive it EXACTLY ONCE
  switches[0].send('local', makeEtherTalkNBP([0x02, 0x00, 0x00, 0x00, 0x00, 0x01]));
  assert.deepEqual(rxCounts, [0, 1, 1]);

  bridges.forEach((b) => b.stop());
});

test('tabs and pairing codes of another protocol version are refused', async () => {
  const names = [];
  class NamedBC {
    constructor(name) { names.push(name); }
    postMessage() {}
    close() {}
  }
  const bridge = new BrowserP2PBridge({
    ethSwitch: new L2EthernetSwitch(), peerId: 'peerAAAA', BroadcastChannelImpl: NamedBC, RTCPeerConnectionImpl: class {},
  });
  bridge.start();
  assert.match(names[0], new RegExp(`-v${P2P_PROTOCOL_VERSION}:`));
  for (const version of [undefined, P2P_PROTOCOL_VERSION - 1, P2P_PROTOCOL_VERSION + 1]) {
    for (const prefix of [OFFER_PREFIX, ANSWER_PREFIX]) {
      const code = encodeSignalCode(prefix, { version, offerId: 'o', peerId: 'p', sdp: 'v=0' });
      await assert.rejects(bridge.acceptWebRTCSignal(code), /another version/);
    }
  }
  bridge.stop();
});

test('WebRTC SDP offer/answer code round-trip and mock RTCPeerConnection data-channel bridging', async () => {
  // Encode/decode sanity
  const sampleOffer = encodeSignalCode(OFFER_PREFIX, {
    version: P2P_PROTOCOL_VERSION,
    offerId: 'o1',
    peerId: 'p1',
    displayName: 'Quadra A',
    zoneName: 'Studio',
    sdp: 'v=0\r\n',
  });
  const parsedOffer = decodeSignalCode(sampleOffer);
  assert.equal(parsedOffer.kind, 'offer');
  assert.equal(parsedOffer.peerId, 'p1');
  assert.equal(decodeSignalCode('invalid-garbage'), null);

  // Paired mock RTCPeerConnection linking two bridges directly
  const peersBySdp = new Map();
  class MockRTC {
    constructor() {
      this.signalingState = 'stable';
      this.iceGatheringState = 'complete';
      this.localDescription = null;
      this.remoteDescription = null;
      this.ondatachannel = null;
      this._dc = null;
    }
    createDataChannel(label) {
      this._dc = { label, readyState: 'connecting', send: (d) => this._peer?._dc?.onmessage?.({ data: d }), close: () => {} };
      return this._dc;
    }
    async createOffer() { return { type: 'offer', sdp: `sdp-offer-${Math.random()}` }; }
    async createAnswer() { return { type: 'answer', sdp: `sdp-answer-${Math.random()}` }; }
    async setLocalDescription(desc) {
      this.localDescription = desc;
      this.signalingState = desc.type === 'offer' ? 'have-local-offer' : 'stable';
      peersBySdp.set(desc.sdp, this);
    }
    async setRemoteDescription(desc) {
      this.remoteDescription = desc;
      const other = peersBySdp.get(desc.sdp);
      if (other) {
        this._peer = other;
        other._peer = this;
        if (desc.type === 'offer') {
          const remoteDc = { label: 'aftertalk-l2', readyState: 'open', send: (d) => other._dc?.onmessage?.({ data: d }), close: () => {} };
          this._dc = remoteDc;
          this.ondatachannel?.({ channel: remoteDc });
        } else if (desc.type === 'answer') {
          this._dc.readyState = 'open';
          this._dc.onopen?.();
          other._dc.onopen?.();
        }
      }
    }
    close() {}
  }

  const swA = new L2EthernetSwitch();
  const swB = new L2EthernetSwitch();
  const rxB = [];
  swA.attach('local', () => {});
  swB.attach('local', (f) => rxB.push(f));

  const p2pA = new BrowserP2PBridge({ ethSwitch: swA, peerId: 'rtcA', displayName: 'Peer A', BroadcastChannelImpl: null, RTCPeerConnectionImpl: MockRTC });
  const p2pB = new BrowserP2PBridge({ ethSwitch: swB, peerId: 'rtcB', displayName: 'Peer B', BroadcastChannelImpl: null, RTCPeerConnectionImpl: MockRTC });

  const offerCode = await p2pA.createWebRTCOffer(100);
  assert.ok(offerCode.startsWith(OFFER_PREFIX));

  const ansRes = await p2pB.acceptWebRTCSignal(offerCode, 100);
  assert.equal(ansRes.kind, 'answer');
  assert.ok(ansRes.answerCode.startsWith(ANSWER_PREFIX));

  const doneRes = await p2pA.acceptWebRTCSignal(ansRes.answerCode, 100);
  assert.equal(doneRes.kind, 'connected');

  // Verify L2 frame traverses WebRTC data channel from swA -> swB
  swA.send('local', makeEtherTalkNBP([0x02, 0xaa, 0xbb, 0xcc, 0xdd, 0xee]));
  assert.equal(rxB.length, 1);
  assert.equal(p2pA.snapshot().peers[0].transport, 'webrtc');
  assert.equal(p2pB.snapshot().peers[0].transport, 'webrtc');

  p2pA.stop();
  p2pB.stop();
});

test('start() only opens BroadcastChannel with zero RTCPeerConnection/ICE activity and supports rapid re-peer', () => {
  const MockBC = createMockBroadcastChannelClass();
  let rtcConstructed = 0;
  class SpyRTC {
    constructor() {
      rtcConstructed++;
    }
  }

  const swA = new L2EthernetSwitch();
  const swB = new L2EthernetSwitch();
  const p2pA = new BrowserP2PBridge({
    ethSwitch: swA,
    peerId: 'tabA0001',
    displayName: 'Tab A',
    BroadcastChannelImpl: MockBC,
    RTCPeerConnectionImpl: SpyRTC,
  });
  const p2pB = new BrowserP2PBridge({
    ethSwitch: swB,
    peerId: 'tabB0002',
    displayName: 'Tab B',
    BroadcastChannelImpl: MockBC,
    RTCPeerConnectionImpl: SpyRTC,
  });

  p2pA.start();
  p2pB.start();
  assert.equal(rtcConstructed, 0, 'start() must never instantiate RTCPeerConnection or trigger ICE/TURN');
  assert.equal(p2pA.snapshot().running, true);
  assert.equal(p2pB.snapshot().running, true);
  assert.equal(p2pA.snapshot().peers.length, 1);
  assert.equal(p2pB.snapshot().peers.length, 1);

  // Explicit stop then restart re-peers immediately via initial hello-ack
  p2pB.stop();
  assert.equal(p2pB.snapshot().running, false);
  assert.equal(p2pA.snapshot().peers.length, 0);

  p2pB.start();
  assert.equal(p2pB.snapshot().running, true);
  assert.equal(p2pA.snapshot().peers.length, 1);
  assert.equal(p2pB.snapshot().peers.length, 1);
  assert.equal(rtcConstructed, 0);

  p2pA.stop();
  p2pB.stop();
});

test('routedLinkMode carries raw DDP and JSON ctrl over BroadcastChannel without attaching peer ports to L2EthernetSwitch', () => {
  const MockBC = createMockBroadcastChannelClass();
  const swA = new L2EthernetSwitch();
  const swB = new L2EthernetSwitch();
  const rxSwitchB = [];
  swA.attach('aftertalk', () => {});
  swB.attach('aftertalk', (f) => rxSwitchB.push(f));

  const rxDdpB = [];
  const rxCtrlB = [];
  const p2pA = new BrowserP2PBridge({
    ethSwitch: swA,
    peerId: 'aaaa1111aaaa1111',
    displayName: 'Tab A',
    zoneName: 'ZoneA',
    BroadcastChannelImpl: MockBC,
  });
  const p2pB = new BrowserP2PBridge({
    ethSwitch: swB,
    peerId: 'bbbb2222bbbb2222',
    displayName: 'Tab B',
    zoneName: 'ZoneB',
    BroadcastChannelImpl: MockBC,
  });

  p2pA.enableRoutedLinkMode({ onPeerDDP: () => {}, onPeerControl: () => {} });
  p2pB.enableRoutedLinkMode({
    onPeerDDP: (pid, bytes) => rxDdpB.push({ pid, bytes }),
    onPeerControl: (pid, bytes) => rxCtrlB.push({ pid, bytes }),
  });

  p2pA.start();
  p2pB.start();

  // Peers must NOT be attached as raw L2 switch ports in routedLinkMode (WASI AppleTalkRouter owns forwarding).
  assert.equal(swA.snapshot().ports.some((p) => p.startsWith('p2p:')), false);
  assert.equal(swB.snapshot().ports.some((p) => p.startsWith('p2p:')), false);
  assert.equal(p2pA.snapshot().peers.length, 1);
  assert.equal(p2pB.snapshot().peers.length, 1);

  // Send JSON control message and raw Long-Header DDP via sendPeerControl / sendPeerDDP
  const ctrlPayload = new TextEncoder().encode(JSON.stringify({ keepalive: {} }));
  const ddpPayload = new Uint8Array(18);
  ddpPayload[0] = 0x00; ddpPayload[1] = 18;
  ddpPayload[4] = 0x00; ddpPayload[5] = 100;
  ddpPayload[6] = 0x00; ddpPayload[7] = 100;
  ddpPayload[8] = 5; ddpPayload[9] = 4;
  ddpPayload[10] = 4; ddpPayload[11] = 128;
  ddpPayload[12] = 4; // AEP Echo

  assert.equal(p2pA.sendPeerControl('bbbb2222bbbb2222', ctrlPayload), true);
  assert.equal(p2pA.sendPeerDDP('bbbb2222bbbb2222', ddpPayload), true);

  assert.equal(rxCtrlB.length, 1);
  assert.equal(rxCtrlB[0].pid, 'aaaa1111aaaa1111');
  assert.deepEqual(rxCtrlB[0].bytes, ctrlPayload);
  assert.equal(rxDdpB.length, 1);
  assert.equal(rxDdpB[0].pid, 'aaaa1111aaaa1111');
  assert.deepEqual(rxDdpB[0].bytes, ddpPayload);
  assert.equal(rxSwitchB.length, 0, 'routedLinkMode must never inject raw frames directly onto L2EthernetSwitch');

  p2pA.stop();
  p2pB.stop();
});
