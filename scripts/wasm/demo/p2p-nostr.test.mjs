// p2p-nostr.test.mjs
// Cross-language golden-vector and Nostr + WebRTC DataChannel unit tests for
// `p2p-crypto.mjs`, `p2p-nostr.mjs`, and `p2p-bridge.mjs` (100% offline, zero Wisp!).
//
// Run with:
//   node --test scripts/wasm/demo/p2p-nostr.test.mjs

import test from 'node:test';
import assert from 'node:assert/strict';
import {
  DIRECTORY_TOPIC_HASH,
  P2P_PROTOCOL_VERSION,
  buildSignedNostrEvent,
  createDirectoryCard,
  createInboxMessage,
  deriveNodeIdentity,
  fingerprintForPeerID,
  inboxTag,
  keyCardTag,
  openDirectoryCard,
  openInboxMessage,
  openPairwiseSignal,
  pairwiseTopicHash,
  sealPairwiseSignal,
  signPairwiseSignal,
  verifyNostrEvent,
} from './p2p-crypto.mjs';
import { base64ToBytes, bytesToBase64, newSessionKeyPair, sealFrame, sealKeyCard, signMessage, utf8, xwing } from './crypto/hybrid.mjs';
import { NostrRelayPool } from './p2p-nostr.mjs';
import {
  BrowserP2PBridge,
  extractRawDDPFromEtherTalkFrame,
  wrapRawDDPInEtherTalkFrame,
} from './p2p-bridge.mjs';
import { L2EthernetSwitch } from './l2-switch.mjs';

/** In-memory mock NIP-01 Nostr relay (supports REQ, EVENT, CLOSE, retained kind 30078). */
function createMockNostrRelayFactory() {
  const relaysByUrl = new Map();
  function getHub(url) {
    if (!relaysByUrl.has(url)) {
      relaysByUrl.set(url, { sockets: new Set(), retained: [] });
    }
    return relaysByUrl.get(url);
  }

  class MockNostrWebSocket {
    constructor(url) {
      this.url = url;
      this.readyState = 0;
      this.subs = new Map(); // subId -> filter
      this.onopen = null;
      this.onmessage = null;
      this.onerror = null;
      this.onclose = null;
      this._hub = getHub(url);
      this._hub.sockets.add(this);
      queueMicrotask(() => {
        if (this.readyState !== 0) return;
        this.readyState = 1;
        this.onopen?.();
      });
    }
    send(raw) {
      if (this.readyState !== 1) return;
      const frame = JSON.parse(raw);
      if (frame[0] === 'REQ') {
        const [, subId, filter] = frame;
        this.subs.set(subId, filter);
        for (const ev of this._hub.retained) {
          if (this._matches(filter, ev)) {
            queueMicrotask(() => this.onmessage?.({ data: JSON.stringify(['EVENT', subId, ev]) }));
          }
        }
      } else if (frame[0] === 'CLOSE') {
        this.subs.delete(frame[1]);
      } else if (frame[0] === 'EVENT') {
        const ev = frame[1];
        assert.equal(verifyNostrEvent(ev), true, 'Every published NIP-01 Nostr event MUST have valid BIP-340 signature');
        const accepted = !this._hub.refuses;
        if (!this._hub.isSilent) queueMicrotask(() => this.onmessage?.({ data: JSON.stringify(['OK', ev.id, accepted, accepted ? '' : 'blocked: ']) }));
        if (!accepted) return;
        if (ev.kind >= 30000 && ev.kind < 40000) {
          // NIP-01: an addressable event replaces the one with the same author, kind and `d` tag.
          const address = (e) => [e.pubkey, e.kind, e.tags.find((t) => t[0] === 'd')?.[1]].join();
          this._hub.retained = this._hub.retained.filter((old) => address(old) !== address(ev));
          this._hub.retained.push(ev);
        }
        for (const sock of this._hub.sockets) {
          if (sock.readyState !== 1) continue;
          for (const [subId, filter] of sock.subs.entries()) {
            if (this._matches(filter, ev)) {
              queueMicrotask(() => sock.onmessage?.({ data: JSON.stringify(['EVENT', subId, ev]) }));
            }
          }
        }
      }
    }
    _matches(filter, ev) {
      if (filter.kinds && !filter.kinds.includes(ev.kind)) return false;
      if (filter.since && ev.created_at < filter.since) return false;
      if (filter['#t']) {
        const evTags = (ev.tags || []).filter((t) => t[0] === 't').map((t) => t[1]);
        if (!filter['#t'].some((t) => evTags.includes(t))) return false;
      }
      return true;
    }
    close() {
      this.readyState = 3;
      this._hub.sockets.delete(this);
      this.onclose?.();
    }
  }

  return { MockNostrWebSocket, relaysByUrl };
}

