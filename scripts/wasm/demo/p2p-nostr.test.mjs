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
    displayName: 'Alice Golden',
    zoneName: 'GoldenZone',
    note: 'Hello Bob!',
    powDifficulty: 8,
    nowSeconds: fixedTs,
  });
  assert.equal(verifySignedInboxMessage(inboxMsg, { minRequestPowDifficulty: 8 }), true);
  const sealedB64 = await sealSignedInboxMessage(inboxMsg, bob.encryptionPublicKeyHex);
  const unsealed = await unsealSignedInboxMessage(sealedB64, bob, { minRequestPowDifficulty: 8 });
  assert.deepEqual(unsealed, inboxMsg);
  const eveAttempt = await unsealSignedInboxMessage(sealedB64, eve, { minRequestPowDifficulty: 8 });
  assert.equal(eveAttempt, null);

  // Pairwise ECDH Signal
  const pairKeyA = derivePairwiseKey(alice, bob.encryptionPublicKeyHex);
  const pairKeyB = derivePairwiseKey(bob, alice.encryptionPublicKeyHex);
  const sigObj = {
    kind: 'offer',
    fromPeerID: alice.peerID,
    sessionNonce: 'sess01',
    sdp: 'v=0\r\nm=application 9 UDP/DTLS/SCTP webrtc-datachannel\r\n',
    candidates: [],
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

  assert.equal(rxOnB.length, 1, 'EtherTalk DDP frame must traverse WebRTC DataChannel to peer switch');
  const extracted = extractRawDDPFromEtherTalkFrame(rxOnB[0]);
  assert.deepEqual(extracted, rawDdp);

  bridgeA.stop();
  bridgeB.stop();
});
