// p2p-crypto.mjs
// Identities and signaling messages of the browser peer, with the same bytes as `Sources/AppleTalkP2P`:
// peer codes, Directory cards, Trust Inbox messages, pairwise signals and the Nostr events that
// carry them. `docs/P2P_PROTOCOL.md` sections 2 and 3 describe the formats. The algorithms are in
// `crypto/hybrid.mjs`.

import {
  NodePublicKeys,
  SessionSecrets,
  base64ToBytes,
  bytesToBase64,
  bytesToHex,
  concatBytes,
  deriveNodeSecret,
  hexToBytes,
  nodeKeysFromSeed,
  openSealedFrame,
  parseSignedMessage,
  randomBytes,
  sealFrame,
  sha256,
  signMessage,
  utf8,
  verifyMessage,
} from './crypto/hybrid.mjs';
import { peerCodeFor, peerIDToBytes } from './crypto/bech32.mjs';
import { topicHash } from './crypto/nostr.mjs';

export { peerCodeFor, peerIDToBytes } from './crypto/bech32.mjs';
export {
  DEFAULT_NOSTR_RELAYS, buildSignedNostrEvent, keyCardTag, topicHash, verifyNostrEvent,
} from './crypto/nostr.mjs';
export { base64ToBytes, bytesToBase64, bytesToHex, concatBytes, hexToBytes, randomBytes, sha256 };

const textDecoder = new TextDecoder('utf-8', { fatal: true });

const secondsNow = () => Math.floor(Date.now() / 1000);

// ---------------------------------------------------------------------------
// Node identity (docs/P2P_PROTOCOL.md section 2)
// ---------------------------------------------------------------------------

export function fingerprintForPeerID(peerID) {
  const id = peerIDToBytes(peerID);
  if (!id) return String(peerID || '').slice(0, 8).toUpperCase();
  const digits = bytesToHex(sha256(id).subarray(0, 4)).toUpperCase();
  return `${digits.slice(0, 4)}-${digits.slice(4)}`;
}

/**
 * Derives a concise, deterministic, 14-byte ASCII display name (`"AfterTalk-<4HEX>"`)
 * from an identity's short hex fingerprint (e.g., `"A7F2-91C4"` -> `"AfterTalk-A7F2"`).
 *
 * Matches Swift `NodeIdentity.defaultBrowserDisplayName(fingerprint:)` byte-for-byte:
 * - Strips non-hex ASCII characters and uppercases the fingerprint (`a7f2-91c4` -> `A7F2`).
 * - Takes the first 4 uppercase hex digits (right-padding with `'0'` if shorter than 4).
 * - Formats as `"AfterTalk-<4HEX>"` (14 ASCII bytes, well within the 31-byte AppleTalk
 *   NBP/AFP name limit).
 *
 * @param {string} fingerprint
 * @returns {string}
 */
export function defaultBrowserDisplayName(fingerprint) {
  const raw = String(fingerprint ?? '');
  let hex = '';
  for (let i = 0; i < raw.length && hex.length < 4; i++) {
    const code = raw.charCodeAt(i);
    if (code >= 0x30 && code <= 0x39) {
      hex += raw[i];
    } else if (code >= 0x41 && code <= 0x46) {
      hex += raw[i];
    } else if (code >= 0x61 && code <= 0x66) {
      hex += String.fromCharCode(code - 32);
    }
  }
  return `AfterTalk-${hex.padEnd(4, '0')}`;
}

/** The AppleTalk network that a node uses unless it is taken (section 2.3). */
export function defaultVirtualNetwork(id) {
  const hash = sha256(concatBytes(utf8('aftertalk.net.v1:'), id));
  return 10000 + (((hash[0] << 8) | hash[1]) % 55000);
}

export function defaultVirtualNode(id) {
  return 1 + (sha256(concatBytes(utf8('aftertalk.node.v1:'), id))[0] % 253);
}

/**
 * Derives a node's identity from its 32-byte seed, or from a new random one. Matches
 * `NodeIdentity(seed:)` in Swift.
 *
 * @param {Uint8Array|string|null} [seedInput] bytes or 64 hex digits
 */
export function deriveNodeIdentity(seedInput = null) {
  const seed = !seedInput ? randomBytes(32) : typeof seedInput === 'string' ? hexToBytes(seedInput) : seedInput.slice();
  if (seed?.length !== 32) throw new Error('Expected a seed of 32 bytes');
  const keys = nodeKeysFromSeed(seed);
  const { id, peerID } = keys.publicKeys;
  return {
    seed,
    seedHex: bytesToHex(seed),
    keys,
    peerID,
    peerCode: peerCodeFor(peerID),
    fingerprint: fingerprintForPeerID(peerID),
    defaultVirtualNetwork: defaultVirtualNetwork(id),
    defaultVirtualNode: defaultVirtualNode(id),
    /** Signs the relay events that carry the key card, so that a newer card replaces the old one. */
    keyCardNostrSecret: deriveNodeSecret(seed, 'nostr-key-card'),
  };
}