/** Paired mock RTCPeerConnection supporting multiple DataChannels (`ddp` + `ctrl`). */
function createMockRTCClass() {
  const bySdp = new Map();
  return class MockRTCPeerConnection {
    constructor() {
      this.signalingState = 'stable';
      this.iceGatheringState = 'complete';
      this.connectionState = 'new';
      this.localDescription = null;
      this.remoteDescription = null;
      this.ondatachannel = null;
      this.onconnectionstatechange = null;
      this._channels = new Map();
      this._peer = null;
    }
    createDataChannel(label) {
      const dc = {
        label,
        binaryType: 'arraybuffer',
        readyState: 'connecting',
        onopen: null,
        onmessage: null,
        onclose: null,
        send: (data) => {
          const remote = this._peer?._channels.get(label);
          if (remote && remote.readyState === 'open') {
            const cloned = data instanceof Uint8Array ? data.slice() : data;
            queueMicrotask(() => remote.onmessage?.({ data: cloned }));
          }
        },
        close: () => {
          dc.readyState = 'closed';
          dc.onclose?.();
        },
      };
      this._channels.set(label, dc);
      return dc;
    }
    async createOffer() {
      return { type: 'offer', sdp: `v=0\r\no=- ${Math.random()} 2 IN IP4 127.0.0.1\r\nm=application 9 UDP/DTLS/SCTP webrtc-datachannel\r\n` };
    }
    async createAnswer() {
      return { type: 'answer', sdp: `v=0\r\no=- ${Math.random()} 2 IN IP4 127.0.0.1\r\nm=application 9 UDP/DTLS/SCTP webrtc-datachannel\r\n` };
    }
    async setLocalDescription(desc) {
      this.localDescription = desc;
      this.signalingState = desc.type === 'offer' ? 'have-local-offer' : 'stable';
      bySdp.set(desc.sdp, this);
    }
    async setRemoteDescription(desc) {
      this.remoteDescription = desc;
      const other = bySdp.get(desc.sdp);
      if (!other) return;
      this._peer = other;
      other._peer = this;
      if (desc.type === 'offer') {
        for (const [label] of other._channels.entries()) {
          const remoteDc = {
            label,
            binaryType: 'arraybuffer',
            readyState: 'connecting',
            onopen: null,
            onmessage: null,
            onclose: null,
            send: (data) => {
              const peerDc = other._channels.get(label);
              if (peerDc && peerDc.readyState === 'open') {
                const cloned = data instanceof Uint8Array ? data.slice() : data;
                queueMicrotask(() => peerDc.onmessage?.({ data: cloned }));
              }
            },
            close: () => {
              remoteDc.readyState = 'closed';
              remoteDc.onclose?.();
            },
          };
          this._channels.set(label, remoteDc);
          this.ondatachannel?.({ channel: remoteDc });
        }
      } else if (desc.type === 'answer') {
        this.connectionState = 'connected';
        other.connectionState = 'connected';
        for (const dc of this._channels.values()) {
          dc.readyState = 'open';
          queueMicrotask(() => dc.onopen?.());
        }
        for (const dc of other._channels.values()) {
          dc.readyState = 'open';
          queueMicrotask(() => dc.onopen?.());
        }
      }
    }
    close() {
      this.connectionState = 'closed';
      for (const dc of this._channels.values()) dc.readyState = 'closed';
    }
  };
}

// ---------------------------------------------------------------------------
// 1. Cross-Language Golden Vectors (Byte-for-Byte Match with Native Swift)
// ---------------------------------------------------------------------------

function seededIdentity(byte) {
  return deriveNodeIdentity(new Uint8Array(32).fill(byte));
}

test('an identity matches the one of the native build', () => {
  const alice = seededIdentity(7);
  // The same values are in Tests/AppleTalkP2PTests/AppleTalkP2PTests.swift.
  assert.equal(alice.peerID, '2906c0c1af3820f658a56acfa75c0c00891c669ad8ea68ad64adcfb025cf42f2');
  assert.equal(alice.peerCode, 'aft1qy5sdsxp4uuzpajc544vlf6upsqgj8rxntvw569dvjkulvp9eap0ycd95my');
  assert.equal(alice.fingerprint, 'BBE8-1F10');
  assert.equal(fingerprintForPeerID(alice.peerID), 'BBE8-1F10');
  assert.equal(alice.defaultVirtualNetwork, 44559);
});

// ---------------------------------------------------------------------------
// 2. NostrRelayPool Deduplication & Offline Mode
// ---------------------------------------------------------------------------

test('NostrRelayPool deduplicates events across multiple relays and respects disabled mode', async () => {
  const { MockNostrWebSocket } = createMockNostrRelayFactory();
  const received = [];
  const poolA = new NostrRelayPool({
    relays: ['ws://mock-1.local', 'ws://mock-2.local'],
    WebSocketImpl: MockNostrWebSocket,
  });
  const poolB = new NostrRelayPool({
    relays: ['ws://mock-1.local', 'ws://mock-2.local'],
    WebSocketImpl: MockNostrWebSocket,
    onEvent: (ev) => received.push(ev),
  });

  poolA.start();
  poolB.start();
  poolB.subscribe(DIRECTORY_TOPIC_HASH, null);
  await new Promise((r) => setTimeout(r, 20));

  assert.equal(poolA.connectedRelayCount(), 2);
  assert.equal(poolB.connectedRelayCount(), 2);

  poolA.publish(DIRECTORY_TOPIC_HASH, '{"hello":"dedup"}', true);
  await new Promise((r) => setTimeout(r, 20));
  assert.equal(received.length, 1, 'Multi-relay event must be deduplicated by Nostr event ID');

  // Offline / disabled pool opens zero WebSockets
  let constructed = 0;
  class SpyWS { constructor() { constructed++; } }
  const offlinePool = new NostrRelayPool({ disabled: true, WebSocketImpl: SpyWS });
  offlinePool.start();
  assert.equal(constructed, 0);
  assert.equal(offlinePool.connectedRelayCount(), 0);

  poolA.stop();
  poolB.stop();
  offlinePool.stop();
});

// ---------------------------------------------------------------------------
// 3. Full BrowserP2PBridge Over Mock Nostr + WebRTC DataChannel (ZERO Wisp!)
// ---------------------------------------------------------------------------

/** Waits until `condition` holds, at most 10 s, however slow the pure-JS cryptography is. */
async function until(condition) {
  const deadline = Date.now() + 10_000;
  while (!condition() && Date.now() < deadline) await new Promise((r) => setTimeout(r, 5));
}

test('a subscription that a relay ends is opened again, with growing pauses', async () => {
  const opened = [];
  let finish;
  const done = new Promise((resolve) => { finish = resolve; });
  class ClosingWebSocket {
    constructor() {
      this.readyState = 1;
      queueMicrotask(() => this.onopen?.());
    }
    send(raw) {
      const [type, subId] = JSON.parse(raw);
      if (type !== 'REQ') return;
      opened.push(subId);
      if (opened.length === 4) finish();
      // Twice: the second must not lead to another subscription.
      for (let i = 0; i < 2; i++) {
        queueMicrotask(() => this.onmessage?.({ data: `\n ${JSON.stringify(['CLOSED', subId, 'error: too many'], null, 10)}` }));
      }
    }
    close() {}
  }
  const pool = new NostrRelayPool({
    relays: ['wss://relay.test'], WebSocketImpl: ClosingWebSocket, resubscribePauseMs: 20,
  });
  const start = performance.now();
  pool.subscribe('a-topic');
  pool.start();
  // The pool's own timers don't keep the test alive.
  const timer = setTimeout(() => {}, 30_000);
  await done;
  clearTimeout(timer);
  assert.deepEqual(opened, Array(4).fill('aft-a-topic'));
  assert.ok(performance.now() - start >= 130);
  pool.stop();
});

