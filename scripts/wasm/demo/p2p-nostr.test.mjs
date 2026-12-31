// p2p-nostr.test.mjs
// Cross-language golden-vector and Nostr + WebRTC DataChannel unit tests for
// `p2p-crypto.mjs`, `p2p-nostr.mjs`, and `p2p-bridge.mjs` (100% offline, zero Wisp!).
//
// Run with:
//   node --test scripts/wasm/demo/p2p-nostr.test.mjs

import test from 'node:test';
import assert from 'node:assert/strict';
import {
  DEFAULT_NOSTR_RELAYS,
  DIRECTORY_TOPIC_HASH,
  bech32Decode,
  bech32Encode,
  bip340PublicKey,
  bip340Sign,
  bip340Verify,
  buildSignedNostrEvent,
  bytesToHex,
  createSignedDirectoryCard,
  createSignedInboxMessage,
  createVersionNotice,
  P2P_PROTOCOL_VERSION,
  decryptPairwiseSignal,
  deriveNodeIdentity,
  derivePairwiseKey,
  encryptPairwiseSignal,
  fingerprintForPeerID,
  hexToBytes,
  inboxTag,
  pairwiseTopicHash,
  parsePeerReference,
  sealSignedInboxMessage,
  sha256,
  unsealSignedInboxMessage,
  verifyNostrEvent,
  verifySignedDirectoryCard,
  verifySignedInboxMessage,
  verifyVersionNotice,
} from './p2p-crypto.mjs';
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
        if (ev.kind >= 30000 && ev.kind < 40000) {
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
            readyState: 'open',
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

test('NodeIdentity golden vector matches native Swift Sources/AppleTalkP2P/P2PIdentity.swift byte-for-byte', () => {
  const alice = deriveNodeIdentity(new Uint8Array(32).fill(0x07));
  const bob = deriveNodeIdentity(new Uint8Array(32).fill(0x11));

  // Exact values verified simultaneously in Tests/AppleTalkP2PTests/AppleTalkP2PTests.swift!
  assert.equal(alice.peerID, 'ea4a6c63e29c520abef5507b132ec5f9954776aebebe7b92421eea691446d22c');
  assert.equal(alice.encryptionPublicKeyHex, 'bc4633967198cd9bc70812b93977bcd444c0a5db1bff5978fa1e78552e995403');
  assert.equal(
    alice.peerCode,
    'aft1af9xcclzn3fq40h42pa3xtk9lx25wa4wh6l8hyjzrm4xj9zx6gktc33njece3nvmcuyp9wfew77dg3xq5hd3hl6e0rapu7z496v4gqcfyrukf',
  );
  assert.equal(alice.fingerprint, 'FE81-2C12');
  assert.equal(fingerprintForPeerID(alice.peerID), 'FE81-2C12');
  assert.equal(alice.defaultVirtualNetwork, 44644);

  // Bech32 peer code & invite URI parse round-trip
  const parsed = parsePeerReference(`aftertalk://peer/${alice.peerCode}?invite=tok123&name=Alice`);
  assert.equal(parsed.peerID, alice.peerID);
  assert.equal(parsed.encryptionPublicKeyHex, alice.encryptionPublicKeyHex);
  assert.equal(parsed.inviteToken, 'tok123');
  assert.equal(parsed.displayNameHint, 'Alice');

  // Pairwise X25519 + HKDF-SHA256 symmetry
  const kAB = derivePairwiseKey(alice, bob.encryptionPublicKey);
  const kBA = derivePairwiseKey(bob, alice.encryptionPublicKey);
  assert.equal(bytesToHex(kAB), bytesToHex(kBA));
});

test('SignedDirectoryCard, X25519 Sealed Inbox, PairwiseSignalMessage, and BIP-340 Nostr events', async () => {
  const alice = deriveNodeIdentity(new Uint8Array(32).fill(0x07));
  const bob = deriveNodeIdentity(new Uint8Array(32).fill(0x11));
  const eve = deriveNodeIdentity(new Uint8Array(32).fill(0x22));
  const fixedTs = 1735387200;

  // Directory card
  const card = createSignedDirectoryCard({
    identity: alice,
    displayName: 'Alice Golden',
    zoneName: 'GoldenZone',
    note: 'Cross-lang vector',
    accessMode: 'public',
    services: ['LaserWriter', 'AppleShare'],
    powDifficulty: 8,
    nowSeconds: fixedTs,
  });
  assert.equal(verifySignedDirectoryCard(card, { minPowDifficulty: 8, maxAgeSeconds: 60, nowSeconds: fixedTs }), true);
  assert.equal(verifySignedDirectoryCard({ ...card, displayName: 'Tampered' }, { minPowDifficulty: 8, maxAgeSeconds: 60, nowSeconds: fixedTs }), false);

  // Sealed Trust Inbox
  const inboxMsg = createSignedInboxMessage({
    kind: 'trust_request',
    identity: alice,
    recipientPeerID: bob.peerID,
    displayName: 'Alice Golden',
    zoneName: 'GoldenZone',
    note: 'Hello Bob!',
    powDifficulty: 8,
    nowSeconds: fixedTs,
  });
  assert.equal(verifySignedInboxMessage(inboxMsg, { recipientPeerID: bob.peerID, minRequestPowDifficulty: 8, nowSeconds: fixedTs }), true);
  const sealedB64 = await sealSignedInboxMessage(inboxMsg, bob.encryptionPublicKeyHex);
  const unsealed = await unsealSignedInboxMessage(sealedB64, bob, { minRequestPowDifficulty: 8, nowSeconds: fixedTs });
  assert.deepEqual(unsealed, inboxMsg);
  const eveAttempt = await unsealSignedInboxMessage(sealedB64, eve, { minRequestPowDifficulty: 8, nowSeconds: fixedTs });
  assert.equal(eveAttempt, null);

  // Pairwise ECDH Signal
  const pairKeyA = derivePairwiseKey(alice, bob.encryptionPublicKeyHex);
  const pairKeyB = derivePairwiseKey(bob, alice.encryptionPublicKeyHex);
  const sigObj = {
    kind: 'offer',
    fromPeerID: alice.peerID,
    sessionNonce: 'sess01',
    sdp: 'v=0\r\nm=application 9 UDP/DTLS/SCTP webrtc-datachannel\r\n',
    timestamp: fixedTs,
  };
  const enc = await encryptPairwiseSignal(sigObj, pairKeyA);
  const dec = await decryptPairwiseSignal(enc, pairKeyB);
  assert.deepEqual(dec, sigObj);

  // BIP-340 Nostr NIP-01 Event
  const sec = new Uint8Array(32).fill(0x03);
  const msg32 = sha256('aftertalk-bip340-golden');
  const pub = bip340PublicKey(sec);
  const sig = bip340Sign(msg32, sec, new Uint8Array(32));
  assert.equal(bip340Verify(sig, msg32, pub), true);

  const built = buildSignedNostrEvent({
    secretKey32: sec,
    kind: 20000,
    topicTag: DIRECTORY_TOPIC_HASH,
    content: JSON.stringify(card),
    createdAt: fixedTs,
    auxRand32: new Uint8Array(32),
  });
  assert.equal(verifyNostrEvent(built.event), true);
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
          encryptionPublicKeyHex: msg.fromEncryptionPublicKeyHex,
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
    encryptionPublicKeyHex: idB.encryptionPublicKeyHex,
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

function seededIdentity(byte) {
  return deriveNodeIdentity(new Uint8Array(32).fill(byte));
}

test('Directory cards without a usable timestamp are rejected', () => {
  const card = createSignedDirectoryCard({ identity: seededIdentity(1), displayName: 'X', powDifficulty: 0, nowSeconds: NaN });
  assert.equal(verifySignedDirectoryCard(card), false);
});

test('an inbox message is valid only for its recipient, within its lifetime and with its fields intact', () => {
  const alice = seededIdentity(1);
  const bob = seededIdentity(2);
  const now = 1_800_000_000;
  const make = (extra = {}) => createSignedInboxMessage({
    kind: 'trust_accepted', identity: alice, recipientPeerID: bob.peerID, displayName: 'A', zoneName: 'B', nowSeconds: now, ...extra,
  });
  const ok = (msg, opts = {}) => verifySignedInboxMessage(msg, { recipientPeerID: bob.peerID, nowSeconds: now, ...opts });
  assert.equal(ok(make()), true);
  assert.equal(ok(make(), { recipientPeerID: seededIdentity(3).peerID }), false);
  assert.equal(ok({ ...make(), version: 1 }), false);
  assert.equal(ok(make(), { nowSeconds: now + 8 * 24 * 3600 }), false);
  assert.equal(ok(make(), { nowSeconds: now - 301 }), false);
  assert.equal(ok(make({ kind: 'public_hello', powDifficulty: 0 }), { nowSeconds: now + 301 }), false);
  // The first format had no version and named no recipient.
  for (const old of [{ version: undefined }, { version: 1 }, { toPeerID: undefined }]) {
    assert.equal(ok({ ...make(), ...old }), false);
  }
  assert.equal(ok({ ...make(), signatureHex: undefined }), false);
  // Text cannot move from one field to the next.
  assert.equal(ok({ ...make({ displayName: 'A|B', zoneName: '' }), displayName: 'A', zoneName: 'B|' }), false);
  // Neither a hello nor an invite token is free of proof of work.
  for (const extra of [{ kind: 'public_hello' }, { kind: 'trust_request', inviteToken: 'guess' }]) {
    assert.equal(ok(make({ ...extra, powDifficulty: 8 }), { minRequestPowDifficulty: 8 }), true);
    assert.equal(ok(make({ ...extra, powDifficulty: 0 }), { minRequestPowDifficulty: 30 }), false);
  }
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
  const now = Math.floor(Date.now() / 1000);
  const seal = (kind, nowSeconds) => sealSignedInboxMessage(createSignedInboxMessage({
    kind, identity: alice, recipientPeerID: bob.peerID, displayName: 'A', powDifficulty: 4, nowSeconds,
  }), bob.encryptionPublicKeyHex);
  const revoked = await seal('trust_revoked', now - 60);
  const accepted = await seal('trust_accepted', now);
  for (const expected of [['trust_revoked', 'trust_accepted'], []]) {
    const got = [];
    const bridge = makeBridge(bob, MockNostrWebSocket, { storage, onInboxMessage: (m) => got.push(m.kind) });
    bridge.start();
    for (const content of [revoked, accepted, revoked, accepted]) await bridge._handleInboxEvent(content);
    assert.deepEqual(got, expected);
    bridge.stop();
  }
});

test('expired and replayed pairwise signals are ignored and bye needs the session nonce', async () => {
  const { MockNostrWebSocket } = createMockNostrRelayFactory();
  const alice = seededIdentity(1);
  const bob = seededIdentity(2);
  const bridge = makeBridge(bob, MockNostrWebSocket, { RTCPeerConnectionImpl: createMockRTCClass(), storage: null });
  bridge.start();
  bridge._registerPairwisePeer(alice.peerID, alice.encryptionPublicKeyHex, 'Alice', false);
  const info = bridge._pairwisePeers.get(alice.peerID);
  const key = derivePairwiseKey(alice, bob.encryptionPublicKeyHex);
  const now = Math.floor(Date.now() / 1000);
  const send = async (fields) => {
    const sealed = await encryptPairwiseSignal({ version: P2P_PROTOCOL_VERSION, fromPeerID: alice.peerID, timestamp: now, ...fields }, key);
    await bridge._handlePairwiseEvent(info, sealed);
    return sealed;
  };
  const nonce = () => bridge._webrtcSessions.get(alice.peerID)?.sessionNonce;

  await send({ kind: 'offer', sessionNonce: 'old', sdp: 'v=0', timestamp: now - 301 });
  await send({ kind: 'offer', sessionNonce: 'none', sdp: 'v=0', timestamp: undefined });
  assert.equal(nonce(), undefined);
  const first = await send({ kind: 'offer', sessionNonce: 'one', sdp: 'v=0' });
  await send({ kind: 'offer', sessionNonce: 'two', sdp: 'v=0' });
  assert.equal(nonce(), 'two');
  await bridge._handlePairwiseEvent(info, first);
  assert.equal(nonce(), 'two', 'a replayed offer must not replace the session');
  await send({ kind: 'bye', sessionNonce: 'one' });
  assert.equal(nonce(), 'two', 'a bye for an earlier session must be ignored');
  await send({ kind: 'bye', sessionNonce: 'two' });
  assert.equal(nonce(), undefined);
  assert.equal(bridge._reconnects.size, 0);
  bridge.stop();
});

test('public guests are limited, never replace a trusted peer and leave with public visibility', async () => {
  const { MockNostrWebSocket } = createMockNostrRelayFactory();
  const bridge = makeBridge(seededIdentity(2), MockNostrWebSocket, {
    RTCPeerConnectionImpl: createMockRTCClass(), storage: null, visibility: 'public',
  });
  bridge.start();
  const trusted = seededIdentity(99);
  bridge._registerPairwisePeer(trusted.peerID, trusted.encryptionPublicKeyHex, 'Trusted', false);
  const accept = (identity) => bridge.handleAction({
    action: 'accept_public_guest', peerID: identity.peerID, encryptionPublicKeyHex: identity.encryptionPublicKeyHex, displayName: 'G',
  });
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
  const { MockNostrWebSocket } = createMockNostrRelayFactory();
  const [low, high] = [seededIdentity(1), seededIdentity(2)].sort((a, b) => (a.peerID < b.peerID ? -1 : 1));
  const bridge = makeBridge(high, MockNostrWebSocket, { RTCPeerConnectionImpl: createMockRTCClass(), storage: null });
  bridge.start();
  await bridge.initiateWebRTCConnection(low.peerID, low.encryptionPublicKeyHex, 'P', false);
  const session = () => bridge._webrtcSessions.get(low.peerID);
  const { sessionNonce } = session();
  const key = derivePairwiseKey(low, high.encryptionPublicKeyHex);
  const now = Math.floor(Date.now() / 1000);
  const deliver = async (kind, nonce, timestamp) => bridge._handlePairwiseEvent(
    bridge._pairwisePeers.get(low.peerID),
    await encryptPairwiseSignal({ version: P2P_PROTOCOL_VERSION, kind, fromPeerID: low.peerID, sessionNonce: nonce, sdp: 'v=0', timestamp }, key),
  );
  await deliver('answer', sessionNonce, now);
  await deliver('offer', 'late', now);
  assert.equal(session().sessionNonce, sessionNonce);
  await deliver('offer', 'newer', now + 1);
  assert.equal(session().sessionNonce, 'newer');
  bridge.stop();
});

test('a failed trusted link is offered again with growing pauses', async (t) => {
  const { MockNostrWebSocket } = createMockNostrRelayFactory();
  const peer = seededIdentity(1);
  const bridge = makeBridge(seededIdentity(2), MockNostrWebSocket, { RTCPeerConnectionImpl: createMockRTCClass(), storage: null });
  bridge.start();
  await bridge.initiateWebRTCConnection(peer.peerID, peer.encryptionPublicKeyHex, 'P', false);
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const session = () => bridge._webrtcSessions.get(peer.peerID);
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

test('a presence card without a valid signature is refused', () => {
  const nowSeconds = Math.floor(Date.now() / 1000);
  const card = createSignedDirectoryCard({
    identity: seededIdentity(1), displayName: 'A', zoneName: 'Z', note: '', accessMode: 'public', services: [], powDifficulty: 0, nowSeconds,
  });
  const ok = (c) => verifySignedDirectoryCard(c, { minPowDifficulty: 0, nowSeconds });
  assert.equal(ok(card), true);
  for (const signatureHex of [undefined, '', '00'.repeat(64)]) assert.equal(ok({ ...card, signatureHex }), false);
});

test('only the ddp and ctrl DataChannels of an offer are used', async () => {
  const { MockNostrWebSocket } = createMockNostrRelayFactory();
  const alice = seededIdentity(1);
  const bob = seededIdentity(2);
  const bridge = makeBridge(bob, MockNostrWebSocket, { RTCPeerConnectionImpl: createMockRTCClass(), storage: null });
  bridge.start();
  bridge._registerPairwisePeer(alice.peerID, alice.encryptionPublicKeyHex, 'Alice', false);
  await bridge._handlePairwiseEvent(bridge._pairwisePeers.get(alice.peerID), await encryptPairwiseSignal({
    version: P2P_PROTOCOL_VERSION,
    kind: 'offer', fromPeerID: alice.peerID, sessionNonce: 'one', sdp: 'v=0', timestamp: Math.floor(Date.now() / 1000),
  }, derivePairwiseKey(alice, bob.encryptionPublicKeyHex)));
  const session = bridge._webrtcSessions.get(alice.peerID);
  const channel = (label) => ({ label, readyState: 'connecting', send() {}, close() {} });
  session.pc.ondatachannel({ channel: channel('aftertalk-l2') });
  assert.equal(session.ddpDc, null);
  const ddp = channel('ddp');
  session.pc.ondatachannel({ channel: ddp });
  assert.equal(session.ddpDc, ddp);
  bridge.stop();
});

// The Swift side of these values is `P2PProtocolVersionTests.swift`.
test('the signed bytes of a card, an inbox message and a version notice match Swift', () => {
  const alice = seededIdentity(7);
  const bob = seededIdentity(0x11);
  const nowSeconds = 1_800_000_000;
  assert.equal(P2P_PROTOCOL_VERSION, 3);
  assert.equal(createSignedDirectoryCard({
    identity: alice, displayName: 'Alice é', zoneName: 'Zone', note: 'n', accessMode: 'public',
    services: ['LaserWriter', 'AppleShare'], powDifficulty: 0, nowSeconds,
  }).signatureHex, '3c79895b4a176922446c7dab4ce270be2d26241ed565aad428708524848aad9052af687c7601d05584d45ad86e072713ec863e1be938958614f2208f71e6fe04');
  assert.equal(createSignedInboxMessage({
    kind: 'trust_request', identity: alice, recipientPeerID: bob.peerID, displayName: 'Alice é', zoneName: 'Zone',
    note: 'a|b', inviteToken: 'tok', viaDirectory: true, powDifficulty: 8, nowSeconds,
  }).signatureHex, '595efd3c947c576c564193d2817417960550b6998cb8ebe68163dc417aced78d5f32155ded1be13932d8c14d44abc814c36d31446b32c04255b8da9370908b06');
  const notice = createVersionNotice({ identity: alice, recipientPeerID: bob.peerID, nowSeconds });
  assert.equal(notice.signatureHex, 'af54c5eeadc6fed65d1e7df544aaf6751ca3c6c1b77f30f761c102a46a99179cfa6dff6398fad96777b5afadfddd2b287857a4bd696194e8c79647ef8ae87703');
  const ok = (n, opts = {}) => verifyVersionNotice(n, { recipientPeerID: bob.peerID, nowSeconds, ...opts });
  assert.equal(ok(notice), true);
  assert.equal(ok({ ...notice, version: 4 }), false);
  assert.equal(ok(notice, { recipientPeerID: alice.peerID }), false);
  assert.equal(ok(notice, { nowSeconds: nowSeconds + 301 }), false);
});

test('contact with a peer on another protocol version is reported, not dropped', async () => {
  const { MockNostrWebSocket } = createMockNostrRelayFactory();
  const alice = seededIdentity(1);
  const bob = seededIdentity(2);
  const got = [];
  const bridge = makeBridge(bob, MockNostrWebSocket, {
    RTCPeerConnectionImpl: createMockRTCClass(), storage: null, onInboxMessage: (m) => got.push(m),
  });
  bridge.start();
  const expected = (kind, version, isAuthenticated, enc = alice.encryptionPublicKeyHex) => [{
    kind, fromPeerID: alice.peerID, fromEncryptionPublicKeyHex: enc, protocolVersion: version, isAuthenticated,
  }];

  for (const version of [2, 4]) {
    bridge._handleDirectoryCardEvent(JSON.stringify(createSignedDirectoryCard({
      identity: alice, displayName: 'A', powDifficulty: 4, version,
    })));
    assert.equal(bridge.snapshot().directoryPeers[0].protocolVersion, version);
  }

  // Only the envelope of a message in another version is read.
  const seal = (msg) => sealSignedInboxMessage(msg, bob.encryptionPublicKeyHex);
  await bridge._handleInboxEvent(await seal({
    version: 4, kind: 'new_kind', fromPeerID: alice.peerID, fromEncryptionPublicKeyHex: alice.encryptionPublicKeyHex,
  }));
  assert.deepEqual(got.splice(0), expected('other_version', 4, false));
  const notice = createVersionNotice({ identity: alice, recipientPeerID: bob.peerID, version: 4 });
  await bridge._handleInboxEvent(await seal(notice));
  assert.deepEqual(got.splice(0), expected('unsupported_version', 4, false, ''));
  await bridge._handleInboxEvent(await seal(notice));
  assert.deepEqual(got.splice(0), [], 'a repeated notice is ignored');
  // Forged notices, and messages of this version that use the internal names, go nowhere.
  await bridge._handleInboxEvent(await seal({
    ...createVersionNotice({ identity: alice, recipientPeerID: bob.peerID, version: 4 }), version: 5,
  }));
  await bridge._handleInboxEvent(await seal(createSignedInboxMessage({
    kind: 'other_version', identity: alice, recipientPeerID: bob.peerID, displayName: 'A',
  })));
  assert.deepEqual(got, []);

  bridge._registerPairwisePeer(alice.peerID, alice.encryptionPublicKeyHex, 'Alice', false);
  const key = derivePairwiseKey(alice, bob.encryptionPublicKeyHex);
  for (const [version, reported] of [[4, 4], [undefined, 1]]) {
    await bridge._handlePairwiseEvent(bridge._pairwisePeers.get(alice.peerID), await encryptPairwiseSignal({
      version, kind: 'offer', fromPeerID: alice.peerID, sessionNonce: 'n', sdp: 'v=0', timestamp: Math.floor(Date.now() / 1000),
    }, key));
    assert.deepEqual(got.splice(0), expected('other_version', reported, true));
  }
  assert.equal(bridge._webrtcSessions.size, 0);
  bridge.stop();
});
