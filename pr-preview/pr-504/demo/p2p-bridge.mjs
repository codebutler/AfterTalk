// p2p-bridge.mjs
// Browser-native AppleTalk P2P fabric for AfterTalk `/demo/`, 100% wire-compatible
// with native Swift `Sources/AppleTalkP2P/` (ZERO Wisp dependency!):
//
// 1. Real Nostr Signaling (`NostrRelayPool` over browser `WebSocket`, ZERO Wisp):
//    - Public Directory (`aftertalk.directory.v1`): Ed25519 + NIP-13 PoW `SignedDirectoryCard`
//    - X25519-Sealed Trust Inbox (`aftertalk.inbox.v1:<peerID>`): `trust_request`,
//      `trust_accepted`, `trust_revoked`, `public_hello`
//    - Pairwise ECDH-Encrypted WebRTC SDP Signaling (`aftertalk.pair.v1:<lo>:<hi>`):
//      automatic `RTCPeerConnection` DataChannel negotiation (`ddp` unordered +
//      `ctrl` ordered) with STUN + TURN — zero copy/paste, zero Wisp!
// 2. EtherTalk Phase 2 <-> Raw DDP Adaptation on WebRTC `"ddp"` DataChannel:
//    - Bridges raw long-header DDP packets directly between browser `L2EthernetSwitch`
//      (IEEE 802.3 + LLC/SNAP `08:00:07:809B` + proxy AARP responses) and native Swift
//      `P2PAppleTalkService` / remote browser peers over standard WebRTC DataChannels!
// 3. Optional same-browser `BroadcastChannel` L2 peering (100% offline shortcut when
//    two tabs share a browser origin) + backward-compatible copy/paste WebRTC SDP codes.

import {
  DEFAULT_NOSTR_RELAYS,
  DIRECTORY_TOPIC_HASH,
  INBOX_RETENTION_SECONDS,
  SIGNAL_MAX_AGE_SECONDS,
  base64ToBytes,
  createSignedDirectoryCard,
  createSignedInboxMessage,
  createVersionNotice,
  decryptPairwiseSignal,
  defaultBrowserDisplayName,
  defaultVirtualNetwork,
  defaultVirtualNode,
  deriveNodeIdentity,
  derivePairwiseKey,
  encryptPairwiseSignal,
  hexToBytes,
  inboxTag,
  isInitiator,
  pairwiseTopicHash,
  randomBytes,
  sealSignedInboxMessage,
  sha256,
  unsealSignedInboxMessage,
  verifySignedDirectoryCard,
  P2P_PROTOCOL_VERSION,
  VERSION_NOTICE_KIND,
  bytesToHex,
} from './p2p-crypto.mjs';
import { NostrRelayPool } from './p2p-nostr.mjs';

const textEncoder = new TextEncoder();
const textDecoder = new TextDecoder();

/**
 * Public STUN + Metered OpenRelay TURN configuration for WebRTC NAT traversal.
 */
export const DEFAULT_ICE_SERVERS = [
  { urls: ['stun:stun.l.google.com:19302', 'stun:stun1.l.google.com:19302'] },
  {
    urls: 'turn:openrelay.metered.ca:80',
    username: 'openrelayproject',
    credential: 'openrelayproject',
  },
  {
    urls: 'turn:openrelay.metered.ca:80?transport=tcp',
    username: 'openrelayproject',
    credential: 'openrelayproject',
  },
  {
    urls: 'turn:openrelay.metered.ca:443?transport=tcp',
    username: 'openrelayproject',
    credential: 'openrelayproject',
  },
];

export const OFFER_PREFIX = 'aftertalk-offer:';
export const ANSWER_PREFIX = 'aftertalk-answer:';

const ETHERTALK_MULTICAST_MAC = new Uint8Array([0x09, 0x00, 0x07, 0xff, 0xff, 0xff]);
const SNAP_DDP_HEADER = new Uint8Array([0xaa, 0xaa, 0x03, 0x08, 0x00, 0x07, 0x80, 0x9b]);
const SNAP_AARP_HEADER = new Uint8Array([0xaa, 0xaa, 0x03, 0x00, 0x00, 0x00, 0x80, 0xf3]);
const DIRECTORY_TTL_MS = 180_000;
const DIRECTORY_MAX_ENTRIES = 500;
const DIRECTORY_PUBLISH_INTERVAL_MS = 60_000;
// Same limits as native `P2PManager` (`docs/P2P_PROTOCOL.md` §2.4, §3.5, §4.1).
const MAX_INBOUND_GUESTS = 16;
const GUEST_CONNECT_TIMEOUT_MS = 60_000;
const OFFER_LIFETIME_MS = 60_000;
const RECONNECT_MIN_MS = 10_000;
const RECONNECT_MAX_MS = 300_000;
const MAX_HANDLED_SIGNALS_PER_PEER = 1024;
const MAX_INBOX_MARKS = 2000;

/** The page's `localStorage`, or null where there is none or access is denied. */
function defaultStorage() {
  try {
    return typeof window !== 'undefined' ? window.localStorage : null;
  } catch {
    return null;
  }
}

function toBase64Url(bytes) {
  let bin = '';
  for (let i = 0; i < bytes.byteLength; i++) bin += String.fromCharCode(bytes[i]);
  return btoa(bin).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}

function fromBase64Url(str) {
  const padded = str.replace(/-/g, '+').replace(/_/g, '/') + '==='.slice((str.length + 3) % 4);
  const bin = atob(padded);
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}

export function encodeSignalCode(prefix, payload) {
  const json = JSON.stringify(payload);
  return prefix + toBase64Url(textEncoder.encode(json));
}

export function decodeSignalCode(raw) {
  if (typeof raw !== 'string') return null;
  const trimmed = raw.trim();
  let kind = null;
  let body = null;
  if (trimmed.startsWith(OFFER_PREFIX)) {
    kind = 'offer';
    body = trimmed.slice(OFFER_PREFIX.length);
  } else if (trimmed.startsWith(ANSWER_PREFIX)) {
    kind = 'answer';
    body = trimmed.slice(ANSWER_PREFIX.length);
  } else {
    return null;
  }
  try {
    const parsed = JSON.parse(textDecoder.decode(fromBase64Url(body)));
    if (!parsed || typeof parsed.sdp !== 'string' || typeof parsed.peerId !== 'string') {
      return null;
    }
    return { kind, ...parsed };
  } catch {
    return null;
  }
}

function generateRandomHex(bytesLen = 8) {
  return bytesToHex(randomBytes(bytesLen));
}

/** Deterministic locally-administered virtual Ethernet MAC for a remote P2P peer. */
function peerVirtualMac(peerId) {
  const raw = hexToBytes(peerId);
  if (raw && raw.byteLength >= 4) {
    return new Uint8Array([0x02, 0xaf, raw[0], raw[1], raw[2], raw[3]]);
  }
  let hash = 0x811c9dc5;
  for (let i = 0; i < peerId.length; i++) {
    hash ^= peerId.charCodeAt(i);
    hash = Math.imul(hash, 0x01000193) >>> 0;
  }
  return new Uint8Array([
    0x02,
    0xaf,
    (hash >>> 24) & 0xff,
    (hash >>> 16) & 0xff,
    (hash >>> 8) & 0xff,
    hash & 0xff,
  ]);
}

function matchBytes(buf, offset, expected) {
  if (buf.byteLength < offset + expected.byteLength) return false;
  for (let i = 0; i < expected.byteLength; i++) {
    if (buf[offset + i] !== expected[i]) return false;
  }
  return true;
}

/**
 * Extracts a raw long-header AppleTalk DDP packet from an IEEE 802.3 + LLC/SNAP
 * EtherTalk Phase 2 frame (`08:00:07:809B`), or returns `null` if not EtherTalk DDP.
 * (Inside AppleTalk, 2nd Ed., Ch. 3 pp. 3-4..3-5 & Ch. 4 p. 4-14)
 */
export function extractRawDDPFromEtherTalkFrame(frame) {
  if (!(frame instanceof Uint8Array) || frame.byteLength < 35) return null;
  const typeOrLen = (frame[12] << 8) | frame[13];
  if (typeOrLen > 1500) return null;
  if (!matchBytes(frame, 14, SNAP_DDP_HEADER)) return null;
  const snapPayloadLen = Math.min(Math.max(0, typeOrLen - 8), frame.byteLength - 22);
  if (snapPayloadLen < 13) return null;
  const declaredDdpLen = ((frame[22] & 0x03) << 8) | frame[23];
  const ddpLen = declaredDdpLen >= 13 && declaredDdpLen <= snapPayloadLen
    ? declaredDdpLen
    : snapPayloadLen;
  return frame.subarray(22, 22 + ddpLen);
}

/**
 * Wraps a raw long-header AppleTalk DDP packet into an IEEE 802.3 + LLC/SNAP
 * EtherTalk Phase 2 Ethernet frame (padded to minimum 60 bytes).
 */
export function wrapRawDDPInEtherTalkFrame(rawDdp, dstMac, srcMac) {
  const snapAndDdpLen = 8 + rawDdp.byteLength;
  const frameLen = Math.max(60, 14 + snapAndDdpLen);
  const frame = new Uint8Array(frameLen);
  frame.set(dstMac, 0);
  frame.set(srcMac, 6);
  frame[12] = (snapAndDdpLen >>> 8) & 0xff;
  frame[13] = snapAndDdpLen & 0xff;
  frame.set(SNAP_DDP_HEADER, 14);
  frame.set(rawDdp, 22);
  return frame;
}

/**
 * Parses an IEEE 802.3 + LLC/SNAP AARP Request frame (`00:00:00:80F3`, opcode 1).
 * (Inside AppleTalk, 2nd Ed., Ch. 2 p. 2-19)
 */
function parseAARPRequest(frame) {
  if (!(frame instanceof Uint8Array) || frame.byteLength < 50) return null;
  const typeOrLen = (frame[12] << 8) | frame[13];
  if (typeOrLen > 1500) return null;
  if (!matchBytes(frame, 14, SNAP_AARP_HEADER)) return null;
  const base = 22;
  const hwType = (frame[base] << 8) | frame[base + 1];
  const protoType = (frame[base + 2] << 8) | frame[base + 3];
  const hwLen = frame[base + 4];
  const protoLen = frame[base + 5];
  const fn = (frame[base + 6] << 8) | frame[base + 7];
  if (hwType !== 0x0001 || protoType !== 0x809b || hwLen !== 6 || protoLen !== 4 || fn !== 1) {
    return null;
  }
  const sourceMac = frame.subarray(base + 8, base + 14);
  const sourceProto = frame.subarray(base + 14, base + 18);
  const targetProto = frame.subarray(base + 24, base + 28);
  const targetNet = (targetProto[1] << 8) | targetProto[2];
  const targetNode = targetProto[3];
  return { sourceMac, sourceProto, targetProto, targetNet, targetNode };
}