test('BrowserP2PBridge discovers Directory, exchanges Trust Inbox, negotiates WebRTC DataChannel, and bridges raw DDP', async () => {
  const { MockNostrWebSocket } = createMockNostrRelayFactory();
  const MockRTC = createMockRTCClass();

  const swA = new L2EthernetSwitch();
  const swB = new L2EthernetSwitch();
  const rxOnB = [];
  swA.attach('aftertalk', () => {});
  swB.attach('aftertalk', (frame) => rxOnB.push(frame));

  const idA = deriveNodeIdentity(new Uint8Array(32).fill(0x41));
  const idB = deriveNodeIdentity(new Uint8Array(32).fill(0x42));
  const inboxB = [];

  const bridgeA = new BrowserP2PBridge({
    ethSwitch: swA,
    identity: idA,
    displayName: 'Browser Alice',
    zoneName: 'AliceZone',
    visibility: 'unlisted', // Hidden mode MUST NOT publish to Directory!
    relays: ['ws://mock-nostr.local'],
    powDifficulty: 4,
    BroadcastChannelImpl: null,
    RTCPeerConnectionImpl: MockRTC,
    WebSocketImpl: MockNostrWebSocket,
    iceServers: [],
  });
  const bridgeB = new BrowserP2PBridge({
    ethSwitch: swB,
    identity: idB,
    displayName: 'Browser Bob',
    zoneName: 'BobZone',
    visibility: 'public',
    relays: ['ws://mock-nostr.local'],
    powDifficulty: 4,
    BroadcastChannelImpl: null,
    RTCPeerConnectionImpl: MockRTC,
    WebSocketImpl: MockNostrWebSocket,
    iceServers: [],
    onInboxMessage: (msg) => {
      inboxB.push(msg);
      if (msg.kind === 'public_hello') {
        void bridgeB.handleAction({
          action: 'accept_public_guest',
          peerID: msg.fromPeerID,
          displayName: msg.displayName,
        });
      }
    },
  });

  bridgeA.start();
  bridgeB.start();
  await new Promise((r) => setTimeout(r, 40));
  await until(() => bridgeA.snapshot().directoryPeers.length > 0);

  // Unlisted Alice MUST NOT appear in Bob's Directory; Public Bob MUST appear in Alice's Directory!
  assert.equal(bridgeB.snapshot().directoryPeers.length, 0, 'Unlisted peer must not publish Directory card');
  assert.equal(bridgeA.snapshot().directoryPeers.length, 1);
  assert.equal(bridgeA.snapshot().directoryPeers[0].peerID, idB.peerID);
  assert.equal(bridgeA.snapshot().directoryPeers[0].displayName, 'Browser Bob');

  // Alice connects to Public Bob over Nostr Inbox + Pairwise WebRTC DataChannel (zero copy/paste!)
  await bridgeA.handleAction({
    action: 'connect_public_guest',
    peerID: idB.peerID,
    displayName: 'Browser Bob',
  });
  await new Promise((r) => setTimeout(r, 80));
  await until(() => bridgeA.snapshot().peers.length > 0 && bridgeB.snapshot().peers.length > 0);

  assert.equal(inboxB.length, 1);
  assert.equal(inboxB[0].kind, 'public_hello');
  assert.equal(bridgeA.snapshot().peers.length, 1);
  assert.equal(bridgeB.snapshot().peers.length, 1);
  assert.equal(bridgeA.snapshot().peers[0].transport, 'webrtc');

  // Send an EtherTalk Phase 2 DDP frame on swA -> extracted to raw DDP -> WebRTC -> wrapped back on swB!
  const rawDdp = new Uint8Array(20);
  rawDdp[0] = 0x00; rawDdp[1] = 20; // length = 20
  rawDdp[4] = 0x00; rawDdp[5] = 0x00; // dstNet = 0
  rawDdp[6] = 0xaa; rawDdp[7] = 0x01; // srcNet
  rawDdp[8] = 0xff; // dstNode = broadcast
  rawDdp[9] = 0x05; // srcNode = 5
  rawDdp[10] = 2; rawDdp[11] = 2; // NBP socket
  rawDdp[12] = 2; // DDP NBP
  rawDdp.set([0x21, 0x01, 0xaa, 0xbb, 0xcc, 0xdd, 0xee], 13);

  const ethOut = wrapRawDDPInEtherTalkFrame(
    rawDdp,
    new Uint8Array([0x09, 0x00, 0x07, 0xff, 0xff, 0xff]),
    new Uint8Array([0x02, 0xaf, 0x7a, 0x00, 0x00, 0x01]),
  );
  swA.send('aftertalk', ethOut);
  await new Promise((r) => setTimeout(r, 40));
  await until(() => rxOnB.length > 0);

  assert.equal(rxOnB.length, 1, 'EtherTalk DDP frame must traverse WebRTC DataChannel to peer switch');
  const extracted = extractRawDDPFromEtherTalkFrame(rxOnB[0]);
  assert.deepEqual(extracted, rawDdp);

  bridgeA.stop();
  bridgeB.stop();
});

// ---------------------------------------------------------------------------
// 4. Forged, Replayed and Excess Signaling (`docs/P2P_PROTOCOL.md` §2.4, §3)
// ---------------------------------------------------------------------------

function makeBridge(identity, MockNostrWebSocket, extra = {}) {
  return new BrowserP2PBridge({
    ethSwitch: new L2EthernetSwitch(),
    identity,
    visibility: 'unlisted',
    relays: ['ws://mock-nostr.local'],
    powDifficulty: 4,
    BroadcastChannelImpl: null,
    WebSocketImpl: MockNostrWebSocket,
    iceServers: [],
    ...extra,
  });
}

const seconds = () => Math.floor(Date.now() / 1000);

/** Changes one byte near the end of a base64 text. */
function damage(content) {
  const bytes = base64ToBytes(content);
  bytes[bytes.length - 3] ^= 1;
  return bytesToBase64(bytes);
}