// ---------------------------------------------------------------------------
// Topics (section 3.1)
// ---------------------------------------------------------------------------

export const DIRECTORY_TOPIC_HASH = topicHash('aftertalk.directory.v2');

export function inboxTag(peerID) {
  return topicHash(`aftertalk.inbox.v2:${peerID}`);
}

export function pairwiseTopicHash(peerA, peerB) {
  const [lo, hi] = peerA <= peerB ? [peerA, peerB] : [peerB, peerA];
  return topicHash(`aftertalk.pair.v2:${lo}:${hi}`);
}

export function isInitiator(localPeerID, remotePeerID) {
  return localPeerID > remotePeerID;
}

// ---------------------------------------------------------------------------
// Signed messages (section 3)
// ---------------------------------------------------------------------------

/**
 * The one version number of the AfterTalk P2P protocol, `P2PProtocol.version` in Swift. Peers work
 * together only if theirs are equal. `docs/P2P_PROTOCOL.md` section 3.0 says when to raise it, and
 * which formats must never change because they tell the versions apart.
 */
export const P2P_PROTOCOL_VERSION = 4;

/** What a message is signed and sealed for. A message made for one purpose is refused as any other. */
const LABEL = Object.freeze({
  directory: 'aftertalk.directory.v2',
  inbox: 'aftertalk.inbox.v2',
  signal: 'aftertalk.signal.v2',
  pairingCode: 'aftertalk.pairing-code.v2',
});

/** How long relays keep Trust Requests and replies for a peer that is offline. */
export const INBOX_RETENTION_SECONDS = 7 * 24 * 3600;
/** Accepted clock difference; also how long a message counts that relays do not store. */
export const SIGNAL_MAX_AGE_SECONDS = 300;

/** Reserved `kind` of the reply to a message in another protocol version. */
export const VERSION_NOTICE_KIND = 'unsupported_version';
const INBOX_KINDS = new Set(['trust_request', 'trust_accepted', 'trust_revoked', 'public_hello']);
/** Everything a stranger can send unasked carries proof of work. */
const KINDS_WITHOUT_POW = new Set(['trust_accepted', 'trust_revoked', VERSION_NOTICE_KIND]);
const KINDS_NOT_STORED = new Set(['public_hello', VERSION_NOTICE_KIND]);

/** Whether relays keep a message of this kind for a recipient that is offline. */
export function isStoredKind(kind) {
  return !KINDS_NOT_STORED.has(kind);
}

export function isAcceptableTime(timestamp, { maxAge = SIGNAL_MAX_AGE_SECONDS, nowSeconds = secondsNow() } = {}) {
  if (!Number.isSafeInteger(timestamp)) return false;
  const age = Math.trunc(nowSeconds) - timestamp;
  return age >= -SIGNAL_MAX_AGE_SECONDS && age <= maxAge;
}

/** The highest version number of a message that is read, `P2PProtocol.maxVersion` in Swift. */
const MAX_PROTOCOL_VERSION = 65535;
const isProtocolVersion = (value) => Number.isSafeInteger(value) && value > 0 && value <= MAX_PROTOCOL_VERSION;

/** The first `count` characters. Never splits a surrogate pair, which other JSON readers refuse. */
export const clip = (text, count) => Array.from(String(text ?? '')).slice(0, count).join('');
const stringOr = (value, fallback = '') => (typeof value === 'string' ? value : fallback);

const encodePayload = (fields) => utf8(JSON.stringify(fields));

function decodePayload(bytes) {
  try {
    const fields = JSON.parse(textDecoder.decode(bytes));
    return fields && typeof fields === 'object' && isProtocolVersion(fields.version) ? fields : null;
  } catch {
    return null;
  }
}

/** Signs a Directory card (section 3.3) and returns the content of its relay event. */
export async function createDirectoryCard({
  identity,
  displayName,
  zoneName = 'AfterTalk',
  note = '',
  accessMode = 'public',
  services = ['AppleShare'],
  powDifficulty = 12,
  version = P2P_PROTOCOL_VERSION,
  nowSeconds = secondsNow(),
}) {
  const payload = encodePayload({
    version,
    displayName: clip(displayName, 48),
    zoneName: clip(zoneName, 32),
    note: clip(note, 96),
    accessMode,
    services,
    timestamp: Math.trunc(nowSeconds),
  });
  const { frame } = await signMessage({
    payload, label: LABEL.directory, sender: identity.keys, includesKeys: true, powDifficulty,
  });
  return bytesToBase64(frame);
}