/** Builds an IEEE 802.3 + LLC/SNAP AARP Response frame (`opcode = 2`). */
function buildAARPResponseFrame(sourceMac, sourceProto, targetMac, targetProto) {
  const frame = new Uint8Array(60);
  frame.set(targetMac, 0);
  frame.set(sourceMac, 6);
  const len = 8 + 28;
  frame[12] = (len >>> 8) & 0xff;
  frame[13] = len & 0xff;
  frame.set(SNAP_AARP_HEADER, 14);
  const base = 22;
  frame[base] = 0x00; frame[base + 1] = 0x01; // hwType Ethernet
  frame[base + 2] = 0x80; frame[base + 3] = 0x9b; // protoType AppleTalk
  frame[base + 4] = 6; frame[base + 5] = 4;
  frame[base + 6] = 0x00; frame[base + 7] = 0x02; // Response
  frame.set(sourceMac, base + 8);
  frame.set(sourceProto, base + 14);
  frame.set(targetMac, base + 18);
  frame.set(targetProto, base + 24);
  return frame;
}

/**
 * Browser P2P fabric uniting:
 * - Real Nostr NIP-01 relay pool (Directory + Sealed Trust Inbox + Pairwise ECDH SDP)
 * - Standard WebRTC DataChannel (`ddp` + `ctrl`, STUN/TURN, ZERO Wisp!)
 * - Optional same-browser `BroadcastChannel` multi-tab L2 peering
 */
export class BrowserP2PBridge {
  /**
   * @param {object} opts
   * @param {import('./l2-switch.mjs').L2EthernetSwitch} opts.ethSwitch
   * @param {object} [opts.identity] - Result of `deriveNodeIdentity(seed)`
   * @param {string} [opts.peerId] - Override peerId (legacy tests)
   * @param {string} [opts.displayName] - Defaults to deterministic `defaultBrowserDisplayName(identity.fingerprint)`
   * @param {string} [opts.zoneName='AfterTalk']
   * @param {string} [opts.note='']
   * @param {'unlisted'|'discoverable'|'public'} [opts.visibility='public']
   * @param {string[]} [opts.services]
   * @param {string[]} [opts.relays]
   * @param {number} [opts.powDifficulty=12]
   * @param {boolean} [opts.nostrDisabled]
   * @param {boolean} [opts.nostrEnabled]
   * @param {string} [opts.roomName='aftertalk-lan']
   * @param {((event: object) => void)|null} [opts.onEvent=null]
   * @param {((msg: object) => void)|null} [opts.onInboxMessage=null]
   * @param {typeof BroadcastChannel|null} [opts.BroadcastChannelImpl]
   * @param {typeof RTCPeerConnection|null} [opts.RTCPeerConnectionImpl]
   * @param {typeof WebSocket|null} [opts.WebSocketImpl]
   * @param {Array<object>} [opts.iceServers]
   * @param {Storage|null} [opts.storage] - Where handled inbox messages are remembered
   */
  constructor(opts) {
    this.ethSwitch = opts.ethSwitch;
    this.identity = opts.identity || deriveNodeIdentity();
    this.peerId = (opts.peerId || this.identity.peerID).toLowerCase();
    this.displayName = opts.displayName || defaultBrowserDisplayName(this.identity.fingerprint);
    this.zoneName = opts.zoneName || 'AfterTalk';
    this.note = opts.note || '';
    this.visibility = opts.visibility || 'public';
    this.services = Array.isArray(opts.services) && opts.services.length > 0
      ? [...opts.services]
      : ['AppleShare'];
    this.powDifficulty = typeof opts.powDifficulty === 'number' ? opts.powDifficulty : 12;
    this.roomName = opts.roomName || 'aftertalk-lan';
    this.onEvent = opts.onEvent ?? null;
    this.onInboxMessage = opts.onInboxMessage ?? null;
    this.routedLinkMode = Boolean(opts.routedLinkMode);
    this.onPeerDDP = opts.onPeerDDP ?? null;
    this.onPeerControl = opts.onPeerControl ?? null;

    this._BroadcastChannel = opts.BroadcastChannelImpl !== undefined
      ? opts.BroadcastChannelImpl
      : (globalThis.BroadcastChannel ?? null);
    this._RTCPeerConnection = opts.RTCPeerConnectionImpl !== undefined
      ? opts.RTCPeerConnectionImpl
      : (globalThis.RTCPeerConnection ?? null);
    this.iceServers = opts.iceServers ?? DEFAULT_ICE_SERVERS;

    // Enable Nostr in browsers by default (unless explicitly disabled via ?nonostr=1 / ?offline=1),
    // and in Node only when explicitly enabled or a WebSocketImpl is injected.
    const defaultNostrEnabled = typeof window !== 'undefined' || opts.WebSocketImpl !== undefined;
    const nostrDisabled = opts.nostrDisabled === true
      ? true
      : (opts.nostrEnabled === true ? false : !defaultNostrEnabled);

    this.nostrPool = new NostrRelayPool({
      relays: opts.relays && opts.relays.length > 0 ? opts.relays : DEFAULT_NOSTR_RELAYS,
      disabled: nostrDisabled,
      WebSocketImpl: opts.WebSocketImpl,
      onEvent: (ev) => { void this._handleNostrEvent(ev); },
      onStatusChange: () => {
        if (this.running && this.nostrPool.connectedRelayCount() > 0 && !this._initialPresencePublished) {
          this._initialPresencePublished = true;
          this.publishPresenceIfVisible();
        }
        this._emitEvent({ type: 'relay_status', snapshot: this.snapshot() });
      },
    });

    this.running = false;
    this._channel = null;
    this._heartbeatTimer = null;
    this._pruneTimer = null;
    this._lastPresencePublishAt = 0;
    this._pendingPresenceReplyTimer = null;
    this._directoryPublishTimer = null;
    this._initialPresencePublished = false;

    /** @type {Map<string, object>} peerId -> active peer record */
    this.peers = new Map();
    /** @type {Map<string, object>} peerId -> verified SignedDirectoryCard (+ seenAtMs) */
    this.directoryPeers = new Map();
    /** @type {Map<string, { peerID: string, encryptionPublicKeyHex: string, displayName: string, isPublicGuest: boolean }>} */
    this._pairwisePeers = new Map();
    /** @type {Map<string, object>} peerId -> active Nostr WebRTC negotiation */
    this._webrtcSessions = new Map();
    /** @type {Map<string, { timer: any, attempts: number, sessionNonce: string }>} trusted links that are down */
    this._reconnects = new Map();
    /** @type {Map<string, Map<string, number>>} peerId -> digest of a handled signal -> expiry (ms) */
    this._handledSignals = new Map();
    this._storage = opts.storage !== undefined ? opts.storage : defaultStorage();
    this._inboxMarksKey = `aftertalk.p2p.inbox-marks.${this.identity.peerID}`;
    /** @type {Map<string, { timestamp: number, signatures: string[] }>} newest inbox message per sender */
    this._inboxMarks = this._loadInboxMarks();
    /** @type {Map<string, object>} offerId -> manual copy/paste WebRTC session */
    this._pendingWebRTC = new Map();
    /** @type {Map<string, Uint8Array>} `"net.node"` -> local MAC learned from local switch traffic */
    this._localAppleTalkMacs = new Map();

    this.stats = {
      txFrames: 0,
      rxFrames: 0,
      txBytes: 0,
      rxBytes: 0,
    };

    this._lastOfferCode = '';
    this._lastAnswerCode = '';
  }

  /**
   * Switches this bridge into WASI-routed link mode (`Issue #397`), delivering raw
   * Long-Header DDP (`"ddp"`) and JSON `P2PControlMessage` (`"ctrl"`) payloads straight
   * into WASI `P2PManager` (`PeerChannelLinkFanout` -> `P2PRouterPort` / `P2PAppleTalkService`
   * -> `AppleTalkRouter` on `wasm0`) instead of attaching raw peer ports directly onto
   * `L2EthernetSwitch`.
   */
  enableRoutedLinkMode({ onPeerDDP, onPeerControl } = {}) {
    this.routedLinkMode = true;
    this.onPeerDDP = onPeerDDP ?? null;
    this.onPeerControl = onPeerControl ?? null;
    for (const peer of this.peers.values()) {
      if (peer.detachSwitch) {
        try { peer.detachSwitch(); } catch {}
        peer.detachSwitch = null;
      }
    }
  }

  /**
   * Sends one raw Long-Header AppleTalk DDP datagram (`13...599` bytes) from WASI
   * `P2PRouterPort` / `P2PAppleTalkService` to `peerId`.
   */
  sendPeerDDP(peerId, bytes) {
    if (!this.running || !(bytes instanceof Uint8Array) || bytes.byteLength < 13) return false;
    const key = String(peerId || '').toLowerCase();
    const peer = this.peers.get(key) || this.peers.get(peerId);
    if (!peer || typeof peer.sendDDP !== 'function') return false;
    peer.txFrames++;
    peer.txBytes += bytes.byteLength;
    this.stats.txFrames++;
    this.stats.txBytes += bytes.byteLength;
    try {
      peer.sendDDP(bytes);
      return true;
    } catch {
      return false;
    }
  }

  /**
   * Sends one UTF-8 JSON `P2PControlMessage` payload from WASI `P2PRouterPort` /
   * `P2PManager` to `peerId`.
   */
  sendPeerControl(peerId, bytes) {
    if (!this.running || !(bytes instanceof Uint8Array) || bytes.byteLength === 0) return false;
    const key = String(peerId || '').toLowerCase();
    const peer = this.peers.get(key) || this.peers.get(peerId);
    if (!peer || typeof peer.sendControl !== 'function') return false;
    try {
      peer.sendControl(bytes);
      return true;
    } catch {
      return false;
    }
  }