test('a Directory card needs a signature, a timestamp and proof of work', async () => {
  const identity = seededIdentity(1);
  const now = 1_800_000_000;
  const make = (extra = {}) => createDirectoryCard({ identity, displayName: 'A', powDifficulty: 8, nowSeconds: now, ...extra });
  const card = await make();
  const opened = openDirectoryCard(card, { minPowDifficulty: 8, nowSeconds: now });
  assert.equal(opened.sender.peerID, identity.peerID);
  assert.equal(opened.card.displayName, 'A');
  assert.equal(openDirectoryCard(damage(card), { nowSeconds: now }), null);
  assert.equal(openDirectoryCard(card, { minPowDifficulty: 40, nowSeconds: now }), null);
  assert.equal(openDirectoryCard(card, { nowSeconds: now + 301 }), null);
  assert.equal(openDirectoryCard(card, { nowSeconds: now - 301 }), null);
  assert.equal(openDirectoryCard(await make({ nowSeconds: NaN }), { nowSeconds: now }), null);
  assert.equal(openDirectoryCard('not a card'), null);
  // A limit that falls inside an emoji must not leave half of it, which Swift would refuse.
  const long = openDirectoryCard(await make({ displayName: '😀'.repeat(60) }), { nowSeconds: now });
  assert.equal(long.card.displayName, '😀'.repeat(48));
});

test('an inbox message is valid only for its recipient, within its lifetime and unchanged', async () => {
  const [alice, bob, eve] = [1, 2, 3].map(seededIdentity);
  const now = 1_800_000_000;
  const make = (extra = {}) => createInboxMessage({
    kind: 'trust_accepted', identity: alice, recipient: bob.keys.publicKeys, displayName: 'A', zoneName: 'B', nowSeconds: now, ...extra,
  });
  const open = (content, options = {}, identity = bob) => openInboxMessage(content, identity, { nowSeconds: now, ...options });

  const content = await make({ kind: 'trust_request', note: 'Grüße', inviteToken: 'tok', viaDirectory: true, powDifficulty: 8 });
  const { message, sender } = await open(content, { minPowDifficulty: 8 });
  assert.equal(sender.peerID, alice.peerID);
  assert.deepEqual(message, {
    kind: 'trust_request', fromPeerID: alice.peerID, protocolVersion: P2P_PROTOCOL_VERSION, displayName: 'A', zoneName: 'B',
    note: 'Grüße', inviteToken: 'tok', viaDirectory: true, timestamp: now, isFresh: true,
  });
  assert.equal(await open(content, {}, eve), null);
  assert.equal(await open(damage(content)), null);
  assert.equal(await open(await make(), { nowSeconds: now + 8 * 24 * 3600 }), null);
  assert.equal(await open(await make(), { nowSeconds: now - 301 }), null);
  assert.equal((await open(await make(), { nowSeconds: now + 301 })).message.isFresh, false);
  assert.equal(await open(await make({ kind: 'public_hello', powDifficulty: 0 }), { nowSeconds: now + 301 }), null);
  // Neither a hello nor an invite token is free of proof of work.
  for (const extra of [{ kind: 'public_hello' }, { kind: 'trust_request', inviteToken: 'guess' }]) {
    assert.ok(await open(await make({ ...extra, powDifficulty: 8 }), { minPowDifficulty: 8 }));
    assert.equal(await open(await make({ ...extra, powDifficulty: 0 }), { minPowDifficulty: 30 }), null);
  }

  // Bob passes Alice's signed message on to Eve: it names Bob, so Eve refuses it.
  const label = 'aftertalk.inbox.v2';
  const { frame } = await signMessage({
    payload: utf8(JSON.stringify({ version: P2P_PROTOCOL_VERSION, kind: 'trust_accepted', timestamp: now })),
    label, sender: alice.keys, recipientID: bob.keys.publicKeys.id, includesKeys: true,
  });
  assert.equal(await open(bytesToBase64(await sealFrame(frame, label, eve.keys.publicKeys)), {}, eve), null);
});

test('a pairwise signal is valid only between its two peers', async () => {
  const [alice, bob, eve] = [1, 2, 3].map(seededIdentity);
  const signed = await signPairwiseSignal(
    { kind: 'offer', sessionNonce: 'n', sdp: 'v=0', keyExchange: new Uint8Array([1, 2]) }, alice, bob.keys.publicKeys,
  );
  const content = await sealPairwiseSignal(signed, bob.keys.publicKeys);
  const opened = await openPairwiseSignal(content, bob, alice.keys.publicKeys);
  assert.deepEqual(opened.signal.keyExchange, new Uint8Array([1, 2]));
  assert.deepEqual(opened.hash, signed.hash);
  assert.equal(await openPairwiseSignal(content, bob, eve.keys.publicKeys), null);
  assert.equal(await openPairwiseSignal(content, eve, alice.keys.publicKeys), null);
  assert.equal(await openPairwiseSignal(content, bob, alice.keys.publicKeys, { nowSeconds: seconds() + 302 }), null);
  const passedOn = await sealPairwiseSignal(signed, eve.keys.publicKeys);
  assert.equal(await openPairwiseSignal(passedOn, eve, alice.keys.publicKeys), null);
});

test('a forged event does not suppress the real event with the same id', () => {
  const sockets = [];
  class FakeSocket { constructor() { this.readyState = 1; sockets.push(this); } send() {} close() {} }
  const received = [];
  const pool = new NostrRelayPool({ relays: ['ws://one.local'], WebSocketImpl: FakeSocket, onEvent: (ev) => received.push(ev.content) });
  pool.start();
  sockets[0].onopen();
  const { event } = buildSignedNostrEvent({
    secretKey32: new Uint8Array(32).fill(7), kind: 20000, topicTag: 'topic', content: 'real "quoted"\n\u0001 text',
  });
  const deliver = (ev) => sockets[0].onmessage({ data: JSON.stringify(['EVENT', 'sub', ev]) });
  deliver({ ...event, content: 'forged' });
  deliver({ ...event, sig: '00'.repeat(64) });
  assert.deepEqual(received, []);
  deliver(event);
  deliver(event);
  assert.deepEqual(received, [event.content]);
  pool.stop();
});

test('a stored inbox message is handled once, also after a restart', async () => {
  const { MockNostrWebSocket } = createMockNostrRelayFactory();
  const alice = seededIdentity(1);
  const bob = seededIdentity(2);
  const items = new Map();
  const storage = { getItem: (k) => items.get(k) ?? null, setItem: (k, v) => items.set(k, v) };
  const now = seconds();
  const seal = (kind, nowSeconds) => createInboxMessage({
    kind, identity: alice, recipient: bob.keys.publicKeys, displayName: 'A', powDifficulty: 4, nowSeconds,
  });
  const revoked = await seal('trust_revoked', now - 60);
  const accepted = await seal('trust_accepted', now);
  for (const expected of [['trust_revoked', 'trust_accepted'], []]) {
    const got = [];
    const bridge = makeBridge(bob, MockNostrWebSocket, { storage, onInboxMessage: (m) => got.push(m.kind) });
    bridge.start();
    bridge._registerPairwisePeer(alice.peerID, 'A', false);
    for (const content of [revoked, accepted, revoked, accepted]) await bridge._handleInboxEvent(content);
    assert.deepEqual(got, expected);
    bridge.stop();
  }
});

