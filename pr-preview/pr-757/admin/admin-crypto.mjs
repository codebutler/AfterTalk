// admin-crypto.mjs
// Keys and messages of the browser admin page: its identity and saved hosts (IndexedDB), admin keys
// (`aftadmin1...`), the admin handshake and the signaling that sets up the connection. The same bytes
// as `Sources/AfterTalkDaemon` (`AdminPairing.swift`, `AdminHandshake.swift`, `P2PAdminSignaling.swift`);
// `docs/P2P_PROTOCOL.md` section 10 describes the formats.

import {
  NodePublicKeys,
  SecureChannel,
  SessionSecrets,
  base64ToBytes,
  bytesToBase64,
  bytesToHex,
  concatBytes,
  ed25519,
  equalBytes,
  hmac,
  hybridSign,
  hybridVerify,
  newSessionKeyPair,
  nodeKeys,
  openSealedFrame,
  randomBytes,
  sealFrame,
  sha256,
  signMessage,
  utf8,
  verifyMessage,
  xwing,
} from './crypto/hybrid.mjs';
import { bech32Decode, bech32Encode, peerCodeFor, peerIDFromCode, peerIDToBytes } from './crypto/bech32.mjs';
import { topicHash } from './crypto/nostr.mjs';
import { cborDecode, cborEncode } from './admin-cbor.mjs';

// MARK: - Admin keys

/** Version of the payload of an admin key, its first byte. Matches `AdminPairingKey` in Swift. */
const ADMIN_KEY_VERSION = 2;

/** The admin key of a daemon with this 32-byte ID. */
export function makeAdminPairingKey(daemonID, oneTimeSecret) {
  return bech32Encode('aftadmin', concatBytes(Uint8Array.of(ADMIN_KEY_VERSION), daemonID, oneTimeSecret));
}

/**
 * The admin key or link in the part of an address after `#`: `#key=...` or `#aftertalk://admin/...`, else ''.
 * A link comes back as it is, since `parseAdminPairingKey` decodes its `%` codes.
 */