  /**
   * Starts P2P peering:
   * - Connects to Nostr relays (`Directory`, `Inbox`, and `Pairwise` topics) unless disabled
   * - Opens same-browser `BroadcastChannel` for instant offline multi-tab discovery
   * - Does NOT instantiate any `RTCPeerConnection` until a peer actually negotiates
   * @param {object} [cfg]
   */
  start(cfg = {}) {
    if (cfg.displayName) this.displayName = cfg.displayName;
    if (cfg.zoneName) this.zoneName = cfg.zoneName;
    if (typeof cfg.note === 'string') this.note = cfg.note;
    if (cfg.visibility) this.visibility = cfg.visibility;
    if (Array.isArray(cfg.services) && cfg.services.length > 0) this.services = [...cfg.services];
    if (cfg.roomName) this.roomName = cfg.roomName;
    if (Array.isArray(cfg.relays) && cfg.relays.length > 0 && !this._relaysLockedByUrl) {
      this.nostrPool.setRelays(cfg.relays);
    }

    if (Array.isArray(cfg.trustedPeers)) {
      for (const tp of cfg.trustedPeers) {
        if (tp?.peerID && tp?.encryptionPublicKeyHex) {
          this._registerPairwisePeer(tp.peerID, tp.encryptionPublicKeyHex, tp.displayName || '', false);
        }
      }
    }

    if (this.running) {
      this._broadcastHello(true);
      this.publishPresenceIfVisible();
      this._emitEvent({ type: 'state', snapshot: this.snapshot() });
      return true;
    }
    this.running = true;
    this._initialPresencePublished = false;

    // 1. Same-browser multi-tab BroadcastChannel (optional offline shortcut)
    if (this._BroadcastChannel) {
      // Named after the protocol version (§3.0), so that a tab still running another version is not
      // linked here. It appears in the Directory as incompatible instead.
      const channelName = `aftertalk-demo-p2p-v${P2P_PROTOCOL_VERSION}:${this.roomName}`;
      this._channel = new this._BroadcastChannel(channelName);
      this._channel.onmessage = (ev) => this._handleBroadcastMessage(ev?.data);
      this._broadcastHello(true);
      this._heartbeatTimer = setInterval(() => this._broadcastHello(false), 3000);
      this._heartbeatTimer.unref?.();
    }

    // 2. Real Nostr Relay Pool (ZERO Wisp!)
    const nowSec = Math.floor(Date.now() / 1000);
    this.nostrPool.subscribe(inboxTag(this.identity.peerID), nowSec - 7 * 24 * 3600);
    this.nostrPool.subscribe(DIRECTORY_TOPIC_HASH, nowSec - 180);
    for (const [pid] of this._pairwisePeers.entries()) {
      this.nostrPool.subscribe(pairwiseTopicHash(this.identity.peerID, pid), null);
    }
    this.nostrPool.start();
    if (this.nostrPool.connectedRelayCount() > 0) {
      this._initialPresencePublished = true;
      this.publishPresenceIfVisible();
    }

    this._directoryPublishTimer = setInterval(() => {
      if (this.running) this.publishPresenceIfVisible();
    }, DIRECTORY_PUBLISH_INTERVAL_MS);
    this._directoryPublishTimer.unref?.();

    this._pruneTimer = setInterval(() => {
      this._pruneStaleTabPeers();
      this._pruneStaleDirectoryPeers();
      this._pruneUnconnectedGuests();
      this._pruneHandledSignals();
    }, 5000);
    this._pruneTimer.unref?.();

    this._emitEvent({ type: 'started', snapshot: this.snapshot() });
    return true;
  }

  /**
   * Updates displayName/zoneName/note/visibility/services/relays live without dropping peers.
   */
  updateConfig(cfg = {}) {
    const oldVis = this.visibility;
    if (cfg.displayName) this.displayName = cfg.displayName;
    if (cfg.zoneName) this.zoneName = cfg.zoneName;
    if (typeof cfg.note === 'string') this.note = cfg.note;
    if (cfg.visibility) this.visibility = cfg.visibility;
    if (Array.isArray(cfg.services) && cfg.services.length > 0) this.services = [...cfg.services];
    if (Array.isArray(cfg.relays) && cfg.relays.length > 0 && !this._relaysLockedByUrl) {
      this.nostrPool.setRelays(cfg.relays);
    }
    if (this.visibility !== 'public') this._dropInboundGuests();
    if (this.running && (this.visibility !== oldVis || this.visibility !== 'unlisted')) {
      this.publishPresenceIfVisible();
    }
    this._emitEvent({ type: 'state', snapshot: this.snapshot() });
  }

  /**
   * Stops P2P peering, closes BroadcastChannel, Nostr relays, and all WebRTC connections.
   */
  stop() {
    if (!this.running) return;
    this.running = false;
    this._initialPresencePublished = false;

    if (this._heartbeatTimer) { clearInterval(this._heartbeatTimer); this._heartbeatTimer = null; }
    if (this._pruneTimer) { clearInterval(this._pruneTimer); this._pruneTimer = null; }
    if (this._directoryPublishTimer) { clearInterval(this._directoryPublishTimer); this._directoryPublishTimer = null; }
    if (this._pendingPresenceReplyTimer) { clearTimeout(this._pendingPresenceReplyTimer); this._pendingPresenceReplyTimer = null; }

    if (this._channel) {
      try { this._channel.postMessage({ type: 'bye', peerId: this.peerId }); } catch {}
      try { this._channel.close(); } catch {}
      this._channel = null;
    }

    this.nostrPool.stop();

    for (const peerId of Array.from(this.peers.keys())) {
      this._removePeer(peerId);
    }
    for (const session of this._webrtcSessions.values()) {
      this._closeWebRTCSession(session);
    }
    this._webrtcSessions.clear();
    for (const { timer } of this._reconnects.values()) clearTimeout(timer);
    this._reconnects.clear();
    for (const entry of this._pendingWebRTC.values()) {
      try { entry.dc?.close(); } catch {}
      try { entry.pc?.close(); } catch {}
    }
    this._pendingWebRTC.clear();
    this.directoryPeers.clear();

    this._emitEvent({ type: 'stopped', snapshot: this.snapshot() });
  }

  // -------------------------------------------------------------------------
  // Nostr Directory Presence, Sealed Trust Inbox, and User Actions
  // -------------------------------------------------------------------------

  /**
   * Publishes a signed `SignedDirectoryCard` on `aftertalk.directory.v1` when
   * visibility is `'discoverable'` or `'public'`. Strictly publishes NOTHING
   * when visibility is `'unlisted'`.
   */
  publishPresenceIfVisible() {
    if (!this.running || this.nostrPool.disabled) return null;
    if (this.visibility !== 'discoverable' && this.visibility !== 'public') return null;
    const accessMode = this.visibility === 'public' ? 'public' : 'approval';
    this._lastPresencePublishAt = Date.now();
    const card = createSignedDirectoryCard({
      identity: this.identity,
      displayName: this.displayName,
      zoneName: this.zoneName,
      note: this.note,
      accessMode,
      services: this.services,
      powDifficulty: this.powDifficulty,
    });
    return this.nostrPool.publish(DIRECTORY_TOPIC_HASH, JSON.stringify(card), true);
  }

  /**
   * Sends a signed, X25519-sealed `SignedInboxMessage` to `peerID`'s Nostr inbox.
   */
  async sendSealedInboxMessage({ kind, toPeerID, recipientEncPubHex, note = '', inviteToken = null, viaDirectory = false }) {
    const targetId = String(toPeerID).toLowerCase();
    const msg = createSignedInboxMessage({
      kind,
      identity: this.identity,
      recipientPeerID: targetId,
      displayName: this.displayName,
      zoneName: this.zoneName,
      note,
      inviteToken,
      viaDirectory,
      powDifficulty: this.powDifficulty,
    });
    const sealedBase64 = await sealSignedInboxMessage(msg, recipientEncPubHex);
    const ephemeral = kind === 'public_hello';
    this.nostrPool.publish(inboxTag(targetId), sealedBase64, ephemeral);
    return msg;
  }

  /**
   * Dispatches a structured P2P trust/connection action from WASI `P2PManager` or JS.
   */
  async handleAction(actionObj) {
    if (!actionObj || typeof actionObj.action !== 'string') return;
    const peerID = String(actionObj.peerID || '').toLowerCase();
    const dirCard = peerID ? this.directoryPeers.get(peerID) : null;
    const encHex = String(actionObj.encryptionPublicKeyHex || dirCard?.encryptionPublicKeyHex || '').toLowerCase();
    const displayName = String(actionObj.displayName || dirCard?.displayName || '');

    switch (actionObj.action) {
      case 'send_trust_request': {
        if (!peerID || !encHex) return;
        this._registerPairwisePeer(peerID, encHex, displayName, false);
        await this.sendSealedInboxMessage({
          kind: 'trust_request',
          toPeerID: peerID,
          recipientEncPubHex: encHex,
          note: actionObj.note || '',
          inviteToken: actionObj.inviteToken || null,
          viaDirectory: String(actionObj.viaDirectory) === 'true',
        });
        break;
      }
      case 'connect_public_guest': {
        if (!peerID || !encHex) return;
        this._registerPairwisePeer(peerID, encHex, displayName, true);
        await this.sendSealedInboxMessage({
          kind: 'public_hello',
          toPeerID: peerID,
          recipientEncPubHex: encHex,
          note: '',
          inviteToken: null,
        });
        await this.initiateWebRTCConnection(peerID, encHex, displayName, true);
        break;
      }
      case 'accept_public_guest': {
        if (!peerID || !encHex || this.visibility !== 'public') return;
        const known = this._pairwisePeers.get(peerID);
        // A trusted peer is never downgraded to a guest.
        if (known && !known.isPublicGuest) {
          await this.initiateWebRTCConnection(peerID, known.encryptionPublicKeyHex, known.displayName, false);
          break;
        }
        const guests = Array.from(this._pairwisePeers.values()).filter((p) => p.isInbound).length;
        if (!known && guests >= MAX_INBOUND_GUESTS) return;
        this._registerPairwisePeer(peerID, encHex, displayName, true);
        this._pairwisePeers.get(peerID).isInbound = true;
        await this.initiateWebRTCConnection(peerID, encHex, displayName, true);
        break;
      }
      case 'approve_request': {
        if (!peerID || !encHex) return;
        this._registerPairwisePeer(peerID, encHex, displayName, false);
        await this.sendSealedInboxMessage({
          kind: 'trust_accepted',
          toPeerID: peerID,
          recipientEncPubHex: encHex,
          note: '',
          inviteToken: null,
        });
        await this.initiateWebRTCConnection(peerID, encHex, displayName, false);
        break;
      }
      case 'connect_trusted': {
        if (!peerID || !encHex) return;
        this._registerPairwisePeer(peerID, encHex, displayName, false);
        await this.initiateWebRTCConnection(peerID, encHex, displayName, false);
        break;
      }
      case 'revoke_peer': {
        if (!peerID) return;
        this.disconnectWebRTCPeer(peerID, true);
        if (encHex && encHex.length === 64) {
          await this.sendSealedInboxMessage({
            kind: 'trust_revoked',
            toPeerID: peerID,
            recipientEncPubHex: encHex,
            note: '',
            inviteToken: null,
          });
        }
        this._unregisterPairwisePeer(peerID);
        break;
      }
      case 'send_version_notice': {
        if (!peerID || !encHex) return;
        const notice = createVersionNotice({ identity: this.identity, recipientPeerID: peerID });
        this.nostrPool.publish(inboxTag(peerID), await sealSignedInboxMessage(notice, encHex), true);
        break;
      }
      case 'disconnect_peer': {
        if (!peerID) return;
        // Tell the peer this is deliberate; it would otherwise try to reconnect.
        this.disconnectWebRTCPeer(peerID, this._webrtcSessions.has(peerID));
        break;
      }
      default:
        break;
    }
  }