test('answers of unknown peers are handled once, but not saved', async () => {
  const { MockNostrWebSocket } = createMockNostrRelayFactory();
  const bob = seededIdentity(2);
  let writes = 0;
  const storage = { getItem: () => null, setItem: (key) => { if (key === bridge._inboxMarksKey) writes += 1; } };
  const got = [];
  const bridge = makeBridge(bob, MockNostrWebSocket, { storage, onInboxMessage: (m) => got.push(m.kind) });
  bridge.start();
  const revoked = await createInboxMessage({
    kind: 'trust_revoked', identity: seededIdentity(3), recipient: bob.keys.publicKeys, displayName: 'A', powDifficulty: 4,
    nowSeconds: seconds(),
  });
  for (const content of [revoked, revoked]) await bridge._handleInboxEvent(content);
  assert.deepEqual(got, ['trust_revoked']);
  assert.equal(writes, 0);
  bridge.stop();
});

/** A bridge that knows `peer`, and `send`, which delivers a signal as if `peer` had sent it. */
function makePairedBridge(identity, peer, extra = {}) {
  const { MockNostrWebSocket } = createMockNostrRelayFactory();
  const bridge = makeBridge(identity, MockNostrWebSocket, { RTCPeerConnectionImpl: createMockRTCClass(), storage: null, ...extra });
  bridge.start();
  bridge._rememberKeys(peer.keys.publicKeys);
  bridge._registerPairwisePeer(peer.peerID, 'Peer', false);
  const deliver = (content) => bridge._handlePairwiseEvent({ peerID: peer.peerID }, content);
  const send = async ({ timestamp = seconds(), version, ...fields }) => {
    const signed = await signPairwiseSignal(
      { sdp: 'v=0', keyExchange: newSessionKeyPair().publicKey, ...fields }, peer, identity.keys.publicKeys, { nowSeconds: timestamp, version },
    );
    const content = await sealPairwiseSignal(signed, identity.keys.publicKeys);
    await deliver(content);
    return content;
  };
  return { bridge, send, deliver, session: () => bridge._webrtcSessions.get(peer.peerID) };
}

test('expired and replayed pairwise signals are ignored and bye needs the session nonce', async () => {
  const { bridge, send, deliver, session } = makePairedBridge(seededIdentity(2), seededIdentity(1));
  const nonce = () => session()?.sessionNonce;

  await send({ kind: 'offer', sessionNonce: 'old', timestamp: seconds() - 301 });
  await send({ kind: 'offer', sessionNonce: 'none', timestamp: NaN });
  await send({ kind: 'offer', sessionNonce: 'keyless', keyExchange: null });
  assert.equal(nonce(), undefined);
  const first = await send({ kind: 'offer', sessionNonce: 'one' });
  await send({ kind: 'offer', sessionNonce: 'two' });
  assert.equal(nonce(), 'two');
  await deliver(first);
  assert.equal(nonce(), 'two', 'a replayed offer must not replace the session');
  await send({ kind: 'bye', sessionNonce: 'one' });
  assert.equal(nonce(), 'two', 'a bye for an earlier session must be ignored');
  await send({ kind: 'bye', sessionNonce: 'two' });
  assert.equal(nonce(), undefined);
  assert.equal(bridge._reconnects.size, 0);
  await send({ kind: 'offer', sessionNonce: 'three', keyExchange: new Uint8Array(1216).fill(255) });
  assert.equal(nonce(), undefined, 'an invalid key ends the session');
  bridge.stop();
});

test('only the answer to this offer completes a connection', async () => {
  const { bridge, send, session } = makePairedBridge(seededIdentity(2), seededIdentity(1));
  const peerID = seededIdentity(1).peerID;
  await bridge.initiateWebRTCConnection(peerID, 'P', false);
  const { sessionNonce, offer, offerKey } = session();
  const { cipherText } = xwing.encapsulate(offerKey.publicKey);
  await send({ kind: 'answer', sessionNonce, keyExchange: cipherText, offerHash: new Uint8Array(32) });
  await send({ kind: 'answer', sessionNonce, keyExchange: cipherText });
  await send({ kind: 'answer', sessionNonce, keyExchange: new Uint8Array(3), offerHash: offer.hash });
  assert.equal(session().answered, false);
  await send({ kind: 'answer', sessionNonce, keyExchange: cipherText, offerHash: offer.hash });
  assert.equal(session().answered, true);
  bridge.stop();
});

test('a request to a peer known only by its code waits for its key card and for a relay', async () => {
  const { MockNostrWebSocket } = createMockNostrRelayFactory();
  const [alice, bob, eve] = [1, 2, 3].map(seededIdentity);
  const items = new Map();
  const storage = { getItem: (k) => items.get(k) ?? null, setItem: (k, v) => items.set(k, v) };
  const got = [];
  const bridge = makeBridge(alice, MockNostrWebSocket, { storage, onInboxMessage: (m) => got.push(m.kind) });
  bridge.start();
  await bridge.handleAction({ action: 'send_trust_request', peerID: bob.peerID, displayName: 'Bob' });
  await until(() => bridge.nostrPool.connectedRelayCount() > 0);
  assert.deepEqual(got, []);
  // Anybody can publish to the topic.
  await bridge._handleNostrEvent({ topicTag: keyCardTag(bob.peerID), content: await sealKeyCard(eve.keys.publicKeys) });
  assert.equal(bridge._knownKeys.size, 0);

  const received = [];
  const other = makeBridge(bob, MockNostrWebSocket, { storage: null, onInboxMessage: (m) => received.push(m) });
  other.start();
  await until(() => received.length > 0);
  assert.equal(received[0].kind, 'trust_request');
  assert.equal(received[0].fromPeerID, alice.peerID);
  assert.deepEqual(got, ['trust_request_sent']);
  assert.equal(bridge._keyRequests.size, 0);
  // Bob has not accepted, so he must not be able to connect, not even as a guest.
  assert.equal(bridge._pairwisePeers.size, 0);
  await bridge.handleAction({ action: 'connect_trusted', peerID: bob.peerID });
  other.stop();
  bridge.stop();

  // The keys of a trusted peer survive a restart.
  assert.ok(makeBridge(alice, MockNostrWebSocket, { storage })._knownKeys.has(bob.peerID));
});

