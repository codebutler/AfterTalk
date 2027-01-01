// p2p-bridge.mjs
// Browser-native AppleTalk P2P fabric for AfterTalk `/demo/`, 100% wire-compatible
// with native Swift `Sources/AppleTalkP2P/` (ZERO Wisp dependency!):
//
// 1. Signaling over Nostr relays, without Wisp (docs/P2P_PROTOCOL.md section 3):
//    - Key cards: the public keys of a peer known only by its peer code
//    - Public Directory: signed presence cards with proof of work
//    - Trust Inbox: `trust_request`, `trust_accepted`, `trust_revoked`, `public_hello`, each signed
//      and sealed to its recipient
//    - Pairwise signals: WebRTC offers and answers, which also agree on the keys that encrypt the
//      `ddp` (unordered) and `ctrl` (ordered) DataChannels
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
  P2P_PROTOCOL_VERSION,
  VERSION_NOTICE_KIND,
  base64ToBytes,
  bytesToBase64,
  bytesToHex,
  clip,
  connectionSecrets,
  createDirectoryCard,
  createInboxMessage,
  defaultBrowserDisplayName,
  defaultVirtualNetwork,
  defaultVirtualNode,
  deriveNodeIdentity,
  hexToBytes,
  inboxTag,
  isInitiator,
  isStoredKind,
  keyCardTag,
  openDirectoryCard,
  openInboxMessage,
  openPairingCode,
  openPairwiseSignal,
  pairwiseTopicHash,
  randomBytes,
  sealPairwiseSignal,
  sha256,
  signPairingCode,
  signPairwiseSignal,
} from './p2p-crypto.mjs';
import { NodePublicKeys, SecureChannel, equalBytes, newSessionKeyPair, openKeyCard, sealKeyCard, xwing } from './crypto/hybrid.mjs';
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
const DIRECTORY_TTL_MS = 540_000;
const DIRECTORY_MAX_ENTRIES = 500;
const DIRECTORY_PUBLISH_INTERVAL_MS = 180_000;
const KEY_CARD_INTERVAL_MS = 3_600_000;
/** Public keys kept in memory, about 3 KB each. Those of trusted peers are also stored. */
const MAX_KNOWN_KEYS = 1000;
/** Sent by hand, so large enough for keys, signature and session description, but bounded. */
const MAX_PAIRING_CODE_CHARS = 200_000;
// Same limits as native `P2PManager` (`docs/P2P_PROTOCOL.md` §2.4, §3.5, §4.1).
const MAX_INBOUND_GUESTS = 16;
const GUEST_CONNECT_TIMEOUT_MS = 60_000;
const OFFER_LIFETIME_MS = 60_000;
/** How long an approval or revocation that no relay took waits. */
const NOTICE_RETRY_MS = 30_000;
const RECONNECT_MIN_MS = 10_000;
const RECONNECT_MAX_MS = 300_000;
const MAX_HANDLED_SIGNALS_PER_PEER = 1024;
/** Most AppleTalk addresses remembered behind one peer. */
const MAX_KNOWN_ADDRESSES = 1024;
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

/**
 * Writes a pairing code (section 3.6): JSON with the version and the peer ID, which every version
 * keeps, and the signed message.
 */
export function encodeSignalCode(prefix, peerId, frame) {
  const json = JSON.stringify({ version: P2P_PROTOCOL_VERSION, peerId, message: bytesToBase64(frame) });
  return prefix + toBase64Url(textEncoder.encode(json));
}