  _registerPairwisePeer(peerID, encryptionPublicKeyHex, displayName, isPublicGuest) {
    const key = String(peerID).toLowerCase();
    const existing = this._pairwisePeers.get(key);
    this._pairwisePeers.set(key, {
      peerID: key,
      encryptionPublicKeyHex: String(encryptionPublicKeyHex || existing?.encryptionPublicKeyHex || '').toLowerCase(),
      displayName: displayName || existing?.displayName || key.slice(0, 8),
      isPublicGuest: Boolean(isPublicGuest),
      isInbound: Boolean(isPublicGuest && existing?.isInbound),
      registeredAtMs: existing?.registeredAtMs ?? Date.now(),
    });
    if (this.running) {
      this.nostrPool.subscribe(pairwiseTopicHash(this.identity.peerID, key), null);
    }
  }

  _unregisterPairwisePeer(peerID) {
    const key = String(peerID).toLowerCase();
    this._pairwisePeers.delete(key);
    if (this.running) {
      this.nostrPool.unsubscribe(pairwiseTopicHash(this.identity.peerID, key));
    }
  }

  _dropGuest(peerID) {
    this.disconnectWebRTCPeer(peerID, this._webrtcSessions.has(peerID));
    this._unregisterPairwisePeer(peerID);
  }

  /** Ends the sessions of guests that came to this node while it was Public. */
  _dropInboundGuests() {
    for (const info of Array.from(this._pairwisePeers.values())) {
      if (info.isInbound) this._dropGuest(info.peerID);
    }
  }

  /** Forgets guests, in either direction, whose link did not come up in time. */
  _pruneUnconnectedGuests() {
    const cutoff = Date.now() - GUEST_CONNECT_TIMEOUT_MS;
    for (const info of Array.from(this._pairwisePeers.values())) {
      if (info.isPublicGuest && info.registeredAtMs < cutoff && this.peers.get(info.peerID)?.transport !== 'webrtc') {
        this._dropGuest(info.peerID);
      }
    }
  }

  // -------------------------------------------------------------------------
  // Replay protection (`docs/P2P_PROTOCOL.md` §3.4, §3.5)
  // -------------------------------------------------------------------------

  _loadInboxMarks() {
    try {
      const entries = JSON.parse(this._storage?.getItem(this._inboxMarksKey) || '[]');
      return new Map(entries.filter(([, mark]) => Number.isSafeInteger(mark?.timestamp) && Array.isArray(mark.signatures)));
    } catch {
      return new Map();
    }
  }

  /**
   * Records an inbox message as handled. Relays deliver stored messages again at every start;
   * an old `trust_revoked` must not undo a later approval.
   * @returns {boolean} false if it was handled before or is older than the last one handled
   */
  _markInboxMessageHandled(msg) {
    const signature = String(msg.signatureHex).toLowerCase();
    const mark = this._inboxMarks.get(msg.fromPeerID);
    if (mark && msg.timestamp <= mark.timestamp) {
      if (msg.timestamp < mark.timestamp || mark.signatures.includes(signature) || mark.signatures.length >= 16) {
        return false;
      }
      mark.signatures.push(signature);
    } else {
      this._inboxMarks.set(msg.fromPeerID, { timestamp: msg.timestamp, signatures: [signature] });
    }
    if (this._inboxMarks.size > MAX_INBOX_MARKS) {
      // Marks older than the relays' retention protect nothing any more; then the oldest goes.
      const expired = Math.floor(Date.now() / 1000) - INBOX_RETENTION_SECONDS;
      const byAge = Array.from(this._inboxMarks.entries())
        .filter(([peerID]) => peerID !== msg.fromPeerID)
        .sort((a, b) => a[1].timestamp - b[1].timestamp);
      byAge.forEach(([peerID, { timestamp }], i) => {
        if (i === 0 || timestamp < expired) this._inboxMarks.delete(peerID);
      });
    }
    try {
      this._storage?.setItem(this._inboxMarksKey, JSON.stringify(Array.from(this._inboxMarks.entries())));
    } catch {}
    return true;
  }

  /** Records a sealed pairwise signal. Returns false if the same ciphertext came before. */
  _markSignalHandled(peerID, sealedBytes) {
    let handled = this._handledSignals.get(peerID);
    if (!handled) {
      handled = new Map();
      this._handledSignals.set(peerID, handled);
    }
    const now = Date.now();
    for (const [digest, expiry] of handled) {
      if (expiry <= now) handled.delete(digest);
    }
    const digest = bytesToHex(sha256(sealedBytes));
    if (handled.has(digest) || handled.size >= MAX_HANDLED_SIGNALS_PER_PEER) return false;
    // A signal dated up to the tolerance ahead stays acceptable for twice the tolerance.
    handled.set(digest, now + 2 * SIGNAL_MAX_AGE_SECONDS * 1000);
    return true;
  }

  _pruneHandledSignals() {
    const now = Date.now();
    for (const [peerID, handled] of this._handledSignals) {
      if (Array.from(handled.values()).every((expiry) => expiry <= now)) this._handledSignals.delete(peerID);
    }
  }

  // -------------------------------------------------------------------------
  // Incoming Nostr Event Dispatch (Directory, Inbox, Pairwise WebRTC SDP)
  // -------------------------------------------------------------------------

  async _handleNostrEvent(ev) {
    if (!this.running || !ev) return;

    // 1. Public Directory presence card
    if (ev.topicTag === DIRECTORY_TOPIC_HASH) {
      this._handleDirectoryCardEvent(ev.content);
      return;
    }

    // 2. Personal X25519-sealed Trust Inbox
    if (ev.topicTag === inboxTag(this.identity.peerID)) {
      await this._handleInboxEvent(ev.content);
      return;
    }

    // 3. Pairwise ECDH-encrypted WebRTC signaling
    for (const [pid, info] of this._pairwisePeers.entries()) {
      if (ev.topicTag === pairwiseTopicHash(this.identity.peerID, pid)) {
        await this._handlePairwiseEvent(info, ev.content);
        return;
      }
    }
  }

  _handleDirectoryCardEvent(content) {
    let card;
    try {
      card = JSON.parse(content);
    } catch {
      return;
    }
    if (!card || String(card.peerID || '').toLowerCase() === this.identity.peerID) return;
    if (!verifySignedDirectoryCard(card, { minPowDifficulty: Math.min(this.powDifficulty, 8), maxAgeSeconds: 300 })) {
      return;
    }
    const key = card.peerID.toLowerCase();
    const isNewPeer = !this.directoryPeers.has(key);
    this.directoryPeers.set(key, {
      peerID: key,
      encryptionPublicKeyHex: card.encryptionPublicKeyHex.toLowerCase(),
      displayName: card.displayName || '',
      zoneName: card.zoneName || '',
      note: card.note || '',
      accessMode: card.accessMode || 'approval',
      services: Array.isArray(card.services) ? card.services : [],
      protocolVersion: card.version,
      timestamp: card.timestamp,
      seenAtMs: Date.now(),
    });
    if (this.directoryPeers.size > DIRECTORY_MAX_ENTRIES) {
      const oldest = Array.from(this.directoryPeers.entries())
        .sort((a, b) => a[1].seenAtMs - b[1].seenAtMs)
        .slice(0, this.directoryPeers.size - DIRECTORY_MAX_ENTRIES);
      for (const [oldKey] of oldest) this.directoryPeers.delete(oldKey);
    }
    this._emitEvent({ type: 'directory_updated', peerID: key, snapshot: this.snapshot() });
    if (isNewPeer && (this.visibility === 'discoverable' || this.visibility === 'public')) {
      const elapsed = Date.now() - this._lastPresencePublishAt;
      if (elapsed >= 500) {
        this.publishPresenceIfVisible();
      } else if (!this._pendingPresenceReplyTimer) {
        const delayMs = Math.max(50, 550 - elapsed);
        this._pendingPresenceReplyTimer = setTimeout(() => {
          this._pendingPresenceReplyTimer = null;
          if (this.running) this.publishPresenceIfVisible();
        }, delayMs);
      }
    }
  }

  async _handleInboxEvent(content) {
    const msg = await unsealSignedInboxMessage(content, this.identity, {
      minRequestPowDifficulty: Math.min(this.powDifficulty, 8),
    });
    if (!msg || msg.fromPeerID === this.identity.peerID) return;
    // A relay may deliver a notice again; it must not end a later visit.
    if (msg.kind === VERSION_NOTICE_KIND
        && !this._markSignalHandled(msg.fromPeerID, textEncoder.encode(msg.signatureHex.toLowerCase()))) return;
    if (msg.kind === VERSION_NOTICE_KIND || msg.kind === 'other_version') {
      this._reportOtherVersion(msg.kind, msg.fromPeerID, msg.fromEncryptionPublicKeyHex, msg.version, false);
      return;
    }
    if (!this._markInboxMessageHandled(msg)) return;

    // Deliver into WASI `P2PManager` (or JS test listener)
    try {
      this.onInboxMessage?.(msg);
    } catch {}
    this._emitEvent({ type: 'inbox_message', message: msg, snapshot: this.snapshot() });
  }