test('a cancelled request is not sent when the keys arrive', async () => {
  const { MockNostrWebSocket } = createMockNostrRelayFactory();
  const [alice, bob] = [1, 2].map(seededIdentity);
  const got = [];
  const bridge = makeBridge(alice, MockNostrWebSocket, { onInboxMessage: (m) => got.push(m.kind) });
  bridge.start();
  await until(() => bridge.nostrPool.connectedRelayCount() > 0);
  await bridge.handleAction({ action: 'send_trust_request', peerID: bob.peerID });
  assert.equal(bridge._keyRequests.size, 1);
  await bridge.handleAction({ action: 'cancel_request', peerID: bob.peerID });
  assert.equal(bridge._keyRequests.size, 0);
  bridge._rememberKeys(bob.keys.publicKeys);
  await new Promise((r) => setTimeout(r, 50));
  assert.deepEqual(got, []);
  bridge.stop();
});

test('a request made without a relay goes out once one connects', async () => {
  const { MockNostrWebSocket } = createMockNostrRelayFactory();
  const [alice, bob] = [1, 2].map(seededIdentity);
  const got = [];
  const bridge = makeBridge(alice, MockNostrWebSocket, { onInboxMessage: (m) => got.push(m.kind) });
  bridge._rememberKeys(bob.keys.publicKeys);
  bridge.start();
  await bridge.handleAction({ action: 'send_trust_request', peerID: bob.peerID });
  assert.deepEqual(got, []);
  await until(() => got.length > 0);
  assert.deepEqual(got, ['trust_request_sent']);
  bridge.stop();
});

test('an approval and a revocation made without a relay go out once one connects', async () => {
  for (const [action, kind] of [['approve_request', 'trust_accepted'], ['revoke_peer', 'trust_revoked']]) {
    const { MockNostrWebSocket } = createMockNostrRelayFactory();
    const [alice, bob] = [1, 2].map(seededIdentity);
    const [got, received] = [[], []];
    const other = makeBridge(bob, MockNostrWebSocket, { onInboxMessage: (m) => received.push(m.kind) });
    other.start();
    await until(() => other.nostrPool.connectedRelayCount() > 0);
    const bridge = makeBridge(alice, MockNostrWebSocket, {
      RTCPeerConnectionImpl: createMockRTCClass(), onInboxMessage: (m) => got.push(m.kind),
    });
    bridge._rememberKeys(bob.keys.publicKeys);
    bridge.start();
    await bridge.handleAction({ action, peerID: bob.peerID, displayName: 'Bob', notify: 'true' });
    assert.deepEqual(got, []);
    await until(() => received.length > 0);
    assert.deepEqual(received, [kind]);
    await until(() => got.length > 0);
    assert.deepEqual(got, [`${kind}_sent`]);
    assert.equal(bridge._waitingActions.size, 0);
    assert.equal(bridge._pairwisePeers.has(bob.peerID), action === 'approve_request');
    bridge.stop();
    other.stop();
  }
});

test('a peer revoked while its approval waits for the relay is not connected', async () => {
  const { MockNostrWebSocket, relaysByUrl } = createMockNostrRelayFactory();
  const [alice, bob] = [1, 2].map(seededIdentity);
  const bridge = makeBridge(alice, MockNostrWebSocket, { RTCPeerConnectionImpl: createMockRTCClass() });
  bridge._rememberKeys(bob.keys.publicKeys);
  bridge.start();
  await until(() => bridge.nostrPool.connectedRelayCount() > 0);
  for (const hub of relaysByUrl.values()) hub.isSilent = true;
  const approval = bridge.handleAction({ action: 'approve_request', peerID: bob.peerID, displayName: 'Bob' });
  await until(() => bridge.nostrPool._confirmations.size > 0);
  for (const hub of relaysByUrl.values()) hub.isSilent = false;
  await bridge.handleAction({ action: 'revoke_peer', peerID: bob.peerID, notify: 'true' });
  for (const waiting of bridge.nostrPool._confirmations.values()) waiting.settle(false);
  await approval;
  assert.equal(bridge._webrtcSessions.size, 0);
  assert.equal(bridge._pairwisePeers.has(bob.peerID), false);
  assert.equal(bridge._waitingActions.size, 0);
  bridge.stop();
});

test('an approval that every relay refuses is sent again later', async () => {
  const { MockNostrWebSocket, relaysByUrl } = createMockNostrRelayFactory();
  const [alice, bob] = [1, 2].map(seededIdentity);
  const got = [];
  const bridge = makeBridge(alice, MockNostrWebSocket, {
    RTCPeerConnectionImpl: createMockRTCClass(), onInboxMessage: (m) => got.push(m.kind),
  });
  bridge._rememberKeys(bob.keys.publicKeys);
  bridge.start();
  await until(() => bridge.nostrPool.connectedRelayCount() > 0);
  for (const hub of relaysByUrl.values()) hub.refuses = true;
  await bridge.handleAction({ action: 'approve_request', peerID: bob.peerID, displayName: 'Bob' });
  assert.deepEqual(got, []);
  const waiting = bridge._waitingActions.get(bob.peerID);
  assert.equal(waiting.action, 'approve_request');

  for (const hub of relaysByUrl.values()) hub.refuses = false;
  bridge._relaysChanged();
  assert.equal(bridge._waitingActions.get(bob.peerID), waiting, 'not again at once');
  waiting.retryAt = 0;
  bridge._relaysChanged();
  await until(() => got.length > 0);
  assert.deepEqual(got, ['trust_accepted_sent']);
  assert.equal(bridge._waitingActions.size, 0);
  bridge.stop();
});