/**
 * Reads a Directory card and checks its proof of work, signature and age. Accepts every protocol
 * version.
 *
 * @returns {{card: object, sender: NodePublicKeys} | null}
 */
export function openDirectoryCard(content, { minPowDifficulty = 0, nowSeconds = secondsNow() } = {}) {
  const frame = base64ToBytes(content);
  const verified = frame && verifyMessage(frame, { label: LABEL.directory, minPowDifficulty });
  const fields = verified && decodePayload(verified.payload);
  if (!fields || !isAcceptableTime(fields.timestamp, { nowSeconds })) return null;
  return {
    card: {
      version: fields.version,
      // The limits of `P2PTextLimit` in Swift: hundreds of cards are kept.
      displayName: clip(stringOr(fields.displayName), 48),
      zoneName: clip(stringOr(fields.zoneName), 32),
      note: clip(stringOr(fields.note), 96),
      accessMode: clip(stringOr(fields.accessMode, 'approval'), 32),
      services: (Array.isArray(fields.services) ? fields.services : []).slice(0, 32)
        .filter((name) => typeof name === 'string').map((name) => clip(name, 32)),
      timestamp: fields.timestamp,
    },
    sender: verified.senderKeys,
  };
}

/**
 * Signs a Trust Inbox message (section 3.4), seals it to `recipient` and returns the content of its
 * relay event. The signature names the recipient, who therefore cannot pass the message on.
 *
 * @param {object} message
 * @param {NodePublicKeys} message.recipient
 */
export async function createInboxMessage({
  kind,
  identity,
  recipient,
  displayName = '',
  zoneName = '',
  note = '',
  inviteToken = null,
  viaDirectory = false,
  powDifficulty = 12,
  version = P2P_PROTOCOL_VERSION,
  nowSeconds = secondsNow(),
}) {
  const payload = encodePayload({
    version,
    kind,
    displayName: clip(displayName, 48),
    zoneName: clip(zoneName, 32),
    note: clip(note, 140),
    ...(inviteToken ? { inviteToken } : {}),
    viaDirectory,
    timestamp: Math.trunc(nowSeconds),
  });
  const { frame } = await signMessage({
    payload, label: LABEL.inbox, sender: identity.keys, recipientID: recipient.id, includesKeys: true,
    powDifficulty: KINDS_WITHOUT_POW.has(kind) ? 0 : powDifficulty,
  });
  return bytesToBase64(await sealFrame(frame, LABEL.inbox, recipient));
}

/**
 * Opens an inbox message and checks its proof of work, signature and age. Accepts every protocol
 * version: `message.kind` is `other_version` for another one, unless it is a version notice.
 *
 * @returns {Promise<{message: object, sender: NodePublicKeys, digest: string} | null>} `digest`
 *   names the message
 */
export async function openInboxMessage(content, identity, { minPowDifficulty = 0, nowSeconds = secondsNow() } = {}) {
  const sealed = base64ToBytes(content);
  const frame = sealed && await openSealedFrame(sealed, LABEL.inbox, identity.keys);
  const unverified = frame && parseSignedMessage(frame);
  // Not trusted yet, but it says how much work the message must show.
  const fields = unverified && decodePayload(unverified.payload);
  if (!fields || typeof fields.kind !== 'string') return null;
  const verified = verifyMessage(frame, {
    label: LABEL.inbox,
    recipientID: identity.keys.publicKeys.id,
    minPowDifficulty: KINDS_WITHOUT_POW.has(fields.kind) ? 0 : minPowDifficulty,
  });
  const maxAge = isStoredKind(fields.kind) ? INBOX_RETENTION_SECONDS : SIGNAL_MAX_AGE_SECONDS;
  if (!verified || !isAcceptableTime(fields.timestamp, { maxAge, nowSeconds })) return null;

  const isOtherVersion = fields.version !== P2P_PROTOCOL_VERSION || !INBOX_KINDS.has(fields.kind);
  return {
    message: {
      kind: isOtherVersion && fields.kind !== VERSION_NOTICE_KIND ? 'other_version' : fields.kind,
      fromPeerID: verified.senderKeys.peerID,
      protocolVersion: fields.version,
      displayName: stringOr(fields.displayName),
      zoneName: stringOr(fields.zoneName),
      note: stringOr(fields.note),
      ...(typeof fields.inviteToken === 'string' ? { inviteToken: fields.inviteToken } : {}),
      viaDirectory: fields.viaDirectory === true,
      timestamp: fields.timestamp,
      isFresh: isAcceptableTime(fields.timestamp, { nowSeconds }),
    },
    sender: verified.senderKeys,
    digest: bytesToHex(sha256(verified.signedBytes)),
  };
}