  /**
   * Hands contact with a peer on another protocol version (§3.0) to WASI `P2PManager`, which knows
   * whom the user wants to reach, tells them, and decides whether to answer.
   */
  _reportOtherVersion(kind, fromPeerID, encryptionPublicKeyHex, version, isAuthenticated) {
    if (version === P2P_PROTOCOL_VERSION) return;
    const message = {
      kind,
      fromPeerID,
      fromEncryptionPublicKeyHex: encryptionPublicKeyHex ?? '',
      protocolVersion: version,
      isAuthenticated,
    };
    try {
      this.onInboxMessage?.(message);
    } catch {}
    this._emitEvent({ type: 'other_version', message, snapshot: this.snapshot() });
  }

  // -------------------------------------------------------------------------
  // Automatic Nostr WebRTC DataChannel Negotiation (`ddp` + `ctrl`, ZERO Wisp!)
  // -------------------------------------------------------------------------

  async initiateWebRTCConnection(peerID, encryptionPublicKeyHex, displayName, isPublicGuest = false) {
    if (!this.running || !this._RTCPeerConnection) return;
    const key = String(peerID).toLowerCase();
    if (this._webrtcSessions.has(key) || this.peers.get(key)?.transport === 'webrtc') return;

    this._registerPairwisePeer(key, encryptionPublicKeyHex, displayName, isPublicGuest);
    const sessionNonce = generateRandomHex(8);
    const pc = new this._RTCPeerConnection({ iceServers: this.iceServers });
    const ddpDc = pc.createDataChannel('ddp', { ordered: false, maxRetransmits: 0 });
    ddpDc.binaryType = 'arraybuffer';
    const ctrlDc = pc.createDataChannel('ctrl', { ordered: true });
    ctrlDc.binaryType = 'arraybuffer';

    const session = {
      peerID: key,
      encryptionPublicKeyHex: String(encryptionPublicKeyHex).toLowerCase(),
      displayName: displayName || key.slice(0, 8),
      zoneName: this.directoryPeers.get(key)?.zoneName || 'AfterTalk',
      isPublicGuest,
      sessionNonce,
      isOfferer: true,
      createdAtMs: Date.now(),
      answered: false,
      localOfferSDP: null,
      pc,
      ddpDc,
      ctrlDc,
    };
    this._webrtcSessions.set(key, session);
    this._wireNostrWebRTCSession(session);
    this._attachDataChannel(session, ddpDc, 'ddp');
    this._attachDataChannel(session, ctrlDc, 'ctrl');

    try {
      const offer = await pc.createOffer();
      await pc.setLocalDescription(offer);
      await this._waitForIceGathering(pc, this.iceServers.length > 0 ? 2500 : 800, session);
      // Verify session wasn't superseded while gathering ICE
      if (this._webrtcSessions.get(key)?.sessionNonce !== sessionNonce) return;
      const sdp = pc.localDescription?.sdp || offer.sdp;
      session.localOfferSDP = sdp;
      await this._publishPairwiseSignal(key, encryptionPublicKeyHex, {
        kind: 'offer',
        fromPeerID: this.identity.peerID,
        sessionNonce,
        sdp,
        timestamp: Math.floor(Date.now() / 1000),
      });
    } catch (err) {
      if (this._webrtcSessions.get(key)?.sessionNonce === sessionNonce) {
        this._webrtcSessions.delete(key);
        this._closeWebRTCSession(session);
      }
      throw err;
    }
  }

  async _handlePairwiseEvent(peerInfo, content) {
    if (!this._RTCPeerConnection || !peerInfo.encryptionPublicKeyHex) return;
    let pairKey;
    try {
      pairKey = derivePairwiseKey(this.identity, peerInfo.encryptionPublicKeyHex);
    } catch {
      return;
    }
    const signal = await decryptPairwiseSignal(content, pairKey);
    if (!signal || String(signal.fromPeerID || '').toLowerCase() !== peerInfo.peerID) return;
    if (!Number.isSafeInteger(signal.timestamp)
        || Math.abs(Math.floor(Date.now() / 1000) - signal.timestamp) > SIGNAL_MAX_AGE_SECONDS) return;
    // Every signal is sealed with a new AES-GCM nonce, so the same ciphertext twice is a replay.
    if (!this._markSignalHandled(peerInfo.peerID, base64ToBytes(content))) return;
    // Peers from before the shared version number send none.
    const version = Number.isSafeInteger(signal.version) ? signal.version : 1;
    if (version !== P2P_PROTOCOL_VERSION) {
      this._reportOtherVersion('other_version', peerInfo.peerID, peerInfo.encryptionPublicKeyHex, version, true);
      return;
    }

    const key = peerInfo.peerID;
    const kind = signal.kind;

    if (kind === 'bye') {
      // Only for the session it was sent in; a late one must not end its successor.
      const current = this._webrtcSessions.get(key)?.sessionNonce ?? this._reconnects.get(key)?.sessionNonce;
      if (!current || signal.sessionNonce !== current) return;
      this.disconnectWebRTCPeer(key, false);
      return;
    }

    if (kind === 'offer' || kind === 'ice_restart') {
      if (typeof signal.sdp !== 'string' || !signal.sdp) return;
      const existing = this._webrtcSessions.get(key);
      if (existing) {
        if (existing.sessionNonce === signal.sessionNonce && existing.answered) return;
        // The peer gave this offer up when it answered ours; relays do not keep the order (NIP-01).
        // Both times are from the peer's clock.
        if (signal.timestamp <= existing.answerTimestamp) return;
        if (existing.isOfferer && !existing.answered) {
          const iAmInitiator = isInitiator(this.identity.peerID, key);
          if (iAmInitiator && Date.now() - existing.createdAtMs > OFFER_LIFETIME_MS) {
            // The peer was offline when this offer was made; its ICE candidates are stale.
            this._closeWebRTCSession(existing);
            this._webrtcSessions.delete(key);
            await this.initiateWebRTCConnection(
              key, peerInfo.encryptionPublicKeyHex, peerInfo.displayName, peerInfo.isPublicGuest,
            );
            return;
          }
          if (iAmInitiator) {
            // Impolite initiator wins glare: re-send our offer if ready, or let our in-flight
            // ICE gather publish it without closing our active RTCPeerConnection!
            if (existing.localOfferSDP) {
              await this._publishPairwiseSignal(key, peerInfo.encryptionPublicKeyHex, {
                kind: 'offer',
                fromPeerID: this.identity.peerID,
                sessionNonce: existing.sessionNonce,
                sdp: existing.localOfferSDP,
                timestamp: Math.floor(Date.now() / 1000),
              });
            }
            return;
          }
        }
        // Polite peer yields (or replacing stale session)
        this._closeWebRTCSession(existing);
        this._webrtcSessions.delete(key);
        if (this.peers.get(key)?.transport === 'webrtc') {
          this._removePeer(key);
        }
      }

      const pc = new this._RTCPeerConnection({ iceServers: this.iceServers });
      const session = {
        peerID: key,
        encryptionPublicKeyHex: peerInfo.encryptionPublicKeyHex,
        displayName: peerInfo.displayName || this.directoryPeers.get(key)?.displayName || key.slice(0, 8),
        zoneName: this.directoryPeers.get(key)?.zoneName || 'AfterTalk',
        isPublicGuest: peerInfo.isPublicGuest,
        sessionNonce: signal.sessionNonce,
        isOfferer: false,
        answered: true,
        localOfferSDP: null,
        pc,
        ddpDc: null,
        ctrlDc: null,
      };
      this._webrtcSessions.set(key, session);
      this._wireNostrWebRTCSession(session);

      pc.ondatachannel = (ev) => {
        const ch = ev.channel;
        ch.binaryType = 'arraybuffer';
        const label = String(ch.label || '').toLowerCase();
        if (label === 'ddp') {
          session.ddpDc = ch;
          this._attachDataChannel(session, ch, 'ddp');
        } else if (label === 'ctrl') {
          session.ctrlDc = ch;
          this._attachDataChannel(session, ch, 'ctrl');
        }
      };

      try {
        await pc.setRemoteDescription({ type: 'offer', sdp: signal.sdp });
        const answer = await pc.createAnswer();
        await pc.setLocalDescription(answer);
        await this._waitForIceGathering(pc, this.iceServers.length > 0 ? 2500 : 800);
        if (this._webrtcSessions.get(key)?.sessionNonce !== signal.sessionNonce) return;
        const answerSdp = pc.localDescription?.sdp || answer.sdp;
        await this._publishPairwiseSignal(key, peerInfo.encryptionPublicKeyHex, {
          kind: 'answer',
          fromPeerID: this.identity.peerID,
          sessionNonce: signal.sessionNonce,
          sdp: answerSdp,
          timestamp: Math.floor(Date.now() / 1000),
        });
      } catch {
        if (this._webrtcSessions.get(key)?.sessionNonce === signal.sessionNonce) {
          this._webrtcSessions.delete(key);
          this._closeWebRTCSession(session);
        }
      }
      return;
    }

    if (kind === 'answer') {
      if (typeof signal.sdp !== 'string' || !signal.sdp) return;
      const existing = this._webrtcSessions.get(key);
      if (!existing || existing.sessionNonce !== signal.sessionNonce || !existing.isOfferer || existing.answered) {
        return;
      }
      existing.answered = true;
      existing.answerTimestamp = signal.timestamp;
      try {
        await existing.pc.setRemoteDescription({ type: 'answer', sdp: signal.sdp });
      } catch {}
      return;
    }

    if (kind === 'candidate' && signal.candidate) {
      const existing = this._webrtcSessions.get(key);
      if (!existing || existing.sessionNonce !== signal.sessionNonce) return;
      try {
        await existing.pc.addIceCandidate?.({
          candidate: signal.candidate,
          sdpMid: signal.mid ?? '0',
        });
      } catch {}
    }
  }

  async _publishPairwiseSignal(peerID, peerEncPubHex, signalObj) {
    const pairKey = derivePairwiseKey(this.identity, peerEncPubHex);
    const enc = await encryptPairwiseSignal({ version: P2P_PROTOCOL_VERSION, ...signalObj }, pairKey);
    this.nostrPool.publish(pairwiseTopicHash(this.identity.peerID, peerID), enc, true);
  }

  _wireNostrWebRTCSession(session) {
    const pc = session.pc;
    pc.onconnectionstatechange = () => {
      if (pc.connectionState === 'failed' || pc.connectionState === 'closed') {
        if (this._webrtcSessions.get(session.peerID)?.sessionNonce === session.sessionNonce) {
          this._webrtcSessions.delete(session.peerID);
          if (this.peers.get(session.peerID)?.transport === 'webrtc') {
            this._removePeer(session.peerID);
          }
          this._closeWebRTCSession(session);
          this._scheduleReconnect(session);
        }
      }
    };
  }