test('a trusted link starts when the keys come with another message than the key card', async () => {
  const { MockNostrWebSocket } = createMockNostrRelayFactory();
  const [alice, bob] = [1, 2].map(seededIdentity);
  const bridge = makeBridge(alice, MockNostrWebSocket, { storage: null, RTCPeerConnectionImpl: createMockRTCClass() });
  bridge.start();
  await bridge.handleAction({ action: 'connect_trusted', peerID: bob.peerID });
  assert.equal(bridge._webrtcSessions.size, 0);
  bridge._handleDirectoryCardEvent(await createDirectoryCard({
    identity: bob, displayName: 'B', zoneName: 'Z', note: '', accessMode: 'approval', services: [], powDifficulty: 4,
  }));
  await until(() => bridge._webrtcSessions.size > 0);
  assert.ok(bridge._webrtcSessions.has(bob.peerID));
  bridge.stop();
});

test('a peer that the user disconnected stays so until the user connects it', async () => {
  const peer = seededIdentity(1);
  const { bridge, send, session } = makePairedBridge(seededIdentity(2), peer);
  await bridge.handleAction({ action: 'connect_trusted', peerID: peer.peerID });
  assert.ok(session());
  let byes = 0;
  bridge._publishSignal = async () => { byes += 1; return true; };
  await bridge.handleAction({ action: 'disconnect_peer', peerID: peer.peerID, stay: 'true' });
  await until(() => byes === 1);
  await bridge.initiateWebRTCConnection(peer.peerID, 'P', false);
  assert.equal(session(), undefined);
  await send({ kind: 'offer', sessionNonce: 'again' });
  assert.equal(session(), undefined);
  assert.equal(byes, 2, 'the peer is told');
  await bridge.handleAction({ action: 'connect_trusted', peerID: peer.peerID });
  assert.ok(session());
  // Without the user's wish, for example when a link failed, the peer may come back.
  await bridge.handleAction({ action: 'disconnect_peer', peerID: peer.peerID, stay: 'false' });
  await send({ kind: 'offer', sessionNonce: 'back' });
  assert.equal(session()?.sessionNonce, 'back');
  bridge.stop();
});

test('an offer that no relay got, or nobody answered, is replaced', async () => {
  const peer = seededIdentity(1);
  const { bridge, session } = makePairedBridge(seededIdentity(2), peer);
  await until(() => bridge.nostrPool.connectedRelayCount() > 0);
  const { publish } = bridge.nostrPool;
  bridge.nostrPool.publish = () => ({ sentCount: 0 });
  await bridge.initiateWebRTCConnection(peer.peerID, 'P', false);
  const first = session();
  assert.equal(first.offerReachedRelay, false);
  bridge.nostrPool.publish = publish;
  bridge._replaceUnansweredOffers();
  await until(() => session()?.offer);
  assert.notEqual(session(), first);
  await until(() => session().offerReachedRelay);
  assert.equal(session().offerReachedRelay, true);

  const second = session();
  bridge._replaceUnansweredOffers();
  assert.equal(session(), second, 'a new offer gets its time');
  second.createdAtMs -= 61_000;
  bridge._replaceUnansweredOffers();
  assert.equal(session(), undefined);
  assert.equal(bridge._reconnects.get(peer.peerID).attempts, 1);
  bridge.stop();
});

test('strangers cannot make the page forget what a trusted peer sent', () => {
  const peer = seededIdentity(1);
  const { bridge } = makePairedBridge(seededIdentity(2), peer);
  const now = seconds();
  assert.equal(bridge._markInboxMessageHandled({ fromPeerID: peer.peerID, timestamp: now - 100 }, 'a'), true);
  for (let i = 0; i < 2100; i++) bridge._markInboxMessageHandled({ fromPeerID: `stranger ${i}`, timestamp: now }, 'b');
  assert.ok(bridge._inboxMarks.size <= 2000);
  assert.equal(bridge._markInboxMessageHandled({ fromPeerID: peer.peerID, timestamp: now - 100 }, 'a'), false);
  bridge.stop();
});

test('altered and repeated records on the wire change nothing, or end the link', async () => {
  const { MockNostrWebSocket } = createMockNostrRelayFactory();
  const RTC = createMockRTCClass();
  const [alice, bob] = [1, 2].map(seededIdentity);
  const ends = [alice, bob].map((identity) => {
    const got = { ddp: [], ctrl: [] };
    const bridge = makeBridge(identity, MockNostrWebSocket, { RTCPeerConnectionImpl: RTC, storage: null });
    bridge.enableRoutedLinkMode({
      onPeerDDP: (_, bytes) => got.ddp.push(bytes[12]), onPeerControl: (_, bytes) => got.ctrl.push(new TextDecoder().decode(bytes)),
    });
    bridge.start({ trustedPeers: [alice, bob].filter((p) => p !== identity).map((p) => ({ peerID: p.peerID, displayName: 'P' })) });
    return { bridge, got };
  });
  const [a, b] = ends;
  await a.bridge.handleAction({ action: 'connect_trusted', peerID: bob.peerID });
  await until(() => ends.every(({ bridge }) => bridge.peers.size === 1));

  const { ddpDc, ctrlDc } = b.bridge._webrtcSessions.get(alice.peerID);
  const seen = [];
  const change = (channel, edit) => {
    const { onmessage } = channel;
    channel.onmessage = ({ data }) => { seen.push(data); for (const d of edit(data)) onmessage({ data: d }); };
  };
  const flip = (data) => { const out = data.slice(); out[out.length - 1] ^= 1; return out; };
  change(ddpDc, (data) => [flip(data), data, data]);
  const packet = (id) => { const out = new Uint8Array(20); out[12] = id; return out; };
  a.bridge.sendPeerDDP(bob.peerID, packet(1));
  a.bridge.sendPeerDDP(bob.peerID, packet(2));
  await until(() => b.got.ddp.length >= 2);
  assert.deepEqual(b.got.ddp, [1, 2]);

  a.bridge.sendPeerControl(bob.peerID, utf8('{"n":"first"}'));
  await until(() => b.got.ctrl.length > 0);
  assert.deepEqual(b.got.ctrl, ['{"n":"first"}']);
  change(ctrlDc, (data) => [data, data]);
  a.bridge.sendPeerControl(bob.peerID, utf8('{"n":"second"}'));
  await until(() => b.bridge.peers.size === 0);
  assert.equal(b.bridge.peers.size, 0, 'the ordered channel ends the link');
  assert.deepEqual(b.got.ctrl, ['{"n":"first"}', '{"n":"second"}']);
  for (const record of seen) assert.ok(!new TextDecoder('latin1').decode(record).includes('"n"'));
  for (const { bridge } of ends) bridge.stop();
});