export function adminKeyInHash(hash) {
  const text = hash.replace(/^#/, '');
  if (text.toLowerCase().startsWith('aftertalk://admin/')) return text;
  return new URLSearchParams(text).get('key') || '';
}

/**
 * Parses a single-use `aftadmin1...` key or `aftertalk://admin/...` link:
 * `version || daemon ID (32 bytes) || one-time secret (32 bytes)`.
 */
export function parseAdminPairingKey(raw) {
  let trimmed = (raw || '').trim();
  if (!trimmed) throw new Error('Paste an admin key or link (aftadmin1... or aftertalk://admin/...).');

  // Also accept full Browser Admin URLs containing `#key=...` or `#aftertalk://admin/...`
  if (/^https?:\/\//i.test(trimmed)) {
    try {
      const webURL = new URL(trimmed);
      const extracted = adminKeyInHash(webURL.hash) || webURL.searchParams.get('key');
      if (extracted) trimmed = extracted.trim();
    } catch {}
  }

  let token = trimmed;
  let hostNameHint = null;
  let lanWsHint = null;
  const relayHints = [];

  if (trimmed.toLowerCase().startsWith('aftertalk://admin/')) {
    const parsedURL = new URL(trimmed.replace(/^aftertalk:\/\//i, 'https://'));
    token = parsedURL.pathname.replace(/^\/+/, '');
    hostNameHint = parsedURL.searchParams.get('name');
    lanWsHint = parsedURL.searchParams.get('lan') || parsedURL.searchParams.get('ws');
    for (const r of parsedURL.searchParams.getAll('relay')) relayHints.push(r);
  }

  const decoded = bech32Decode(token);
  if (decoded?.prefix !== 'aftadmin') {
    throw new Error('Invalid admin key or link (expected aftadmin1... or aftertalk://admin/...).');
  }
  if (decoded.bytes.length !== 65 || decoded.bytes[0] !== ADMIN_KEY_VERSION) {
    throw new Error('This admin key was made by another version of AfterTalk. Install the same version on both sides and make a new key.');
  }
  return {
    daemonPeerID: bytesToHex(decoded.bytes.subarray(1, 33)),
    oneTimeSecret: decoded.bytes.slice(33),
    hostNameHint,
    lanWsHint,
    relayHints,
  };
}

/** The peer ID (hex) that a peer code or an ID names, or null. */
export function resolvePeerID(peerIDOrCode) {
  const text = (peerIDOrCode || '').trim();
  if (text.toLowerCase().startsWith('aft1')) return peerIDFromCode(text);
  const peerID = text.toLowerCase();
  return peerIDToBytes(peerID) ? peerID : null;
}

// MARK: - Handshake (section 10.1)

const HANDSHAKE_VERSION = 3;
const DAEMON_LABEL = 'aftertalk.admin-daemon.v2';
const CLIENT_LABEL = 'aftertalk.admin-client.v2';

const isBytes = (value) => value instanceof Uint8Array;

/** The daemon signs this: the hash of the hello, its ID and its X-Wing ciphertext. */
export function challengeMessage(hello, daemonID, keyExchange) {
  return concatBytes(sha256(hello), daemonID, keyExchange);
}

/** Names the handshake: a hash of both frames that agreed on the keys. */
export function handshakeTranscriptHash(hello, challenge) {
  return sha256(concatBytes(utf8('aftertalk.admin-session.v3'), sha256(hello), sha256(challenge)));
}

/** Shows that the client knows the one-time secret, without sending it. */
export function pairingProof(oneTimeSecret, clientID, daemonID, transcriptHash) {
  return hmac(sha256, sha256(oneTimeSecret), concatBytes(clientID, daemonID, transcriptHash));
}

/** Shows that an offer comes from somebody who holds an invite. The daemon ignores other strangers. */
export function offerProof(oneTimeSecret, clientID, daemonID, sdp) {
  return pairingProof(oneTimeSecret, clientID, daemonID, sha256(utf8(`aftertalk.admin-offer.v3${sdp}`)));
}

/** The client's side of the admin handshake, without the transport that carries its frames. */
export class ClientHandshake {
  constructor({ identity, daemonPeerID, oneTimeSecret = null, clientLabel = '' }) {
    this._identity = identity;
    this._daemonID = peerIDToBytes(daemonPeerID);
    this._oneTimeSecret = oneTimeSecret;
    this._clientLabel = clientLabel;
    this._oneTimeKey = newSessionKeyPair();
    /** Frame 1. It says nothing about the client, because nobody has proved anything yet. */
    this.hello = cborEncode({ handshake_version: HANDSHAKE_VERSION, key_exchange: this._oneTimeKey.publicKey });
  }

  /**
   * Checks frame 2 and returns the encryption of the connection and frame 3, to send through it.
   *
   * @param {Uint8Array} frame
   * @returns {Promise<{secrets: SessionSecrets, proof: Uint8Array}>}
   */
  async answerChallenge(frame) {
    let challenge = null;
    try {
      challenge = cborDecode(frame);
    } catch {}
    if (challenge?.handshake_version !== HANDSHAKE_VERSION || !isBytes(challenge.daemon_keys)
        || !isBytes(challenge.key_exchange) || !isBytes(challenge.signature)) {
      // Another version answers with a rejection. Its text is not authenticated, so it is not shown.
      throw new Error('The remote host does not support this version of the admin handshake. Install the same version of AfterTalk on both sides.');
    }
    // The client knows only the hash of the keys, and any keys with another hash are refused.
    const daemonKeys = publicKeysOrNull(challenge.daemon_keys);
    if (!daemonKeys || !equalBytes(daemonKeys.id, this._daemonID) || !hybridVerify(
      challenge.signature, challengeMessage(this.hello, this._daemonID, challenge.key_exchange),
      DAEMON_LABEL, daemonKeys.signingKey,
    )) {
      throw new Error('The host that answered is not the paired host (its keys or signature do not match).');
    }
    const sharedSecret = xwing.decapsulate(challenge.key_exchange, this._oneTimeKey.secretKey);
    const transcriptHash = handshakeTranscriptHash(this.hello, frame);

    const { keys } = this._identity;
    const proof = this._oneTimeSecret
      ? pairingProof(this._oneTimeSecret, keys.publicKeys.id, this._daemonID, transcriptHash)
      : null;
    return {
      secrets: new SessionSecrets(sharedSecret, transcriptHash),
      proof: cborEncode({
        client_keys: keys.publicKeys.bundle,
        client_label: this._clientLabel,
        ...(proof ? { pairing_proof: proof } : {}),
        signature: await hybridSign(concatBytes(transcriptHash, proof ?? new Uint8Array()), CLIENT_LABEL, keys),
      }),
    };
  }
}

/** Encrypts the connection from frame 3 on. See `SecureChannel` for the callbacks. */
export function adminChannel(secrets, role, callbacks) {
  return new SecureChannel({ secrets, name: 'admin', role, isStrict: true, ...callbacks });
}

/** Reads frame 4: the daemon's reply, or an error with its reason for a refusal. */
export function readHandshakeAck(frame) {
  const ack = cborDecode(frame);
  if (ack?.rejected) {
    throw new Error(typeof ack.rejected === 'string'
      ? ack.rejected
      : (ack.rejected._0 || 'Remote host rejected admin handshake.'));
  }
  if (!ack?.accepted) throw new Error('Unexpected handshake reply from remote host.');
  return ack.accepted;
}

function publicKeysOrNull(bundle) {
  try {
    return new NodePublicKeys(bundle);
  } catch {
    return null;
  }
}

// MARK: - Signaling (section 10.2)

const SIGNAL_VERSION = 3;
const SIGNAL_LABEL = 'aftertalk.admin-signal.v2';
/** Accepted clock difference, `P2PClock.toleranceSeconds` in Swift. */
const SIGNAL_MAX_AGE_SECONDS = 300;

/** The relay topic on which a daemon takes offers. */
export function adminTopicTag(daemonPeerID) {
  return topicHash(`aftertalk.admin.v2:${daemonPeerID}`);
}

/**
 * Signs and seals an offer (`admin_offer`, client to daemon) or an answer (`admin_answer`). The first
 * offer to a host needs the one-time secret of its admin key.
 *
 * @returns {Promise<{content: string, hash: Uint8Array}>} `hash` names the message; an answer
 *   carries that of its offer
 */
export async function sealAdminSignal(
  { kind, sdp, offerHash = null, oneTimeSecret = null, nowSeconds = Date.now() / 1000 }, keys, recipient,
) {
  const inviteProof = oneTimeSecret && offerProof(oneTimeSecret, keys.publicKeys.id, recipient.id, sdp);
  const { frame, signedBytes } = await signMessage({
    payload: utf8(JSON.stringify({
      version: SIGNAL_VERSION,
      kind,
      sdp,
      ...(offerHash ? { offer_hash: bytesToBase64(offerHash) } : {}),
      ...(inviteProof ? { invite_proof: bytesToBase64(inviteProof) } : {}),
      timestamp: Math.trunc(nowSeconds),
    })),
    label: SIGNAL_LABEL,
    sender: keys,
    recipientID: recipient.id,
    includesKeys: kind === 'admin_offer',
  });
  return { content: bytesToBase64(await sealFrame(frame, SIGNAL_LABEL, recipient)), hash: sha256(signedBytes) };
}

/**
 * Opens a signal and checks its signature and age.
 *
 * @param {NodePublicKeys|null} sender the keys that the sender must have; null to accept anybody
 * @returns {Promise<{kind: string, sdp: string, offerHash: Uint8Array|null, hash: Uint8Array,
 *   sender: NodePublicKeys} | null>}
 */
export async function openAdminSignal(content, keys, sender = null, { nowSeconds = Date.now() / 1000 } = {}) {
  const sealed = base64ToBytes(content);
  const frame = sealed && await openSealedFrame(sealed, SIGNAL_LABEL, keys);
  const verified = frame && verifyMessage(frame, {
    label: SIGNAL_LABEL, recipientID: keys.publicKeys.id, senderKeys: sender,
  });
  if (!verified) return null;
  let signal;
  try {
    signal = JSON.parse(new TextDecoder('utf-8', { fatal: true }).decode(verified.payload));
  } catch {
    return null;
  }
  if (signal?.version !== SIGNAL_VERSION || typeof signal.kind !== 'string' || typeof signal.sdp !== 'string'
      || !Number.isSafeInteger(signal.timestamp)
      || Math.abs(Math.trunc(nowSeconds) - signal.timestamp) > SIGNAL_MAX_AGE_SECONDS) return null;
  return {
    kind: signal.kind,
    sdp: signal.sdp,
    offerHash: base64ToBytes(signal.offer_hash),
    inviteProof: base64ToBytes(signal.invite_proof),
    hash: sha256(verified.signedBytes),
    sender: verified.senderKeys,
  };
}

// MARK: - IndexedDB: identity and saved hosts

const DB_NAME = 'aftertalk-admin-db';
/** Version 2: hybrid keys. Identities and hosts of version 1 are of no use and are deleted. */
const DB_VERSION = 2;
const IDENTITY_KEY = 'hybrid-v2';

function openAdminDB() {
  return new Promise((resolve, reject) => {
    const req = indexedDB.open(DB_NAME, DB_VERSION);
    req.onupgradeneeded = () => {
      const db = req.result;
      for (const name of ['identity', 'saved_hosts']) {
        if (db.objectStoreNames.contains(name)) db.deleteObjectStore(name);
      }
      db.createObjectStore('identity');
      db.createObjectStore('saved_hosts', { keyPath: 'id' });
    };
    req.onsuccess = () => resolve(req.result);
    req.onerror = () => reject(req.error);
    req.onblocked = () => reject(new Error('AfterTalk is open in another tab. Close it and reload this page.'));
  });
}

async function idbRequest(storeName, mode, makeRequest) {
  const db = await openAdminDB();
  try {
    return await new Promise((resolve, reject) => {
      const req = makeRequest(db.transaction(storeName, mode).objectStore(storeName));
      req.onsuccess = () => resolve(req.result);
      req.onerror = () => reject(req.error);
    });
  } finally {
    db.close();
  }
}

async function createStoredIdentity() {
  const seeds = { mldsaSeed: randomBytes(32), xwingSeed: randomBytes(32) };
  try {
    // Not extractable: page script can use this key but not copy it, so a stolen database is not
    // enough to sign in. WebCrypto cannot do the same for the post-quantum keys yet.
    const pair = await crypto.subtle.generateKey({ name: 'Ed25519' }, false, ['sign', 'verify']);
    return {
      ...seeds,
      ed25519PublicKey: new Uint8Array(await crypto.subtle.exportKey('raw', pair.publicKey)),
      ed25519PrivateKey: pair.privateKey,
    };
  } catch {
    // Browsers without Ed25519 in WebCrypto.
    const ed25519Seed = randomBytes(32);
    return { ...seeds, ed25519PublicKey: ed25519.getPublicKey(ed25519Seed), ed25519Seed };
  }
}

/** This browser's identity: `{keys, peerID, peerCode, fingerprint}`. Made on first use. */
export async function loadOrCreateBrowserIdentity() {
  let stored = await idbRequest('identity', 'readonly', (store) => store.get(IDENTITY_KEY));
  if (!stored) {
    stored = await createStoredIdentity();
    await idbRequest('identity', 'readwrite', (store) => store.put(stored, IDENTITY_KEY));
  }
  const { mldsaSeed, xwingSeed, ed25519PublicKey, ed25519PrivateKey, ed25519Seed } = stored;
  const keys = nodeKeys({
    mldsaSeed,
    xwingSeed,
    ed25519PublicKey,
    signEd25519: ed25519PrivateKey
      ? async (message) => new Uint8Array(await crypto.subtle.sign('Ed25519', ed25519PrivateKey, message))
      : (message) => ed25519.sign(message, ed25519Seed),
  });
  const { id, peerID } = keys.publicKeys;
  const digits = bytesToHex(sha256(id).subarray(0, 4)).toUpperCase();
  return { keys, peerID, peerCode: peerCodeFor(peerID), fingerprint: `${digits.slice(0, 4)}-${digits.slice(4)}` };
}

export async function loadSavedHosts() {
  const list = await idbRequest('saved_hosts', 'readonly', (store) => store.getAll());
  return list.sort((a, b) => (b.lastConnectedAt || '').localeCompare(a.lastConnectedAt || ''));
}

export async function saveRemoteHost(host) {
  await idbRequest('saved_hosts', 'readwrite', (store) => store.put(host));
}

export async function deleteRemoteHost(id) {
  await idbRequest('saved_hosts', 'readwrite', (store) => store.delete(id));
}