  /** Offers a lost link again after 10 s, 20 s, 40 s ... up to 5 minutes. Guests are forgotten. */
  _scheduleReconnect(session) {
    const key = session.peerID;
    const info = this._pairwisePeers.get(key);
    if (!this.running || !info) return;
    if (info.isPublicGuest) {
      this._unregisterPairwisePeer(key);
      return;
    }
    const attempts = (this._reconnects.get(key)?.attempts ?? 0) + 1;
    clearTimeout(this._reconnects.get(key)?.timer);
    const delay = Math.min(RECONNECT_MAX_MS, RECONNECT_MIN_MS * 2 ** Math.min(attempts - 1, 5));
    const timer = setTimeout(() => {
      const current = this._pairwisePeers.get(key);
      if (!this.running || !current || current.isPublicGuest) return;
      this.initiateWebRTCConnection(key, current.encryptionPublicKeyHex, current.displayName, false).catch(() => {});
    }, delay);
    timer.unref?.();
    this._reconnects.set(key, { timer, attempts, sessionNonce: session.sessionNonce });
  }

  _cancelReconnect(peerID) {
    clearTimeout(this._reconnects.get(peerID)?.timer);
    this._reconnects.delete(peerID);
  }

  _attachDataChannel(session, dc, channelKind) {
    if (!session.pendingDdp) session.pendingDdp = [];
    if (!session.pendingCtrl) session.pendingCtrl = [];
    let handledOpen = false;
    const handleOpen = () => {
      if (handledOpen || dc.readyState !== 'open') return;
      handledOpen = true;
      if (channelKind === 'ctrl') {
        if (this.routedLinkMode) {
          // Flush any control frames (`hello`, `routesSync`) queued by WASI `P2PRouterPort`
          // while `"ctrl"` was finishing DCEP OPEN; WASI owns the control protocol.
          const queued = session.pendingCtrl.splice(0, session.pendingCtrl.length);
          for (const msg of queued) {
            try { dc.send(msg); } catch {}
          }
          return;
        }
        // Standalone JS mode: send standard `P2PControlMessage.hello` JSON so native `P2PRouterPort` learns our virtual net
        try {
          const hello = JSON.stringify({
            hello: {
              peerID: this.identity.peerID,
              displayName: this.displayName,
              zoneName: this.zoneName,
              virtualNetwork: this.identity.defaultVirtualNetwork,
              localNode: this.identity.defaultVirtualNode,
            },
          });
          dc.send(textEncoder.encode(hello));
        } catch {}
        return;
      }

      // `ddp` DataChannel is open
      this._cancelReconnect(session.peerID);
      const vMac = peerVirtualMac(session.peerID);
      const remotePubBytes = hexToBytes(session.peerID);
      const remoteKnownAddrs = new Set();
      if (remotePubBytes && remotePubBytes.byteLength === 32) {
        remoteKnownAddrs.add(`${defaultVirtualNetwork(remotePubBytes)}.${defaultVirtualNode(remotePubBytes)}`);
      }

      // Replace any older transport (e.g. BroadcastChannel or superseded WebRTC session)
      const prevPeer = this.peers.get(session.peerID);
      if (prevPeer && prevPeer._sessionNonce !== session.sessionNonce) {
        this._removePeer(session.peerID);
      }

      const sendRawDDP = (rawDdp) => {
        if (dc.readyState === 'open') {
          dc.send(rawDdp);
        } else if (session.pendingDdp.length < 64) {
          session.pendingDdp.push(rawDdp.slice());
        }
      };
      const sendCtrlBytes = (ctrlBytes) => {
        const ctrlCh = session.ctrlDc;
        if (ctrlCh && ctrlCh.readyState === 'open') {
          ctrlCh.send(ctrlBytes);
        } else if (session.pendingCtrl.length < 64) {
          session.pendingCtrl.push(ctrlBytes.slice());
        }
      };

      const peer = this._ensurePeer({
        peerId: session.peerID,
        encryptionPublicKeyHex: session.encryptionPublicKeyHex,
        displayName: session.displayName,
        zoneName: session.zoneName,
        transport: 'webrtc',
        rawDdpMode: true,
        virtualMac: vMac,
        remoteKnownAddrs,
        sessionNonce: session.sessionNonce,
        sendDDP: sendRawDDP,
        sendControl: sendCtrlBytes,
        sendFrame: (ethFrame) => {
          if (dc.readyState !== 'open') return;
          // 1. Intercept AARP Request targeting this peer's remote AppleTalk address -> proxy-answer AARP!
          const aarp = parseAARPRequest(ethFrame);
          if (aarp) {
            const addrKey = `${aarp.targetNet}.${aarp.targetNode}`;
            if (remoteKnownAddrs.has(addrKey)) {
              const reply = buildAARPResponseFrame(vMac, aarp.targetProto, aarp.sourceMac, aarp.sourceProto);
              this._injectSwitchFrame(peer.portId, reply);
            }
            return;
          }
          // 2. Extract raw long-header DDP from EtherTalk Phase 2 frame and send binary over `"ddp"`!
          const rawDdp = extractRawDDPFromEtherTalkFrame(ethFrame);
          if (!rawDdp) return;
          // Remember local (srcNet, srcNode) -> srcMac so inbound unicast DDP returns cleanly!
          const srcNet = (rawDdp[6] << 8) | rawDdp[7];
          const srcNode = rawDdp[9];
          if (srcNode !== 0 && srcNode !== 0xff) {
            this._localAppleTalkMacs.set(`${srcNet}.${srcNode}`, ethFrame.subarray(6, 12).slice());
          }
          dc.send(rawDdp);
        },
        close: () => {
          this._closeWebRTCSession(session);
        },
      });
      if (this.routedLinkMode && session.pendingDdp.length > 0) {
        const queued = session.pendingDdp.splice(0, session.pendingDdp.length);
        for (const pkt of queued) {
          try { dc.send(pkt); } catch {}
        }
      }
      this._emitEvent({ type: 'peer_connected', peer: this._serializePeer(peer), snapshot: this.snapshot() });
    };

    dc.onopen = handleOpen;

    dc.onmessage = (ev) => {
      if (channelKind === 'ctrl') {
        try {
          const bytes = ev.data instanceof Uint8Array
            ? ev.data
            : (ev.data instanceof ArrayBuffer ? new Uint8Array(ev.data) : textEncoder.encode(String(ev.data)));
          if (this.routedLinkMode) {
            this.onPeerControl?.(session.peerID, bytes);
          }
          const ctrl = JSON.parse(textDecoder.decode(bytes));
          const hello = ctrl?.hello;
          if (hello && typeof hello.virtualNetwork === 'number' && typeof hello.localNode === 'number') {
            const peer = this.peers.get(session.peerID);
            if (peer) {
              peer.remoteKnownAddrs?.add(`${hello.virtualNetwork}.${hello.localNode}`);
              if (hello.displayName) peer.displayName = hello.displayName;
              if (hello.zoneName) peer.zoneName = hello.zoneName;
            }
          }
        } catch {}
        return;
      }

      if (typeof ev.data === 'string') return;
      const bytes = ev.data instanceof Uint8Array ? ev.data : new Uint8Array(ev.data);
      if (bytes.byteLength < 13) return;
      const peer = this.peers.get(session.peerID);
      if (!peer) return;

      if (this.routedLinkMode) {
        peer.lastSeen = Date.now();
        peer.rxFrames++;
        peer.rxBytes += bytes.byteLength;
        this.stats.rxFrames++;
        this.stats.rxBytes += bytes.byteLength;
        this.onPeerDDP?.(session.peerID, bytes);
        return;
      }

      // Learn remote (srcNet, srcNode) from raw long-header DDP bytes 6..7 and 9
      const srcNet = (bytes[6] << 8) | bytes[7];
      const srcNode = bytes[9];
      if (srcNode !== 0 && srcNode !== 0xff) {
        peer.remoteKnownAddrs?.add(`${srcNet}.${srcNode}`);
      }
      const dstNet = (bytes[4] << 8) | bytes[5];
      const dstNode = bytes[8];
      const dstMac = dstNode === 0xff
        ? ETHERTALK_MULTICAST_MAC
        : (this._localAppleTalkMacs.get(`${dstNet}.${dstNode}`) || ETHERTALK_MULTICAST_MAC);
      const ethFrame = wrapRawDDPInEtherTalkFrame(bytes, dstMac, peer.virtualMac);
      this._deliverRemoteFrame(session.peerID, ethFrame);
    };

    dc.onclose = () => {
      if (channelKind !== 'ddp') return;
      if (this.peers.get(session.peerID)?.transport === 'webrtc') {
        this._removePeer(session.peerID);
      }
      if (this._webrtcSessions.get(session.peerID) === session) {
        this._webrtcSessions.delete(session.peerID);
        this._closeWebRTCSession(session);
        this._scheduleReconnect(session);
      }
    };

    if (dc.readyState === 'open') {
      queueMicrotask(handleOpen);
    }
  }

  disconnectWebRTCPeer(peerID, sendBye = false) {
    const key = String(peerID).toLowerCase();
    const info = this._pairwisePeers.get(key);
    const session = this._webrtcSessions.get(key);
    if (sendBye && info?.encryptionPublicKeyHex && this.running) {
      void this._publishPairwiseSignal(key, info.encryptionPublicKeyHex, {
        kind: 'bye',
        fromPeerID: this.identity.peerID,
        sessionNonce: session?.sessionNonce || '',
        timestamp: Math.floor(Date.now() / 1000),
      }).catch(() => {});
    }
    this._cancelReconnect(key);
    if (session) {
      this._webrtcSessions.delete(key);
      this._closeWebRTCSession(session);
    }
    if (this.peers.get(key)?.transport === 'webrtc') {
      this._removePeer(key);
    }
  }

  _closeWebRTCSession(session) {
    try { session._abortIceGathering?.(); } catch {}
    try { session.ddpDc?.close(); } catch {}
    try { session.ctrlDc?.close(); } catch {}
    try { session.pc?.close(); } catch {}
  }

  // -------------------------------------------------------------------------
  // Manual WebRTC Copy/Paste Offer/Answer Peering
  // -------------------------------------------------------------------------