/**
 * Signs a pairwise signal (section 3.5): `{kind, sessionNonce, sdp, keyExchange, offerHash}`, the
 * last two as bytes.
 *
 * @param {NodePublicKeys} recipient
 * @returns {Promise<{frame: Uint8Array, hash: Uint8Array}>} `hash` is that of the signed bytes
 */
export async function signPairwiseSignal(signal, identity, recipient, {
  version = P2P_PROTOCOL_VERSION, nowSeconds = secondsNow(),
} = {}) {
  const payload = encodePayload({
    version,
    kind: signal.kind,
    sessionNonce: signal.sessionNonce,
    ...(signal.sdp ? { sdp: signal.sdp } : {}),
    ...(signal.keyExchange ? { keyExchange: bytesToBase64(signal.keyExchange) } : {}),
    ...(signal.offerHash ? { offerHash: bytesToBase64(signal.offerHash) } : {}),
    timestamp: Math.trunc(nowSeconds),
  });
  const { frame, signedBytes } = await signMessage({
    payload, label: LABEL.signal, sender: identity.keys, recipientID: recipient.id,
  });
  return { frame, hash: sha256(signedBytes) };
}

/** The content of a relay event with a signed signal. An offer may be sent more than once. */
export async function sealPairwiseSignal(signed, recipient) {
  return bytesToBase64(await sealFrame(signed.frame, LABEL.signal, recipient));
}

/**
 * Opens a signal from `sender` and checks its signature and age. Of a signal in another protocol
 * version, only `version` and `timestamp` mean anything.
 *
 * @returns {Promise<{signal: object, hash: Uint8Array} | null>}
 */
export async function openPairwiseSignal(content, identity, sender, { nowSeconds = secondsNow() } = {}) {
  const sealed = base64ToBytes(content);
  const frame = sealed && await openSealedFrame(sealed, LABEL.signal, identity.keys);
  const verified = frame && verifyMessage(frame, {
    label: LABEL.signal, recipientID: identity.keys.publicKeys.id, senderKeys: sender,
  });
  const fields = verified && decodePayload(verified.payload);
  if (!fields || !isAcceptableTime(fields.timestamp, { nowSeconds })) return null;
  return {
    signal: {
      version: fields.version,
      kind: stringOr(fields.kind),
      sessionNonce: stringOr(fields.sessionNonce),
      sdp: stringOr(fields.sdp),
      keyExchange: base64ToBytes(fields.keyExchange),
      offerHash: base64ToBytes(fields.offerHash),
      timestamp: fields.timestamp,
    },
    hash: sha256(verified.signedBytes),
  };
}

/** The secrets of the connection that an offer and its answer made (section 4.4). */
export function connectionSecrets(sharedSecret, offerHash, answerHash) {
  return new SessionSecrets(
    sharedSecret, sha256(concatBytes(utf8('aftertalk.p2p-session.v1'), offerHash, answerHash)),
  );
}

// ---------------------------------------------------------------------------
// Pairing codes that people copy by hand (section 3.6)
// ---------------------------------------------------------------------------

/**
 * Signs what a pairing code says. An offer is for whoever gets the code, an answer for the peer that
 * made the offer.
 *
 * @param {object} fields strings, except `keyExchange` and `offerHash`, which are bytes
 * @param {NodePublicKeys|null} recipient
 */
export async function signPairingCode(fields, identity, recipient = null) {
  const payload = encodePayload({
    ...fields,
    version: P2P_PROTOCOL_VERSION,
    keyExchange: bytesToBase64(fields.keyExchange),
    ...(fields.offerHash ? { offerHash: bytesToBase64(fields.offerHash) } : {}),
  });
  const { frame, signedBytes } = await signMessage({
    payload, label: LABEL.pairingCode, sender: identity.keys, includesKeys: true,
    ...(recipient ? { recipientID: recipient.id } : {}),
  });
  return { frame, hash: sha256(signedBytes) };
}

/** @returns {{fields: object, sender: NodePublicKeys, hash: Uint8Array} | null} */
export function openPairingCode(frame, recipient = null) {
  const verified = frame && verifyMessage(frame, {
    label: LABEL.pairingCode, ...(recipient ? { recipientID: recipient.id } : {}),
  });
  const fields = verified && decodePayload(verified.payload);
  if (!fields || typeof fields.sdp !== 'string') return null;
  return {
    fields: {
      ...fields, keyExchange: base64ToBytes(fields.keyExchange), offerHash: base64ToBytes(fields.offerHash),
    },
    sender: verified.senderKeys,
    hash: sha256(verified.signedBytes),
  };
}