/** Splits a pairing code without checking its signature. */
export function decodeSignalCode(raw) {
  const text = typeof raw === 'string' ? raw.trim() : '';
  const prefix = [OFFER_PREFIX, ANSWER_PREFIX].find((candidate) => text.startsWith(candidate));
  if (!prefix || text.length > MAX_PAIRING_CODE_CHARS) return null;
  try {
    const { version, peerId, message } = JSON.parse(textDecoder.decode(fromBase64Url(text.slice(prefix.length))));
    if (typeof peerId !== 'string') return null;
    return { kind: prefix === OFFER_PREFIX ? 'offer' : 'answer', version, peerId, frame: base64ToBytes(message) };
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
 * - Nostr NIP-01 relay pool (key cards, Directory, sealed Trust Inbox and pairwise signals)
 * - WebRTC DataChannels (`ddp` + `ctrl`, STUN/TURN), encrypted once more with hybrid keys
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
      onEvent: (ev) => { this._handleNostrEvent(ev).catch(() => {}); },
      onStatusChange: () => {
        this._relaysChanged();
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
    /** @type {Map<string, object>} peerId -> verified Directory card (+ seenAtMs) */
    this.directoryPeers = new Map();
    /** @type {Map<string, { peerID: string, displayName: string, isPublicGuest: boolean }>} */
    this._pairwisePeers = new Map();
    /** @type {Map<string, object>} peerId -> active Nostr WebRTC negotiation */
    this._webrtcSessions = new Map();
    /** Trusted peers that the user disconnected. They stay so until the user connects them or this stops. */
    this._disconnectedPeers = new Set();
    /** @type {Map<string, { timer: any, attempts: number, sessionNonce: string }>} trusted links that are down */
    this._reconnects = new Map();
    /** @type {Map<string, Map<string, number>>} peerId -> digest of a handled signal -> expiry (ms) */
    this._handledSignals = new Map();
    this._storage = opts.storage !== undefined ? opts.storage : defaultStorage();
    /** @type {Map<string, NodePublicKeys>} peerId -> its keys, oldest first */
    this._knownKeys = new Map();
    /** @type {Map<string, string>} topic of a key card that was asked for -> peerId */
    this._keyRequests = new Map();
    /** @type {Map<string, object>} peerId -> action that waits for the peer's keys or for a relay */
    this._waitingActions = new Map();
    this._keyCardRelayCount = 0;
    this._keyCardPublishedAt = -Infinity;
    this._peerKeysKey = `aftertalk.p2p.peer-keys.${this.identity.peerID}`;
    this._loadPeerKeys();
    this._inboxMarksKey = `aftertalk.p2p.inbox-marks.${this.identity.peerID}`;
    /** @type {Map<string, { timestamp: number, digests: string[] }>} newest inbox message per sender */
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
        if (tp?.peerID) this._registerPairwisePeer(tp.peerID, tp.displayName || '', false);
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
    this.nostrPool.subscribe(DIRECTORY_TOPIC_HASH, nowSec - DIRECTORY_TTL_MS / 1000);
    for (const [pid] of this._pairwisePeers.entries()) {
      this.nostrPool.subscribe(pairwiseTopicHash(this.identity.peerID, pid), null);
    }
    this.nostrPool.start();
    this._relaysChanged();

    this._directoryPublishTimer = setInterval(() => {
      if (this.running) this.publishPresenceIfVisible();
    }, DIRECTORY_PUBLISH_INTERVAL_MS);
    this._directoryPublishTimer.unref?.();

    this._pruneTimer = setInterval(() => {
      this._pruneStaleTabPeers();
      this._pruneStaleDirectoryPeers();
      this._pruneUnconnectedGuests();
      this._pruneHandledSignals();
      this._relaysChanged();
      this._replaceUnansweredOffers();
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
    this._disconnectedPeers.clear();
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
    for (const session of this._pendingWebRTC.values()) this._closeWebRTCSession(session);
    this._pendingWebRTC.clear();
    this.directoryPeers.clear();
    this._waitingActions.clear();
    for (const topic of this._keyRequests.keys()) this.nostrPool.unsubscribe(topic);
    this._keyRequests.clear();
    this._keyCardRelayCount = 0;

    this._emitEvent({ type: 'stopped', snapshot: this.snapshot() });
  }

  // -------------------------------------------------------------------------
  // Nostr Directory Presence, Sealed Trust Inbox, and User Actions
  // -------------------------------------------------------------------------

  /** Publishes and retries what had to wait for a relay. Also called now and then. */
  _relaysChanged() {
    if (!this.running) return;
    const count = this.nostrPool.connectedRelayCount();
    const hasNewRelay = count > this._keyCardRelayCount;
    this._keyCardRelayCount = count;
    if (count === 0) return;
    // Relays may not have the key card, or forget it.
    if (hasNewRelay || Date.now() - this._keyCardPublishedAt >= KEY_CARD_INTERVAL_MS) {
      this._keyCardPublishedAt = Date.now();
      this._publishKeyCard().catch(() => {});
    }
    if (!this._initialPresencePublished) {
      this._initialPresencePublished = true;
      this.publishPresenceIfVisible();
    }
    for (const [peerID, action] of Array.from(this._waitingActions)) {
      if (this._knownKeys.has(peerID) && !(action.retryAt > Date.now())) this.handleAction(action).catch(() => {});
    }
  }

  /**
   * Publishes a signed Directory card when visibility is `'discoverable'` or `'public'`. Strictly
   * publishes NOTHING when visibility is `'unlisted'`.
   */
  async publishPresenceIfVisible() {
    if (!this.running || this.nostrPool.disabled) return null;
    if (this.visibility !== 'discoverable' && this.visibility !== 'public') return null;
    this._lastPresencePublishAt = Date.now();
    const content = await createDirectoryCard({
      identity: this.identity,
      displayName: this.displayName,
      zoneName: this.zoneName,
      note: this.note,
      accessMode: this.visibility === 'public' ? 'public' : 'approval',
      services: this.services,
      powDifficulty: this.powDifficulty,
    });
    return this.running ? this.nostrPool.publish(DIRECTORY_TOPIC_HASH, content, true) : null;
  }

  // -------------------------------------------------------------------------
  // Public keys of peers (`docs/P2P_PROTOCOL.md` section 3.2.1)
  // -------------------------------------------------------------------------

  /** Publishes this node's keys, readable for those who know its ID. */
  async _publishKeyCard() {
    const content = await sealKeyCard(this.identity.keys.publicKeys);
    this.nostrPool.publishReplacing(keyCardTag(this.identity.peerID), content, this.identity.keyCardNostrSecret);
  }

  /** Looks for a peer's keys. Relays store them, and also deliver them once the peer publishes them later. */
  _requestKeys(peerID) {
    const topic = keyCardTag(peerID);
    if (this._keyRequests.has(topic)) return;
    this._keyRequests.set(topic, peerID);
    this.nostrPool.subscribe(topic, null);
  }

  /** @returns {boolean} whether the keys had been asked for */
  _stopRequestingKeys(peerID) {
    const topic = keyCardTag(peerID);
    if (!this._keyRequests.delete(topic)) return false;
    this.nostrPool.unsubscribe(topic);
    return true;
  }

  async _handleKeyCard(peerID, content) {
    // Anybody can publish to the topic, but only the right keys have the peer's ID.
    const keys = await openKeyCard(content, peerID);
    if (!keys || !this._keyRequests.has(keyCardTag(peerID))) return;
    this._rememberKeys(keys);
  }

  /** Does what had to wait for a peer's keys. */
  async _continueWithKeys(peerID) {
    const waiting = this._waitingActions.get(peerID);
    if (waiting) {
      await this.handleAction(waiting);
      return;
    }
    const info = this._pairwisePeers.get(peerID);
    if (info) await this.initiateWebRTCConnection(peerID, info.displayName, info.isPublicGuest);
  }

  /**
   * Keeps the keys of a peer, which must have been checked against its ID. They can come from a key
   * card, a Directory card or an inbox message.
   */
  _rememberKeys(keys) {
    const isNew = !this._knownKeys.delete(keys.peerID);
    this._knownKeys.set(keys.peerID, keys);
    if (this._knownKeys.size > MAX_KNOWN_KEYS) {
      const oldest = Array.from(this._knownKeys.keys()).find((peerID) => !this._pairwisePeers.has(peerID));
      if (oldest) this._knownKeys.delete(oldest);
    }
    if (isNew) this._savePeerKeys();
    if (this._stopRequestingKeys(keys.peerID)) this._continueWithKeys(keys.peerID).catch(() => {});
  }

  _loadPeerKeys() {
    try {
      for (const bundle of JSON.parse(this._storage?.getItem(this._peerKeysKey) || '[]')) {
        const keys = new NodePublicKeys(base64ToBytes(bundle));
        this._knownKeys.set(keys.peerID, keys);
      }
    } catch {}
  }

  /** Stores the keys of trusted peers, so that a restart can reach them without a key card. */
  _savePeerKeys() {
    const bundles = Array.from(this._pairwisePeers.values())
      .filter((info) => !info.isPublicGuest && this._knownKeys.has(info.peerID))
      .map((info) => bytesToBase64(this._knownKeys.get(info.peerID).bundle));
    try {
      this._storage?.setItem(this._peerKeysKey, JSON.stringify(bundles));
    } catch {}
  }

  // -------------------------------------------------------------------------
  // User actions
  // -------------------------------------------------------------------------

  /** Signs and seals a Trust Inbox message to a peer whose keys are known. */
  async _sendInboxMessage(kind, peerID, fields = {}) {
    const content = await this._makeInboxMessage(kind, peerID, fields);
    return content ? this.nostrPool.publish(inboxTag(peerID), content, !isStoredKind(kind)).sentCount : 0;
  }

  async _makeInboxMessage(kind, peerID, fields = {}) {
    const recipient = this._knownKeys.get(peerID);
    if (!recipient) return null;
    return createInboxMessage({
      kind,
      identity: this.identity,
      recipient,
      displayName: this.displayName,
      zoneName: this.zoneName,
      powDifficulty: this.powDifficulty,
      ...fields,
    });
  }

  /**
   * Sends an approval or revocation, and reports to the WASI `P2PManager` when a relay has taken it.
   * Until then `action` waits, and runs again after a while unless another one for the peer replaced it.
   */
  async _sendTrustNotice(kind, peerID, action) {
    const waiting = { ...action, retryAt: Date.now() + NOTICE_RETRY_MS };
    this._waitingActions.set(peerID, waiting);
    const content = await this._makeInboxMessage(kind, peerID);
    // Another decision about the peer replaces this one, also while it waits.
    if (!content || this._waitingActions.get(peerID) !== waiting || !(await this.nostrPool.publishConfirmed(inboxTag(peerID), content))) return;
    if (this._waitingActions.get(peerID) === waiting) this._waitingActions.delete(peerID);
    this._deliverInboxMessage({ kind: `${kind}_sent`, fromPeerID: peerID });
  }

  /**
   * Whether an inbox message can go to the peer now. If not, `action` runs again once the peer's
   * keys are known and a relay is connected.
   */
  _canSendNow(peerID, action) {
    if (this._knownKeys.has(peerID) && this.nostrPool.connectedRelayCount() > 0) {
      this._waitingActions.delete(peerID);
      return true;
    }
    this._waitingActions.set(peerID, action);
    if (!this._knownKeys.has(peerID)) this._requestKeys(peerID);
    return false;
  }

  /**
   * Dispatches a structured P2P trust/connection action from WASI `P2PManager` or JS.
   */
  async handleAction(actionObj) {
    if (!actionObj || typeof actionObj.action !== 'string') return;
    const peerID = String(actionObj.peerID || '').toLowerCase();
    if (!hexToBytes(peerID) || peerID.length !== 64) return;
    const displayName = String(actionObj.displayName || this.directoryPeers.get(peerID)?.displayName || '');

    switch (actionObj.action) {
      case 'send_trust_request': {
        // The peer may connect only after it has accepted, when `connect_trusted` registers it.
        if (!this._canSendNow(peerID, actionObj)) return;
        const sentCount = await this._sendInboxMessage('trust_request', peerID, {
          note: actionObj.note || '',
          inviteToken: actionObj.inviteToken || null,
          viaDirectory: String(actionObj.viaDirectory) === 'true',
        });
        if (sentCount > 0) this._deliverInboxMessage({ kind: 'trust_request_sent', fromPeerID: peerID });
        else this._waitingActions.set(peerID, actionObj);
        break;
      }
      case 'cancel_request': {
        if (this._waitingActions.get(peerID)?.action !== 'send_trust_request') break;
        this._waitingActions.delete(peerID);
        if (!this._pairwisePeers.has(peerID)) this._stopRequestingKeys(peerID);
        break;
      }
      case 'connect_public_guest': {
        this._disconnectedPeers.delete(peerID);
        this._registerPairwisePeer(peerID, displayName, true);
        if (!this._canSendNow(peerID, actionObj)) return;
        await this._sendInboxMessage('public_hello', peerID);
        this._broadcastHello(true);
        await this.initiateWebRTCConnection(peerID, displayName, true);
        break;
      }
      case 'accept_public_guest': {
        if (!this._knownKeys.has(peerID) || this.visibility !== 'public') return;
        const known = this._pairwisePeers.get(peerID);
        // A trusted peer is never downgraded to a guest.
        if (known && !known.isPublicGuest) {
          await this.initiateWebRTCConnection(peerID, known.displayName, false);
          break;
        }
        const guests = Array.from(this._pairwisePeers.values()).filter((p) => p.isInbound).length;
        if (!known && guests >= MAX_INBOUND_GUESTS) return;
        this._registerPairwisePeer(peerID, displayName, true);
        this._pairwisePeers.get(peerID).isInbound = true;
        await this.initiateWebRTCConnection(peerID, displayName, true);
        break;
      }
      case 'approve_request': {
        this._disconnectedPeers.delete(peerID);
        this._registerPairwisePeer(peerID, displayName, false);
        if (!this._canSendNow(peerID, actionObj)) return;
        await this._sendTrustNotice('trust_accepted', peerID, actionObj);
        // It may have been revoked while the relay was asked.
        if (!this._isTrusted(peerID)) return;
        await this.initiateWebRTCConnection(peerID, displayName, false);
        break;
      }
      case 'connect_trusted': {
        this._disconnectedPeers.delete(peerID);
        // Trusted again, so a revocation that was not sent yet no longer holds.
        if (this._waitingActions.get(peerID)?.action === 'revoke_peer') this._waitingActions.delete(peerID);
        this._registerPairwisePeer(peerID, displayName, false);
        this._broadcastHello(true);
        await this.initiateWebRTCConnection(peerID, displayName, false);
        break;
      }
      case 'revoke_peer': {
        this._disconnectedPeers.delete(peerID);
        this.disconnectWebRTCPeer(peerID, true);
        // A link made by hand has no session there. Another tab would say hello again at once.
        if (this.peers.get(peerID)?.transport === 'webrtc-manual') this._removePeer(peerID);
        this._unregisterPairwisePeer(peerID);
        if (String(actionObj.notify) !== 'true' || !this._canSendNow(peerID, actionObj)) return;
        await this._sendTrustNotice('trust_revoked', peerID, actionObj);
        break;
      }
      case 'send_version_notice': {
        await this._sendInboxMessage(VERSION_NOTICE_KIND, peerID, { displayName: '', zoneName: '' });
        break;
      }
      case 'disconnect_peer': {
        // Another tab of this browser says hello every few seconds, so it always has to be kept away.
        const isTab = this.peers.get(peerID)?.transport === 'broadcast-channel';
        if (isTab || String(actionObj.stay) === 'true') this._disconnectedPeers.add(peerID);
        // Tell the peer this is deliberate; it would otherwise try to reconnect.
        this.disconnectWebRTCPeer(peerID, this._webrtcSessions.has(peerID));
        // Links made by hand and other tabs have no session there.
        this._removePeer(peerID);
        if (isTab) this._broadcastHello();
        break;
      }
      default:
        break;
    }
  }

  _registerPairwisePeer(peerID, displayName, isPublicGuest) {
    const key = String(peerID).toLowerCase();
    const existing = this._pairwisePeers.get(key);
    this._pairwisePeers.set(key, {
      peerID: key,
      displayName: displayName || existing?.displayName || key.slice(0, 8),
      isPublicGuest: Boolean(isPublicGuest),
      isInbound: Boolean(isPublicGuest && existing?.isInbound),
      registeredAtMs: existing?.registeredAtMs ?? Date.now(),
    });
    if (!isPublicGuest && (!existing || existing.isPublicGuest)) this._savePeerKeys();
    if (this.running) {
      this.nostrPool.subscribe(pairwiseTopicHash(this.identity.peerID, key), null);
    }
  }

  _unregisterPairwisePeer(peerID) {
    const key = String(peerID).toLowerCase();
    if (this._pairwisePeers.delete(key)) this._savePeerKeys();
    this._waitingActions.delete(key);
    this._stopRequestingKeys(key);
    if (this.running) {
      this.nostrPool.unsubscribe(pairwiseTopicHash(this.identity.peerID, key));
    }
  }

  _isTrusted(peerID) {
    return this._pairwisePeers.get(peerID)?.isPublicGuest === false;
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
      return new Map(entries.filter(([, mark]) => Number.isSafeInteger(mark?.timestamp) && Array.isArray(mark.digests)));
    } catch {
      return new Map();
    }
  }

  /**
   * Records an inbox message as handled. Relays deliver stored messages again at every start;
   * an old `trust_revoked` must not undo a later approval.
   * @returns {boolean} false if it was handled before or is older than the last one handled
   */
  _markInboxMessageHandled(msg, digest) {
    const mark = this._inboxMarks.get(msg.fromPeerID);
    if (mark && msg.timestamp <= mark.timestamp) {
      if (msg.timestamp < mark.timestamp || mark.digests.includes(digest) || mark.digests.length >= 16) {
        return false;
      }
      mark.digests.push(digest);
    } else {
      this._inboxMarks.set(msg.fromPeerID, { timestamp: msg.timestamp, digests: [digest] });
    }
    if (this._inboxMarks.size > MAX_INBOX_MARKS) {
      // Marks older than the relays' retention protect nothing any more; then the oldest goes, but
      // that of a trusted peer last: strangers can send as many messages as they like.
      const isTrusted = (peerID) => this._pairwisePeers.get(peerID)?.isPublicGuest === false;
      const expired = Math.floor(Date.now() / 1000) - INBOX_RETENTION_SECONDS;
      const byAge = Array.from(this._inboxMarks.entries())
        .filter(([peerID]) => peerID !== msg.fromPeerID)
        .sort((a, b) => isTrusted(a[0]) - isTrusted(b[0]) || a[1].timestamp - b[1].timestamp);
      byAge.forEach(([peerID, { timestamp }], i) => {
        if (i === 0 || timestamp < expired) this._inboxMarks.delete(peerID);
      });
    }
    // Everybody can send answers without proof of work. Those of unknown peers change nothing, so they are
    // only written down with the next message that matters.
    if (msg.kind !== 'trust_request' && !this._pairwisePeers.has(msg.fromPeerID)) return true;
    try {
      this._storage?.setItem(this._inboxMarksKey, JSON.stringify(Array.from(this._inboxMarks.entries())));
    } catch {}
    return true;
  }

  /** Records the digest of a message that relays do not store. Returns false if it came before. */
  _markSignalHandled(peerID, digest) {
    let handled = this._handledSignals.get(peerID);
    if (!handled) {
      handled = new Map();
      this._handledSignals.set(peerID, handled);
    }
    const now = Date.now();
    for (const [handledDigest, expiry] of handled) {
      if (expiry <= now) handled.delete(handledDigest);
    }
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

    // 2. Personal sealed Trust Inbox
    if (ev.topicTag === inboxTag(this.identity.peerID)) {
      await this._handleInboxEvent(ev.content);
      return;
    }

    // 3. The keys of a peer that was asked for
    const keyCardPeer = this._keyRequests.get(ev.topicTag);
    if (keyCardPeer) {
      await this._handleKeyCard(keyCardPeer, ev.content);
      return;
    }

    // 4. Pairwise WebRTC signaling
    for (const [pid, info] of this._pairwisePeers.entries()) {
      if (ev.topicTag === pairwiseTopicHash(this.identity.peerID, pid)) {
        await this._handlePairwiseEvent(info, ev.content);
        return;
      }
    }
  }

  _handleDirectoryCardEvent(content) {
    const opened = openDirectoryCard(content, { minPowDifficulty: Math.min(this.powDifficulty, 8) });
    if (!opened || opened.sender.peerID === this.identity.peerID) return;
    const key = opened.sender.peerID;
    this._rememberKeys(opened.sender);
    const isNewPeer = !this.directoryPeers.has(key);
    const { version, ...card } = opened.card;
    this.directoryPeers.set(key, { peerID: key, ...card, protocolVersion: version, seenAtMs: Date.now() });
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
    const opened = await openInboxMessage(content, this.identity, {
      minPowDifficulty: Math.min(this.powDifficulty, 8),
    });
    if (!this.running || !opened || opened.message.fromPeerID === this.identity.peerID) return;
    const { message, sender, digest } = opened;
    if (message.kind === VERSION_NOTICE_KIND || message.kind === 'other_version') {
      // An unknown kind, or nonsense.
      if (message.protocolVersion === P2P_PROTOCOL_VERSION) return;
    }
    if (message.kind === VERSION_NOTICE_KIND) {
      // A relay may deliver a notice again; it must not end a later visit.
      if (!this._markSignalHandled(message.fromPeerID, digest)) return;
    } else if (message.kind !== 'other_version') {
      const isNew = isStoredKind(message.kind)
        ? this._markInboxMessageHandled(message, digest)
        : this._markSignalHandled(message.fromPeerID, digest);
      if (!isNew) return;
    }
    // Before Swift sees the message, because it may answer.
    this._rememberKeys(sender);
    this._deliverInboxMessage(message);
  }

  /** Hands a message to WASI `P2PManager`, or to a JS test listener. */
  _deliverInboxMessage(message) {
    try {
      this.onInboxMessage?.(message);
    } catch {}
    this._emitEvent({ type: 'inbox_message', message, snapshot: this.snapshot() });
  }

  // -------------------------------------------------------------------------
  // Automatic Nostr WebRTC DataChannel Negotiation (`ddp` + `ctrl`, ZERO Wisp!)
  // -------------------------------------------------------------------------

  /**
   * Offers a peer a connection. If its keys are not known yet, they are looked for, and the offer
   * follows when they arrive.
   */
  async initiateWebRTCConnection(peerID, displayName, isPublicGuest = false) {
    if (!this.running || !this._RTCPeerConnection) return;
    const key = String(peerID).toLowerCase();
    if (this._disconnectedPeers.has(key)) return;
    if (this._webrtcSessions.has(key) || this.peers.get(key)?.transport === 'webrtc') return;
    this._registerPairwisePeer(key, displayName, isPublicGuest);
    if (!this._knownKeys.has(key)) {
      this._requestKeys(key);
      return;
    }

    const session = this._makeSession({ peerID: key, displayName, isPublicGuest, isOfferer: true });
    this._webrtcSessions.set(key, session);
    try {
      this._openDataChannels(session);
      const sdp = await this._createLocalDescription(session, 'offer');
      session.offerKey = newSessionKeyPair();
      const offer = await signPairwiseSignal({
        kind: 'offer', sessionNonce: session.sessionNonce, sdp, keyExchange: session.offerKey.publicKey,
      }, this.identity, this._knownKeys.get(key));
      // Verify session wasn't superseded while gathering ICE
      if (this._webrtcSessions.get(key) !== session) return;
      session.offer = offer;
      session.offerReachedRelay = await this._publishSignal(key, offer);
    } catch (err) {
      if (this._webrtcSessions.get(key) === session) {
        this._webrtcSessions.delete(key);
        this._closeWebRTCSession(session);
      }
      throw err;
    }
  }

  /** A connection that is being made or in use. Not registered yet. */
  _makeSession({ peerID, displayName, zoneName, isPublicGuest, isOfferer, sessionNonce, transport = 'webrtc' }) {
    const session = {
      peerID,
      displayName: displayName || this.directoryPeers.get(peerID)?.displayName || peerID?.slice(0, 8),
      zoneName: zoneName || this.directoryPeers.get(peerID)?.zoneName || 'AfterTalk',
      isPublicGuest: Boolean(isPublicGuest),
      sessionNonce: sessionNonce || generateRandomHex(8),
      transport,
      isOfferer,
      createdAtMs: Date.now(),
      answered: !isOfferer,
      /** The signed offer of this side, and the one-time key pair it announced. */
      offer: null,
      offerKey: null,
      offerReachedRelay: false,
      /** One `SecureChannel` for each DataChannel, once both sides have agreed on the keys. */
      secure: null,
      pc: new this._RTCPeerConnection({ iceServers: this.iceServers }),
      ddpDc: null,
      ctrlDc: null,
      pendingDdp: [],
      pendingCtrl: [],
      isClosed: false,
    };
    session.pc.onconnectionstatechange = () => {
      if (session.pc.connectionState === 'failed' || session.pc.connectionState === 'closed') this._linkLost(session);
    };
    return session;
  }

  /** Creates the DataChannels of the offering side. */
  _openDataChannels(session) {
    session.ddpDc = session.pc.createDataChannel('ddp', { ordered: false, maxRetransmits: 0 });
    session.ctrlDc = session.pc.createDataChannel('ctrl', { ordered: true });
    this._attachDataChannel(session, session.ddpDc, 'ddp');
    this._attachDataChannel(session, session.ctrlDc, 'ctrl');
  }

  /** Accepts the DataChannels `ddp` and `ctrl` of the offering side, and no others. */
  _acceptDataChannels(session) {
    session.pc.ondatachannel = ({ channel }) => {
      const kind = String(channel.label || '').toLowerCase();
      if (kind !== 'ddp' && kind !== 'ctrl') return;
      session[`${kind}Dc`] = channel;
      this._attachDataChannel(session, channel, kind);
    };
  }

  /** Makes the local offer or answer, and waits for its ICE candidates. */
  async _createLocalDescription(session, kind, iceTimeoutMs = this.iceServers.length > 0 ? 2500 : 800) {
    const { pc } = session;
    const description = kind === 'offer' ? await pc.createOffer() : await pc.createAnswer();
    await pc.setLocalDescription(description);
    await this._waitForIceGathering(pc, iceTimeoutMs, session);
    return pc.localDescription?.sdp || description.sdp;
  }

  /**
   * Encrypts the DataChannels of a session (`docs/P2P_PROTOCOL.md` section 4.4). Must run before the
   * other side can send, so before the answer goes out or is applied.
   */
  _secureSession(session, secrets) {
    const secureChannel = (name, isStrict, receive) => new SecureChannel({
      secrets,
      name,
      role: session.isOfferer ? 'initiator' : 'responder',
      isStrict,
      send: (record) => {
        const dc = session[`${name}Dc`];
        if (dc?.readyState === 'open') dc.send(record);
      },
      receive,
      fail: () => this._linkLost(session),
    });
    session.secure = {
      ddp: secureChannel('ddp', false, (message) => this._receiveDDP(session, message)),
      ctrl: secureChannel('ctrl', true, (message) => this._receiveControl(session, message)),
    };
  }

  async _handlePairwiseEvent({ peerID: key }, content) {
    const keys = this._knownKeys.get(key);
    if (!this._RTCPeerConnection) return;
    if (!keys) {
      // Once they arrive, this side offers a connection.
      this._requestKeys(key);
      return;
    }
    const opened = await openPairwiseSignal(content, this.identity, keys);
    const peerInfo = this._pairwisePeers.get(key);
    if (!opened || !this.running || !peerInfo) return;
    const { signal, hash } = opened;
    // Every signal is sealed anew, so the same ciphertext twice is a replay.
    if (!this._markSignalHandled(key, bytesToHex(sha256(base64ToBytes(content))))) return;
    if (signal.version !== P2P_PROTOCOL_VERSION) {
      this._deliverInboxMessage({
        kind: 'other_version', fromPeerID: key, protocolVersion: signal.version, isFresh: true,
      });
      return;
    }

    const existing = this._webrtcSessions.get(key);
    switch (signal.kind) {
      case 'offer':
        await this._handleOffer(peerInfo, signal, hash, existing);
        break;
      case 'answer': {
        if (!signal.sdp || !existing || existing.sessionNonce !== signal.sessionNonce
            || !existing.isOfferer || existing.answered || !existing.offer) return;
        await this._applyAnswer(existing, signal, hash);
        break;
      }
      case 'bye': {
        // Only for the session it was sent in; a late one must not end its successor.
        const current = existing?.sessionNonce ?? this._reconnects.get(key)?.sessionNonce;
        if (current && signal.sessionNonce === current) this.disconnectWebRTCPeer(key, false);
        break;
      }
      default:
        break;
    }
  }

  async _handleOffer(peerInfo, signal, offerHash, existing) {
    const key = peerInfo.peerID;
    if (!signal.sdp || !signal.keyExchange) return;
    if (this._disconnectedPeers.has(key)) {
      // The user disconnected this peer. It learns that, and does not offer again on its own.
      const bye = { kind: 'bye', sessionNonce: signal.sessionNonce };
      await this._publishSignal(key, await signPairwiseSignal(bye, this.identity, this._knownKeys.get(key)));
      return;
    }
    if (existing) {
      if (existing.sessionNonce === signal.sessionNonce && existing.answered) return;
      // The peer gave this offer up when it answered ours; relays do not keep the order (NIP-01).
      // Both times are from the peer's clock.
      if (signal.timestamp <= existing.answerTimestamp) return;
      if (existing.isOfferer && !existing.answered && isInitiator(this.identity.peerID, key)) {
        if (Date.now() - existing.createdAtMs > OFFER_LIFETIME_MS) {
          // The peer was offline when this offer was made; its ICE candidates are stale.
          this._webrtcSessions.delete(key);
          this._closeWebRTCSession(existing);
          await this.initiateWebRTCConnection(key, peerInfo.displayName, peerInfo.isPublicGuest);
        } else if (existing.offer) {
          // Impolite initiator wins glare: re-send our offer if ready, or let our in-flight
          // ICE gather publish it without closing our active RTCPeerConnection!
          await this._publishSignal(key, existing.offer);
        }
        return;
      }
      // Polite peer yields (or replacing stale session)
      this._webrtcSessions.delete(key);
      this._closeWebRTCSession(existing);
      if (this.peers.get(key)?.transport === 'webrtc') this._removePeer(key);
    }

    const session = this._makeSession({ ...peerInfo, isOfferer: false, sessionNonce: signal.sessionNonce });
    this._webrtcSessions.set(key, session);
    this._acceptDataChannels(session);
    try {
      await session.pc.setRemoteDescription({ type: 'offer', sdp: signal.sdp });
      const sdp = await this._createLocalDescription(session, 'answer');
      const { cipherText, sharedSecret } = xwing.encapsulate(signal.keyExchange);
      const answer = await signPairwiseSignal({
        kind: 'answer', sessionNonce: signal.sessionNonce, sdp, keyExchange: cipherText, offerHash,
      }, this.identity, this._knownKeys.get(key));
      if (this._webrtcSessions.get(key) !== session) return;
      this._secureSession(session, connectionSecrets(sharedSecret, offerHash, answer.hash));
      await this._publishSignal(key, answer);
    } catch {
      if (this._webrtcSessions.get(key) === session) {
        this._webrtcSessions.delete(key);
        this._closeWebRTCSession(session);
      }
    }
  }

  /** Completes a session that this side offered. Ignores an answer to any other offer. */
  async _applyAnswer(session, { sdp, keyExchange, offerHash, timestamp }, answerHash) {
    if (!keyExchange || !offerHash || !equalBytes(offerHash, session.offer.hash)) return false;
    let sharedSecret;
    try {
      sharedSecret = xwing.decapsulate(keyExchange, session.offerKey.secretKey);
    } catch {
      return false;
    }
    session.answered = true;
    session.answerTimestamp = timestamp;
    session.offerKey = null;
    this._secureSession(session, connectionSecrets(sharedSecret, session.offer.hash, answerHash));
    try {
      await session.pc.setRemoteDescription({ type: 'answer', sdp });
    } catch {
      this._linkLost(session);
      return false;
    }
    return true;
  }

  /**
   * Makes a new offer to trusted peers that did not answer the last one: at once when no relay got
   * it, and otherwise when it is too old, with growing pauses. Relays do not store offers.
   */
  _replaceUnansweredOffers() {
    if (this.nostrPool.connectedRelayCount() === 0) return;
    for (const session of Array.from(this._webrtcSessions.values())) {
      if (!session.isOfferer || session.answered || !session.offer || session.isPublicGuest) continue;
      if (!session.offerReachedRelay) {
        this._webrtcSessions.delete(session.peerID);
        this._closeWebRTCSession(session);
        this.initiateWebRTCConnection(session.peerID, session.displayName, false).catch(() => {});
      } else if (Date.now() - session.createdAtMs > OFFER_LIFETIME_MS) {
        this._linkLost(session);
      }
    }
  }

  /** Seals a signed signal and publishes it. Resolves with whether a relay got it. */
  async _publishSignal(peerID, signed) {
    const content = await sealPairwiseSignal(signed, this._knownKeys.get(peerID));
    return this.nostrPool.publish(pairwiseTopicHash(this.identity.peerID, peerID), content, true).sentCount > 0;
  }

  /** Ends a session whose connection failed or was tampered with. Trusted links are offered again. */
  _linkLost(session) {
    if (this.peers.get(session.peerID)?._sessionNonce === session.sessionNonce) this._removePeer(session.peerID);
    const isCurrent = this._webrtcSessions.get(session.peerID) === session;
    if (isCurrent) this._webrtcSessions.delete(session.peerID);
    this._closeWebRTCSession(session);
    if (isCurrent) this._scheduleReconnect(session);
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
      this.initiateWebRTCConnection(key, current.displayName, false).catch(() => {});
    }, delay);
    timer.unref?.();
    this._reconnects.set(key, { timer, attempts, sessionNonce: session.sessionNonce });
  }

  _cancelReconnect(peerID) {
    clearTimeout(this._reconnects.get(peerID)?.timer);
    this._reconnects.delete(peerID);
  }

  _attachDataChannel(session, dc, channelKind) {
    dc.binaryType = 'arraybuffer';
    let handledOpen = false;
    const handleOpen = () => {
      // A channel opens only after the answer, which brings the keys.
      if (handledOpen || dc.readyState !== 'open' || !session.secure) return;
      handledOpen = true;
      const secure = session.secure[channelKind];
      if (channelKind === 'ctrl') {
        if (this.routedLinkMode) {
          // Flush any control frames (`hello`, `routesSync`) queued by WASI `P2PRouterPort`
          // while `"ctrl"` was finishing DCEP OPEN; WASI owns the control protocol.
          for (const message of session.pendingCtrl.splice(0)) secure.send(message);
          return;
        }
        // Standalone JS mode: send standard `P2PControlMessage.hello` JSON so native `P2PRouterPort` learns our virtual net
        secure.send(textEncoder.encode(JSON.stringify({
          hello: {
            peerID: this.identity.peerID,
            displayName: this.displayName,
            zoneName: this.zoneName,
            virtualNetwork: this.identity.defaultVirtualNetwork,
            localNode: this.identity.defaultVirtualNode,
          },
        })));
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
          secure.send(rawDdp);
        } else if (session.pendingDdp.length < 64) {
          session.pendingDdp.push(rawDdp.slice());
        }
      };
      const sendCtrlBytes = (ctrlBytes) => {
        if (session.ctrlDc?.readyState === 'open') {
          session.secure.ctrl.send(ctrlBytes);
        } else if (session.pendingCtrl.length < 64) {
          session.pendingCtrl.push(ctrlBytes.slice());
        }
      };

      const peer = this._ensurePeer({
        peerId: session.peerID,
        displayName: session.displayName,
        zoneName: session.zoneName,
        transport: session.transport,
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
          secure.send(rawDdp);
        },
        close: () => {
          this._closeWebRTCSession(session);
        },
      });
      if (this.routedLinkMode) {
        for (const packet of session.pendingDdp.splice(0)) secure.send(packet);
      }
      if (this._pendingWebRTC.get(session.sessionNonce) === session) this._pendingWebRTC.delete(session.sessionNonce);
      this._emitEvent({ type: 'peer_connected', peer: this._serializePeer(peer), snapshot: this.snapshot() });
    };

    dc.onopen = handleOpen;

    dc.onmessage = ({ data }) => {
      if (typeof data === 'string') return;
      session.secure?.[channelKind].handleRecord(data instanceof Uint8Array ? data : new Uint8Array(data));
    };

    dc.onclose = () => {
      if (channelKind === 'ddp') this._linkLost(session);
    };

    if (dc.readyState === 'open') {
      queueMicrotask(handleOpen);
    }
  }

  /** Takes a decrypted message of the `ctrl` channel. */
  _receiveControl(session, bytes) {
    if (this.routedLinkMode) this.onPeerControl?.(session.peerID, bytes);
    let hello;
    try {
      hello = JSON.parse(textDecoder.decode(bytes))?.hello;
    } catch {
      return;
    }
    const peer = this.peers.get(session.peerID);
    // Networks 1 to 65534 and nodes 1 to 253 (*Inside AppleTalk, 2nd Ed.*, Ch. 4).
    const isIn = (value, last) => Number.isInteger(value) && value >= 1 && value <= last;
    if (!peer || !isIn(hello?.virtualNetwork, 0xfffe) || !isIn(hello.localNode, 0xfd)) return;
    this._rememberAddress(peer, hello.virtualNetwork, hello.localNode);
    if (hello.displayName && typeof hello.displayName === 'string') peer.displayName = clip(hello.displayName, 48);
    if (hello.zoneName && typeof hello.zoneName === 'string') peer.zoneName = clip(hello.zoneName, 32);
  }

  /** Notes an AppleTalk address behind the peer. The oldest one goes when there are too many. */
  _rememberAddress(peer, network, node) {
    const known = peer.remoteKnownAddrs;
    if (!known) return;
    known.add(`${network}.${node}`);
    if (known.size > MAX_KNOWN_ADDRESSES) known.delete(known.values().next().value);
  }

  /** Takes a decrypted datagram of the `ddp` channel. */
  _receiveDDP(session, bytes) {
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
      this._rememberAddress(peer, srcNet, srcNode);
    }
    const dstNet = (bytes[4] << 8) | bytes[5];
    const dstNode = bytes[8];
    const dstMac = dstNode === 0xff
      ? ETHERTALK_MULTICAST_MAC
      : (this._localAppleTalkMacs.get(`${dstNet}.${dstNode}`) || ETHERTALK_MULTICAST_MAC);
    this._deliverRemoteFrame(session.peerID, wrapRawDDPInEtherTalkFrame(bytes, dstMac, peer.virtualMac));
  }

  disconnectWebRTCPeer(peerID, sendBye = false) {
    const key = String(peerID).toLowerCase();
    const session = this._webrtcSessions.get(key);
    const keys = this._knownKeys.get(key);
    if (sendBye && keys && this.running) {
      signPairwiseSignal({ kind: 'bye', sessionNonce: session?.sessionNonce || '' }, this.identity, keys)
        .then((signed) => this._publishSignal(key, signed))
        .catch(() => {});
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
    if (session.isClosed) return;
    session.isClosed = true;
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

    const session = this._makeSession({ isOfferer: true, displayName: 'WebRTC Peer', transport: 'webrtc-manual' });
    this._pendingWebRTC.set(session.sessionNonce, session);
    this._openDataChannels(session);
    const sdp = await this._createLocalDescription(session, 'offer', iceTimeoutMs);
    session.offerKey = newSessionKeyPair();
    session.offer = await signPairingCode({
      sessionNonce: session.sessionNonce,
      displayName: this.displayName,
      zoneName: this.zoneName,
      sdp,
      keyExchange: session.offerKey.publicKey,
    }, this.identity);
    const code = encodeSignalCode(OFFER_PREFIX, this.identity.peerID, session.offer.frame);
    this._lastOfferCode = code;
    this._emitEvent({ type: 'offer_created', code, snapshot: this.snapshot() });
    return code;
  }

  async acceptWebRTCSignal(signalCode, iceTimeoutMs = 2500) {
    if (!this._RTCPeerConnection) {
      throw new Error('WebRTC RTCPeerConnection is unavailable in this environment');
    }
    const code = decodeSignalCode(signalCode);
    if (!code) {
      throw new Error('Invalid AfterTalk WebRTC offer/answer code');
    }
    if (code.version !== P2P_PROTOCOL_VERSION) {
      throw new Error('This code is from another version of AfterTalk. Both sides need the same version.');
    }
    const { kind } = code;
    const opened = openPairingCode(code.frame, kind === 'answer' ? this.identity.keys.publicKeys : null);
    if (!opened || opened.sender.peerID !== code.peerId || !opened.fields.sessionNonce) {
      throw new Error('This code is damaged or made for somebody else.');
    }
    const { fields, sender, hash } = opened;
    const { peerID } = sender;
    if (!this.running) this.start();
    this._disconnectedPeers.delete(peerID);

    if (kind === 'answer') {
      const session = this._pendingWebRTC.get(fields.sessionNonce);
      if (!session?.offer || session.answered) {
        throw new Error('No matching pending WebRTC offer found for this answer code');
      }
      Object.assign(session, {
        peerID,
        displayName: String(fields.displayName || 'Remote Peer'),
        zoneName: String(fields.zoneName || 'AfterTalk'),
      });
      if (!await this._applyAnswer(session, fields, hash)) {
        throw new Error('This answer code belongs to another offer.');
      }
      this._emitEvent({ type: 'answer_accepted', peerId: peerID, snapshot: this.snapshot() });
      return { kind: 'connected', peerId: peerID };
    }

    const session = this._makeSession({
      peerID,
      displayName: String(fields.displayName || 'Remote Peer'),
      zoneName: String(fields.zoneName || ''),
      sessionNonce: String(fields.sessionNonce),
      isOfferer: false,
      transport: 'webrtc-manual',
    });
    this._pendingWebRTC.set(session.sessionNonce, session);
    this._acceptDataChannels(session);
    await session.pc.setRemoteDescription({ type: 'offer', sdp: fields.sdp });
    const sdp = await this._createLocalDescription(session, 'answer', iceTimeoutMs);
    const { cipherText, sharedSecret } = xwing.encapsulate(fields.keyExchange);
    const answer = await signPairingCode({
      sessionNonce: session.sessionNonce,
      displayName: this.displayName,
      zoneName: this.zoneName,
      sdp,
      keyExchange: cipherText,
      offerHash: hash,
    }, this.identity, sender);
    this._secureSession(session, connectionSecrets(sharedSecret, hash, answer.hash));
    const answerCode = encodeSignalCode(ANSWER_PREFIX, this.identity.peerID, answer.frame);
    this._lastAnswerCode = answerCode;
    this._emitEvent({ type: 'answer_created', code: answerCode, peerId: peerID, snapshot: this.snapshot() });
    return { kind: 'answer', answerCode, peerId: peerID };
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
        displayName: this.displayName,
        zoneName: this.zoneName,
        initial: Boolean(initial),
        // Whom the user disconnected here: that tab ends the link as well.
        refused: [...this._disconnectedPeers],
        ts: Date.now(),
      });
    } catch {}
  }

  _handleBroadcastMessage(msg) {
    if (!this.running || !msg || msg.peerId === this.peerId || this._disconnectedPeers.has(msg.peerId)) return;
    if (msg.refused?.includes(this.peerId)) {
      if (this.peers.get(msg.peerId)?.transport === 'broadcast-channel') this._removePeer(msg.peerId);
      return;
    }

    const makeBroadcastPeer = (info) => this._ensurePeer({
      peerId: info.peerId,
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