  async createWebRTCOffer(iceTimeoutMs = 2500) {
    if (!this._RTCPeerConnection) {
      throw new Error('WebRTC RTCPeerConnection is unavailable in this environment');
    }
    if (!this.running) this.start();

    const offerId = generateRandomHex(8);
    const pc = new this._RTCPeerConnection({ iceServers: this.iceServers });
    if (this.routedLinkMode) {
      const ddpDc = pc.createDataChannel('ddp', { ordered: false, maxRetransmits: 0 });
      ddpDc.binaryType = 'arraybuffer';
      const ctrlDc = pc.createDataChannel('ctrl', { ordered: true });
      ctrlDc.binaryType = 'arraybuffer';
      const pending = {
        id: offerId,
        pc,
        dc: ddpDc,
        ddpDc,
        ctrlDc,
        pendingDdp: [],
        pendingCtrl: [],
        remotePeerId: null,
        createdAt: Date.now(),
      };
      this._pendingWebRTC.set(offerId, pending);
      this._wireManualRoutedChannel(pending, ddpDc, 'ddp');
      this._wireManualRoutedChannel(pending, ctrlDc, 'ctrl');
    } else {
      const dc = pc.createDataChannel('aftertalk-l2', { ordered: false, maxRetransmits: 0 });
      dc.binaryType = 'arraybuffer';
      const pending = { id: offerId, pc, dc, remotePeerId: null, createdAt: Date.now() };
      this._pendingWebRTC.set(offerId, pending);
      this._wireManualDataChannel(pending, dc);
    }

    const offer = await pc.createOffer();
    await pc.setLocalDescription(offer);
    await this._waitForIceGathering(pc, iceTimeoutMs);

    const code = encodeSignalCode(OFFER_PREFIX, {
      version: P2P_PROTOCOL_VERSION,
      offerId,
      peerId: this.peerId,
      displayName: this.displayName,
      zoneName: this.zoneName,
      sdp: pc.localDescription?.sdp || offer.sdp,
    });
    this._lastOfferCode = code;
    this._emitEvent({ type: 'offer_created', code, snapshot: this.snapshot() });
    return code;
  }

  async acceptWebRTCSignal(signalCode, iceTimeoutMs = 2500) {
    if (!this._RTCPeerConnection) {
      throw new Error('WebRTC RTCPeerConnection is unavailable in this environment');
    }
    const decoded = decodeSignalCode(signalCode);
    if (!decoded) {
      throw new Error('Invalid AfterTalk WebRTC offer/answer code');
    }
    if (decoded.version !== P2P_PROTOCOL_VERSION) {
      throw new Error('This code is from another version of AfterTalk. Both sides need the same version.');
    }
    if (!this.running) this.start();

    if (decoded.kind === 'offer') {
      const pc = new this._RTCPeerConnection({ iceServers: this.iceServers });
      const pending = {
        id: decoded.offerId || generateRandomHex(8),
        pc,
        dc: null,
        ddpDc: null,
        ctrlDc: null,
        pendingDdp: [],
        pendingCtrl: [],
        remotePeerId: decoded.peerId,
        remoteDisplayName: decoded.displayName || 'Remote Peer',
        remoteZoneName: decoded.zoneName || 'AfterTalk',
        createdAt: Date.now(),
      };
      this._pendingWebRTC.set(pending.id, pending);
      pc.ondatachannel = (ev) => {
        const ch = ev.channel;
        ch.binaryType = 'arraybuffer';
        const label = String(ch.label || '').toLowerCase();
        if (this.routedLinkMode && (label === 'ddp' || label === 'ctrl')) {
          if (label === 'ddp') pending.ddpDc = ch;
          else pending.ctrlDc = ch;
          this._wireManualRoutedChannel(pending, ch, label);
        } else {
          pending.dc = ch;
          this._wireManualDataChannel(pending, ch);
        }
      };

      await pc.setRemoteDescription({ type: 'offer', sdp: decoded.sdp });
      const answer = await pc.createAnswer();
      await pc.setLocalDescription(answer);
      await this._waitForIceGathering(pc, iceTimeoutMs);

      const answerCode = encodeSignalCode(ANSWER_PREFIX, {
        version: P2P_PROTOCOL_VERSION,
        offerId: pending.id,
        peerId: this.peerId,
        displayName: this.displayName,
        zoneName: this.zoneName,
        sdp: pc.localDescription?.sdp || answer.sdp,
      });
      this._lastAnswerCode = answerCode;
      this._emitEvent({ type: 'answer_created', code: answerCode, peerId: decoded.peerId, snapshot: this.snapshot() });
      return { kind: 'answer', answerCode, peerId: decoded.peerId };
    }

    const pending =
      (decoded.offerId && this._pendingWebRTC.get(decoded.offerId)) ||
      Array.from(this._pendingWebRTC.values()).find((p) => p.pc.signalingState === 'have-local-offer');
    if (!pending) {
      throw new Error('No matching pending WebRTC offer found for this answer code');
    }
    pending.remotePeerId = decoded.peerId;
    pending.remoteDisplayName = decoded.displayName || 'Remote Peer';
    pending.remoteZoneName = decoded.zoneName || 'AfterTalk';
    await pending.pc.setRemoteDescription({ type: 'answer', sdp: decoded.sdp });
    this._emitEvent({ type: 'answer_accepted', peerId: decoded.peerId, snapshot: this.snapshot() });
    return { kind: 'connected', peerId: decoded.peerId };
  }

  _wireManualRoutedChannel(pending, dc, kind) {
    let handledOpen = false;
    const handleOpen = () => {
      if (handledOpen || dc.readyState !== 'open') return;
      handledOpen = true;
      if (kind === 'ctrl') {
        const queued = pending.pendingCtrl.splice(0, pending.pendingCtrl.length);
        for (const msg of queued) {
          try { dc.send(msg); } catch {}
        }
        return;
      }
      const remoteId = (pending.remotePeerId || `rtc-${pending.id.slice(0, 8)}`).toLowerCase();
      const peer = this._ensurePeer({
        peerId: remoteId,
        displayName: pending.remoteDisplayName || 'WebRTC Peer',
        zoneName: pending.remoteZoneName || 'AfterTalk',
        transport: 'webrtc-manual',
        rawDdpMode: true,
        sendDDP: (rawDdp) => {
          if (dc.readyState === 'open') dc.send(rawDdp);
          else if (pending.pendingDdp.length < 64) pending.pendingDdp.push(rawDdp.slice());
        },
        sendControl: (ctrlBytes) => {
          if (pending.ctrlDc && pending.ctrlDc.readyState === 'open') pending.ctrlDc.send(ctrlBytes);
          else if (pending.pendingCtrl.length < 64) pending.pendingCtrl.push(ctrlBytes.slice());
        },
        sendFrame: () => {},
        close: () => {
          try { pending.ddpDc?.close(); } catch {}
          try { pending.ctrlDc?.close(); } catch {}
          try { pending.pc.close(); } catch {}
        },
      });
      if (pending.pendingDdp.length > 0) {
        const queued = pending.pendingDdp.splice(0, pending.pendingDdp.length);
        for (const pkt of queued) {
          try { dc.send(pkt); } catch {}
        }
      }
      this._pendingWebRTC.delete(pending.id);
      this._emitEvent({ type: 'peer_connected', peer: this._serializePeer(peer), snapshot: this.snapshot() });
    };
    dc.onopen = handleOpen;
    dc.onmessage = (ev) => {
      const remoteId = (pending.remotePeerId || `rtc-${pending.id.slice(0, 8)}`).toLowerCase();
      const bytes = ev.data instanceof Uint8Array
        ? ev.data
        : (ev.data instanceof ArrayBuffer ? new Uint8Array(ev.data) : textEncoder.encode(String(ev.data)));
      if (kind === 'ctrl') {
        this.onPeerControl?.(remoteId, bytes);
        return;
      }
      if (bytes.byteLength < 13) return;
      const peer = this.peers.get(remoteId);
      if (peer) {
        peer.lastSeen = Date.now();
        peer.rxFrames++;
        peer.rxBytes += bytes.byteLength;
        this.stats.rxFrames++;
        this.stats.rxBytes += bytes.byteLength;
      }
      this.onPeerDDP?.(remoteId, bytes);
    };
    dc.onclose = () => {
      const remoteId = (pending.remotePeerId || `rtc-${pending.id.slice(0, 8)}`).toLowerCase();
      if (kind === 'ddp' && this.peers.get(remoteId)?.transport === 'webrtc-manual') {
        this._removePeer(remoteId);
      }
    };
    if (dc.readyState === 'open') queueMicrotask(handleOpen);
  }

  _wireManualDataChannel(pending, dc) {
    dc.onopen = () => {
      const remoteId = pending.remotePeerId || `rtc-${pending.id.slice(0, 8)}`;
      const peer = this._ensurePeer({
        peerId: remoteId,
        displayName: pending.remoteDisplayName || 'WebRTC Peer',
        zoneName: pending.remoteZoneName || 'AfterTalk',
        transport: 'webrtc',
        sendFrame: (frame) => {
          if (dc.readyState === 'open') dc.send(frame);
        },
        close: () => {
          try { dc.close(); } catch {}
          try { pending.pc.close(); } catch {}
        },
      });
      try {
        dc.send(JSON.stringify({
          type: 'hello',
          peerId: this.peerId,
          displayName: this.displayName,
          zoneName: this.zoneName,
        }));
      } catch {}
      this._pendingWebRTC.delete(pending.id);
      this._emitEvent({ type: 'peer_connected', peer: this._serializePeer(peer), snapshot: this.snapshot() });
    };

    dc.onmessage = (ev) => {
      const remoteId = pending.remotePeerId || `rtc-${pending.id.slice(0, 8)}`;
      if (typeof ev.data === 'string') {
        try {
          const msg = JSON.parse(ev.data);
          if (msg.type === 'hello' && msg.peerId) {
            const peer = this.peers.get(remoteId);
            if (peer) {
              peer.displayName = msg.displayName || peer.displayName;
              peer.zoneName = msg.zoneName || peer.zoneName;
              peer.lastSeen = Date.now();
              this._emitEvent({ type: 'peer_updated', peer: this._serializePeer(peer), snapshot: this.snapshot() });
            }
          }
        } catch {}
        return;
      }
      const bytes = ev.data instanceof Uint8Array ? ev.data : new Uint8Array(ev.data);
      this._deliverRemoteFrame(remoteId, bytes);
    };

    dc.onclose = () => {
      const remoteId = pending.remotePeerId || `rtc-${pending.id.slice(0, 8)}`;
      const peer = this.peers.get(remoteId);
      if (peer && peer.transport === 'webrtc') {
        this._removePeer(remoteId);
      }
    };
  }