test('public guests are limited, never replace a trusted peer and leave with public visibility', async () => {
  const { MockNostrWebSocket } = createMockNostrRelayFactory();
  const bridge = makeBridge(seededIdentity(2), MockNostrWebSocket, {
    RTCPeerConnectionImpl: createMockRTCClass(), storage: null, visibility: 'public',
  });
  bridge.start();
  const trusted = seededIdentity(99);
  bridge._registerPairwisePeer(trusted.peerID, 'Trusted', false);
  const accept = (identity) => {
    bridge._rememberKeys(identity.keys.publicKeys);
    return bridge.handleAction({ action: 'accept_public_guest', peerID: identity.peerID, displayName: 'G' });
  };
  await accept(trusted);
  for (let i = 10; i < 30; i++) await accept(seededIdentity(i));
  const guests = () => Array.from(bridge._pairwisePeers.values()).filter((p) => p.isPublicGuest).length;
  assert.equal(guests(), 16);
  assert.equal(bridge._pairwisePeers.get(trusted.peerID).isPublicGuest, false);
  bridge.updateConfig({ visibility: 'discoverable' });
  assert.equal(guests(), 0);
  assert.ok(bridge._webrtcSessions.has(trusted.peerID));
  await accept(seededIdentity(10));
  assert.equal(guests(), 0);

  bridge.updateConfig({ visibility: 'public' });
  await accept(seededIdentity(10));
  bridge._pairwisePeers.get(seededIdentity(10).peerID).registeredAtMs -= 61_000;
  bridge._pruneUnconnectedGuests();
  assert.equal(guests(), 0, 'a guest that never connects is dropped');
  bridge.stop();
});

test('an offer that arrives after the peer\'s answer does not end the link', async () => {
  const [low, high] = [seededIdentity(1), seededIdentity(2)].sort((a, b) => (a.peerID < b.peerID ? -1 : 1));
  const { bridge, send, session } = makePairedBridge(high, low);
  await bridge.initiateWebRTCConnection(low.peerID, 'P', false);
  const { sessionNonce, offer, offerKey } = session();
  const now = seconds();
  const { cipherText } = xwing.encapsulate(offerKey.publicKey);
  await send({ kind: 'answer', sessionNonce, keyExchange: cipherText, offerHash: offer.hash, timestamp: now });
  await send({ kind: 'offer', sessionNonce: 'late', timestamp: now });
  assert.equal(session().sessionNonce, sessionNonce);
  await send({ kind: 'offer', sessionNonce: 'newer', timestamp: now + 1 });
  assert.equal(session().sessionNonce, 'newer');
  bridge.stop();
});

test('a failed trusted link is offered again with growing pauses', async (t) => {
  const peer = seededIdentity(1);
  const { bridge, session } = makePairedBridge(seededIdentity(2), peer);
  await bridge.initiateWebRTCConnection(peer.peerID, 'P', false);
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const fail = () => { const { pc } = session(); pc.connectionState = 'failed'; pc.onconnectionstatechange(); };
  const settle = async () => { for (let i = 0; i < 50; i++) await Promise.resolve(); };
  const firstNonce = session().sessionNonce;
  fail();
  assert.equal(session(), undefined);
  t.mock.timers.tick(10_000);
  await settle();
  assert.ok(session() && session().sessionNonce !== firstNonce);
  fail();
  t.mock.timers.tick(10_000);
  await settle();
  assert.equal(session(), undefined);
  t.mock.timers.tick(10_000);
  await settle();
  assert.ok(session());
  bridge.stop();
});

test('only the ddp and ctrl DataChannels of an offer are used', async () => {
  const { bridge, send, session } = makePairedBridge(seededIdentity(2), seededIdentity(1));
  await send({ kind: 'offer', sessionNonce: 'one' });
  const channel = (label) => ({ label, readyState: 'connecting', send() {}, close() {} });
  session().pc.ondatachannel({ channel: channel('aftertalk-l2') });
  assert.equal(session().ddpDc, null);
  const ddp = channel('ddp');
  session().pc.ondatachannel({ channel: ddp });
  assert.equal(session().ddpDc, ddp);
  bridge.stop();
});

test('contact with a peer on another protocol version is reported, not dropped', async () => {
  const [alice, bob] = [1, 2].map(seededIdentity);
  const got = [];
  const { bridge, send } = makePairedBridge(bob, alice, { onInboxMessage: (m) => got.push(m) });
  const newer = P2P_PROTOCOL_VERSION + 1;
  const reported = () => got.splice(0).map((m) => [m.kind, m.fromPeerID === alice.peerID, m.protocolVersion, m.isFresh]);

  for (const version of [2, newer]) {
    bridge._handleDirectoryCardEvent(await createDirectoryCard({ identity: alice, displayName: 'A', powDifficulty: 4, version }));
    assert.equal(bridge.snapshot().directoryPeers[0].protocolVersion, version);
  }

  const seal = (fields) => createInboxMessage({ identity: alice, recipient: bob.keys.publicKeys, powDifficulty: 4, ...fields });
  await bridge._handleInboxEvent(await seal({ kind: 'new_kind', version: newer }));
  assert.deepEqual(reported(), [['other_version', true, newer, true]]);
  await bridge._handleInboxEvent(await seal({ kind: 'new_kind', version: newer, nowSeconds: seconds() - 900 }));
  assert.deepEqual(reported(), [['other_version', true, newer, false]]);
  const notice = await seal({ kind: 'unsupported_version', version: newer });
  await bridge._handleInboxEvent(notice);
  assert.deepEqual(reported(), [['unsupported_version', true, newer, true]]);
  await bridge._handleInboxEvent(notice);
  assert.deepEqual(got, [], 'a repeated notice is ignored');
  // Messages of this version that use names meant for the page and Swift only go nowhere.
  for (const kind of ['other_version', 'trust_request_sent']) await bridge._handleInboxEvent(await seal({ kind }));
  assert.deepEqual(got, []);

  await send({ kind: 'offer', sessionNonce: 'n', version: newer });
  assert.deepEqual(reported(), [['other_version', true, newer, true]]);
  assert.equal(bridge._webrtcSessions.size, 0);
  bridge.stop();
});