  _waitForIceGathering(pc, timeoutMs, session = null) {
    if (pc.iceGatheringState === 'complete' || pc.signalingState === 'closed') return Promise.resolve();
    return new Promise((resolve) => {
      let done = false;
      const finish = () => {
        if (done) return;
        done = true;
        clearTimeout(timer);
        pc.removeEventListener?.('icegatheringstatechange', onState);
        if (session && session._abortIceGathering === finish) {
          session._abortIceGathering = null;
        }
        resolve();
      };
      const onState = () => {
        if (pc.iceGatheringState === 'complete' || pc.signalingState === 'closed') finish();
      };
      const timer = setTimeout(finish, timeoutMs);
      pc.addEventListener?.('icegatheringstatechange', onState);
      if (session) session._abortIceGathering = finish;
    });
  }

  // -------------------------------------------------------------------------
  // Same-Browser Multi-Tab BroadcastChannel Transport (Offline Shortcut)
  // -------------------------------------------------------------------------

  _broadcastHello(initial = false) {
    if (!this.running || !this._channel) return;
    try {
      this._channel.postMessage({
        type: 'hello',
        peerId: this.peerId,
        encryptionPublicKeyHex: this.identity.encryptionPublicKeyHex,
        displayName: this.displayName,
        zoneName: this.zoneName,
        initial: Boolean(initial),
        ts: Date.now(),
      });
    } catch {}
  }

  _handleBroadcastMessage(msg) {
    if (!this.running || !msg || msg.peerId === this.peerId) return;

    const makeBroadcastPeer = (info) => this._ensurePeer({
      peerId: info.peerId,
      encryptionPublicKeyHex: info.encryptionPublicKeyHex || '',
      displayName: info.displayName || 'Browser Tab Peer',
      zoneName: info.zoneName || 'AfterTalk',
      transport: 'broadcast-channel',
      rawDdpMode: this.routedLinkMode,
      sendDDP: (payload) => {
        if (!this._channel) return;
        this._channel.postMessage({
          type: 'ddp',
          peerId: this.peerId,
          targetPeerId: info.peerId,
          payload,
        });
      },
      sendControl: (payload) => {
        if (!this._channel) return;
        this._channel.postMessage({
          type: 'ctrl',
          peerId: this.peerId,
          targetPeerId: info.peerId,
          payload,
        });
      },
      sendFrame: (frame) => {
        if (!this._channel) return;
        this._channel.postMessage({
          type: 'eth',
          peerId: this.peerId,
          targetPeerId: info.peerId,
          frame,
        });
      },
      close: () => {},
    });

    if (msg.type === 'hello' || msg.type === 'hello-ack') {
      const isNew = !this.peers.has(msg.peerId);
      const peer = makeBroadcastPeer(msg);
      peer.displayName = msg.displayName || peer.displayName;
      peer.zoneName = msg.zoneName || peer.zoneName;
      peer.lastSeen = Date.now();

      if (msg.type === 'hello' && (isNew || msg.initial) && this._channel) {
        try {
          this._channel.postMessage({
            type: 'hello-ack',
            peerId: this.peerId,
            encryptionPublicKeyHex: this.identity.encryptionPublicKeyHex,
            displayName: this.displayName,
            zoneName: this.zoneName,
            ts: Date.now(),
          });
        } catch {}
      }
      if (isNew) {
        this._emitEvent({ type: 'peer_connected', peer: this._serializePeer(peer), snapshot: this.snapshot() });
      }
      return;
    }

    if (msg.type === 'bye') {
      this._removePeer(msg.peerId);
      return;
    }

    if (msg.type === 'ddp' && msg.payload) {
      if (msg.targetPeerId && msg.targetPeerId !== this.peerId) return;
      const bytes = msg.payload instanceof Uint8Array ? msg.payload : new Uint8Array(msg.payload);
      if (bytes.byteLength < 13) return;
      const peer = this.peers.get(msg.peerId) || makeBroadcastPeer(msg);
      peer.lastSeen = Date.now();
      peer.rxFrames++;
      peer.rxBytes += bytes.byteLength;
      this.stats.rxFrames++;
      this.stats.rxBytes += bytes.byteLength;
      this.onPeerDDP?.(msg.peerId, bytes);
      return;
    }

    if (msg.type === 'ctrl' && msg.payload) {
      if (msg.targetPeerId && msg.targetPeerId !== this.peerId) return;
      const bytes = msg.payload instanceof Uint8Array ? msg.payload : new Uint8Array(msg.payload);
      if (bytes.byteLength === 0) return;
      const peer = this.peers.get(msg.peerId) || makeBroadcastPeer(msg);
      peer.lastSeen = Date.now();
      this.onPeerControl?.(msg.peerId, bytes);
      return;
    }

    if (msg.type === 'eth' && msg.frame && !this.routedLinkMode) {
      if (msg.targetPeerId && msg.targetPeerId !== this.peerId) return;
      const bytes = msg.frame instanceof Uint8Array ? msg.frame : new Uint8Array(msg.frame);
      if (!this.peers.has(msg.peerId)) {
        makeBroadcastPeer(msg);
      }
      this._deliverRemoteFrame(msg.peerId, bytes);
    }
  }

  _pruneStaleTabPeers() {
    const now = Date.now();
    for (const [peerId, peer] of this.peers.entries()) {
      if (peer.transport === 'broadcast-channel' && now - peer.lastSeen > 12_000) {
        this._removePeer(peerId);
      }
    }
  }

  _pruneStaleDirectoryPeers() {
    const now = Date.now();
    let changed = false;
    for (const [peerId, card] of this.directoryPeers.entries()) {
      if (now - card.seenAtMs > DIRECTORY_TTL_MS) {
        this.directoryPeers.delete(peerId);
        changed = true;
      }
    }
    if (changed) {
      this._emitEvent({ type: 'directory_updated', snapshot: this.snapshot() });
    }
  }

  // -------------------------------------------------------------------------
  // L2 Switch Port Bridging with Split-Horizon Loop Prevention
  // -------------------------------------------------------------------------

  _ensurePeer({
    peerId,
    encryptionPublicKeyHex = '',
    displayName,
    zoneName,
    transport,
    rawDdpMode = false,
    virtualMac = null,
    remoteKnownAddrs = null,
    sessionNonce = null,
    sendDDP = null,
    sendControl = null,
    sendFrame,
    close,
  }) {
    const existing = this.peers.get(peerId);
    if (existing) {
      existing.lastSeen = Date.now();
      return existing;
    }
    const portId = `p2p:${peerId}`;
    const peer = {
      peerId,
      encryptionPublicKeyHex,
      portId,
      displayName,
      zoneName,
      transport,
      rawDdpMode,
      virtualMac: virtualMac || peerVirtualMac(peerId),
      remoteKnownAddrs: remoteKnownAddrs || new Set(),
      _sessionNonce: sessionNonce,
      relayed: false,
      latencyMs: null,
      connectedAt: Date.now(),
      lastSeen: Date.now(),
      txFrames: 0,
      rxFrames: 0,
      txBytes: 0,
      rxBytes: 0,
      sendDDP,
      sendControl,
      sendFrame,
      close,
      detachSwitch: null,
    };
    if (!this.routedLinkMode && this.ethSwitch) {
      peer.detachSwitch = this.ethSwitch.attach(portId, (frame) => {
        if (!this.running) return;
        if (this._injectingFromPeer) return;
        peer.txFrames++;
        peer.txBytes += frame.byteLength;
        this.stats.txFrames++;
        this.stats.txBytes += frame.byteLength;
        try {
          peer.sendFrame(frame);
        } catch {}
      });
    }
    this.peers.set(peerId, peer);
    return peer;
  }

  _injectSwitchFrame(portId, frame) {
    this._injectingFromPeer = true;
    try {
      this.ethSwitch.send(portId, frame);
    } finally {
      this._injectingFromPeer = false;
    }
  }

  _deliverRemoteFrame(peerId, bytes) {
    if (!this.running || bytes.byteLength < 14) return;
    const peer = this.peers.get(peerId);
    if (!peer) return;
    peer.lastSeen = Date.now();
    peer.rxFrames++;
    peer.rxBytes += bytes.byteLength;
    this.stats.rxFrames++;
    this.stats.rxBytes += bytes.byteLength;
    this._injectSwitchFrame(peer.portId, bytes);
  }

  _removePeer(peerId) {
    const peer = this.peers.get(peerId);
    if (!peer) return;
    this.peers.delete(peerId);
    try { peer.detachSwitch?.(); } catch {}
    try { peer.close?.(); } catch {}
    this._emitEvent({ type: 'peer_disconnected', peerId, snapshot: this.snapshot() });
  }

  _serializePeer(peer) {
    return {
      peerId: peer.peerId,
      encryptionPublicKeyHex: peer.encryptionPublicKeyHex || '',
      displayName: peer.displayName,
      zoneName: peer.zoneName,
      transport: peer.transport,
      relayed: Boolean(peer.relayed),
      latencyMs: peer.latencyMs,
      connectedAt: peer.connectedAt,
      txFrames: peer.txFrames,
      rxFrames: peer.rxFrames,
      txBytes: peer.txBytes,
      rxBytes: peer.rxBytes,
    };
  }

  _emitEvent(event) {
    try {
      this.onEvent?.(event);
    } catch {}
  }

  /**
   * Returns a JSON-safe snapshot of the browser P2P fabric (Nostr relays,
   * verified Directory peers, real cryptographic identity, and live peers).
   */
  snapshot() {
    return {
      running: this.running,
      peerId: this.peerId,
      peerCode: this.identity.peerCode,
      fingerprint: this.identity.fingerprint,
      encryptionPublicKeyHex: this.identity.encryptionPublicKeyHex,
      defaultVirtualNetwork: this.identity.defaultVirtualNetwork,
      displayName: this.displayName,
      zoneName: this.zoneName,
      note: this.note,
      visibility: this.visibility,
      roomName: this.roomName,
      broadcastChannelAvailable: Boolean(this._BroadcastChannel),
      webrtcAvailable: Boolean(this._RTCPeerConnection),
      nostrDisabled: this.nostrPool.disabled,
      connectedRelayCount: this.nostrPool.connectedRelayCount(),
      relayStatuses: this.nostrPool.relayStatuses(),
      directoryPeers: Array.from(this.directoryPeers.values()),
      lastOfferCode: this._lastOfferCode,
      lastAnswerCode: this._lastAnswerCode,
      peers: Array.from(this.peers.values()).map((p) => this._serializePeer(p)),
      stats: { ...this.stats },
    };
  }
}
