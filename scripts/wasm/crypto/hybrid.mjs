// hybrid.mjs
// The cryptography that the browser demo and the browser admin page share. It gives the same bytes
// as `Sources/HybridCrypto` and `Sources/AppleTalkP2P/SignedMessage.swift`; the vectors in
// `Tests/HybridCryptoTests/Vectors` check both. `docs/P2P_PROTOCOL.md` sections 2 and 3 describe
// the formats.
//
// Every operation combines a post-quantum algorithm with a classical one, and both have to be
// broken: X-Wing (ML-KEM-768 and X25519) for keys, ML-DSA-65 with Ed25519 for signatures.

import { gcm, ed25519, expand, extract, hkdf, ml_dsa65, sha256, sha512, xwing } from './noble.mjs';

export { ed25519, hkdf, schnorr, sha256, sha512, xwing } from './noble.mjs';
export { hmac } from './noble.mjs';

const encoder = new TextEncoder();
export const utf8 = (text) => encoder.encode(text);

// MARK: Bytes

export function concatBytes(...arrays) {
  const out = new Uint8Array(arrays.reduce((sum, a) => sum + a.length, 0));
  let offset = 0;
  for (const a of arrays) {
    out.set(a, offset);
    offset += a.length;
  }
  return out;
}

export function bytesToHex(bytes) {
  return Array.from(bytes, (b) => b.toString(16).padStart(2, '0')).join('');
}

/** Decodes hex digits only; anything else gives null. */
export function hexToBytes(hex) {
  if (typeof hex !== 'string') return null;
  const digits = hex.trim();
  if (digits.length % 2 !== 0 || !/^[0-9a-fA-F]*$/.test(digits)) return null;
  return Uint8Array.from({ length: digits.length / 2 }, (_, i) => parseInt(digits.slice(i * 2, i * 2 + 2), 16));
}

export function bytesToBase64(bytes) {
  let binary = '';
  for (let i = 0; i < bytes.length; i += 0x8000) binary += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
  return btoa(binary);
}

export function base64ToBytes(text) {
  if (typeof text !== 'string') return null;
  try {
    return Uint8Array.from(atob(text.trim()), (c) => c.charCodeAt(0));
  } catch {
    return null;
  }
}

export function randomBytes(count) {
  return globalThis.crypto.getRandomValues(new Uint8Array(count));
}

export function equalBytes(a, b) {
  if (a.length !== b.length) return false;
  let difference = 0;
  for (let i = 0; i < a.length; i++) difference |= a[i] ^ b[i];
  return difference === 0;
}

// MARK: Composite signatures (draft-ietf-lamps-pq-composite-sigs, MLDSA65-Ed25519-SHA512)

const SIGNATURE_LABEL = utf8('COMPSIG-MLDSA65-Ed25519-SHA512');
const MLDSA_PUBLIC_KEY_BYTES = 1952;
const MLDSA_SIGNATURE_BYTES = 3309;
export const SIGNING_KEY_BYTES = MLDSA_PUBLIC_KEY_BYTES + 32;
export const SIGNATURE_BYTES = MLDSA_SIGNATURE_BYTES + 64;

/** `Prefix || Label || len(ctx) || ctx || SHA-512(message)` (section 3.2). */
function signatureRepresentative(message, context) {
  const contextBytes = utf8(context);
  return concatBytes(
    utf8('CompositeAlgorithmSignatures2025'), SIGNATURE_LABEL,
    Uint8Array.of(contextBytes.length), contextBytes, sha512(message),
  );
}

/** Signs with both keys of `keys`. Its `signEd25519` may return a promise, as WebCrypto does. */
function signatureParts(message, context, keys) {
  const representative = signatureRepresentative(message, context);
  return [
    ml_dsa65.sign(representative, keys.mldsaSecretKey, { context: SIGNATURE_LABEL }),
    keys.signEd25519(representative),
  ];
}

export async function hybridSign(message, context, keys) {
  const [pq, classical] = signatureParts(message, context, keys);
  return concatBytes(pq, await classical);
}

export function hybridVerify(signature, message, context, publicKey) {
  if (signature?.length !== SIGNATURE_BYTES || publicKey?.length !== SIGNING_KEY_BYTES) return false;
  const representative = signatureRepresentative(message, context);
  try {
    // RFC 8032 rather than ZIP-215 rules, as in the native build.
    return ed25519.verify(
      signature.subarray(MLDSA_SIGNATURE_BYTES), representative, publicKey.subarray(MLDSA_PUBLIC_KEY_BYTES),
      { zip215: false },
    ) && ml_dsa65.verify(
      signature.subarray(0, MLDSA_SIGNATURE_BYTES), representative, publicKey.subarray(0, MLDSA_PUBLIC_KEY_BYTES),
      { context: SIGNATURE_LABEL },
    );
  } catch {
    return false;
  }
}

// MARK: Node keys

export const PUBLIC_KEYS_BYTES = SIGNING_KEY_BYTES + 1216;

/** The public keys of a node. The peer ID is their hash, so the ID proves which keys are right. */
export class NodePublicKeys {
  /** @param {Uint8Array} bundle signing key, then X-Wing key */
  constructor(bundle) {
    if (!(bundle instanceof Uint8Array) || bundle.length !== PUBLIC_KEYS_BYTES) throw new Error('Invalid public keys');
    this.bundle = bundle.slice();
    this.signingKey = this.bundle.subarray(0, SIGNING_KEY_BYTES);
    this.encryptionKey = this.bundle.subarray(SIGNING_KEY_BYTES);
    this.id = sha256(concatBytes(utf8('aftertalk.peer-id.v2'), this.bundle));
    this.peerID = bytesToHex(this.id);
  }
}

/** One of the independent secrets that a node derives from its 32-byte seed. */
export function deriveNodeSecret(seed, name) {
  return hkdf(sha256, seed, utf8('aftertalk.identity.v2'), utf8(name), 32);
}

/**
 * Makes the private keys of a node from the seeds of its algorithms.
 *
 * @param {object} secrets
 * @param {Uint8Array} secrets.mldsaSeed
 * @param {Uint8Array} secrets.xwingSeed
 * @param {Uint8Array} secrets.ed25519PublicKey
 * @param {(message: Uint8Array) => Uint8Array | Promise<Uint8Array>} secrets.signEd25519
 */
export function nodeKeys({ mldsaSeed, xwingSeed, ed25519PublicKey, signEd25519 }) {
  const mldsa = ml_dsa65.keygen(mldsaSeed);
  const kem = xwing.keygen(xwingSeed);
  return {
    mldsaSecretKey: mldsa.secretKey,
    xwingSecretKey: kem.secretKey,
    signEd25519,
    publicKeys: new NodePublicKeys(concatBytes(mldsa.publicKey, ed25519PublicKey, kem.publicKey)),
  };
}

export function nodeKeysFromSeed(seed) {
  const ed25519Seed = deriveNodeSecret(seed, 'ed25519');
  return nodeKeys({
    mldsaSeed: deriveNodeSecret(seed, 'mldsa65'),
    xwingSeed: deriveNodeSecret(seed, 'xwing'),
    ed25519PublicKey: ed25519.getPublicKey(ed25519Seed),
    signEd25519: (message) => ed25519.sign(message, ed25519Seed),
  });
}

// MARK: AES-256-GCM

async function aesGcm(operation, key, nonce, data) {
  const imported = key instanceof Uint8Array
    ? await crypto.subtle.importKey('raw', key, 'AES-GCM', false, [operation])
    : key;
  return new Uint8Array(await crypto.subtle[operation]({ name: 'AES-GCM', iv: nonce }, imported, data));
}

// MARK: Signed messages

const PUBLIC_RECIPIENT = new Uint8Array(32);
const NONCE_BYTES = 8;

function powNonceBytes(nonce) {
  const out = new Uint8Array(NONCE_BYTES);
  new DataView(out.buffer).setBigUint64(0, BigInt(nonce));
  return out;
}

export function leadingZeroBits(digest) {
  let bits = 0;
  for (const byte of digest) {
    if (byte !== 0) return bits + Math.clz32(byte) - 24;
    bits += 8;
  }
  return bits;
}

function powChallenge(label, recipientID, senderID, payload) {
  return sha256(concatBytes(utf8(label), recipientID, senderID, payload));
}

function minePoW(challenge, difficulty) {
  if (difficulty <= 0) return powNonceBytes(0);
  const buffer = concatBytes(challenge, powNonceBytes(0));
  const view = new DataView(buffer.buffer);
  for (let nonce = 0; ; nonce++) {
    view.setBigUint64(challenge.length, BigInt(nonce));
    if (leadingZeroBits(sha256(buffer)) >= difficulty) return buffer.slice(challenge.length);
  }
}

/**
 * Signs `payload`: `hasKeys || [public keys] || proof-of-work nonce || signature || payload`. The
 * signature covers recipient, sender, nonce and payload, under a context for the kind of message.
 *
 * @param {object} message
 * @param {Uint8Array} message.payload
 * @param {string} message.label
 * @param {object} message.sender private keys
 * @param {Uint8Array} [message.recipientID] omitted for a message to everybody
 * @param {boolean} [message.includesKeys] whether the receiver may not know the sender's keys yet
 * @param {number} [message.powDifficulty]
 * @returns {Promise<{frame: Uint8Array, signedBytes: Uint8Array}>}
 */
export async function signMessage({
  payload, label, sender, recipientID = PUBLIC_RECIPIENT, includesKeys = false, powDifficulty = 0,
}) {
  const senderID = sender.publicKeys.id;
  const nonce = minePoW(powChallenge(label, recipientID, senderID, payload), powDifficulty);
  const signedBytes = concatBytes(recipientID, senderID, nonce, payload);
  const signature = await hybridSign(signedBytes, label, sender);
  const keys = includesKeys ? sender.publicKeys.bundle : new Uint8Array();
  return { frame: concatBytes(Uint8Array.of(includesKeys ? 1 : 0), keys, nonce, signature, payload), signedBytes };
}

/** Splits a signed message without checking it. */
export function parseSignedMessage(frame) {
  const hasKeys = frame[0] === 1;
  if (!hasKeys && frame[0] !== 0) return null;
  const start = 1 + (hasKeys ? PUBLIC_KEYS_BYTES : 0);
  const payloadStart = start + NONCE_BYTES + SIGNATURE_BYTES;
  if (frame.length < payloadStart) return null;
  return {
    senderKeys: hasKeys ? new NodePublicKeys(frame.subarray(1, start)) : null,
    nonce: frame.subarray(start, start + NONCE_BYTES),
    signature: frame.subarray(start + NONCE_BYTES, payloadStart),
    payload: frame.subarray(payloadStart),
  };
}

/**
 * Checks proof of work, then the signature.
 *
 * @returns {{payload: Uint8Array, senderKeys: NodePublicKeys, signedBytes: Uint8Array} | null}
 */
export function verifyMessage(frame, { label, recipientID = PUBLIC_RECIPIENT, senderKeys = null, minPowDifficulty = 0 }) {
  const parsed = parseSignedMessage(frame);
  const keys = senderKeys ?? parsed?.senderKeys;
  if (!parsed || !keys) return null;
  if (parsed.senderKeys && parsed.senderKeys.peerID !== keys.peerID) return null;
  const challenge = powChallenge(label, recipientID, keys.id, parsed.payload);
  if (leadingZeroBits(sha256(concatBytes(challenge, parsed.nonce))) < minPowDifficulty) return null;
  const signedBytes = concatBytes(recipientID, keys.id, parsed.nonce, parsed.payload);
  if (!hybridVerify(parsed.signature, signedBytes, label, keys.signingKey)) return null;
  return { payload: parsed.payload, senderKeys: keys, signedBytes };
}

// MARK: Sealed messages

/** Identifies the format below. It must keep its meaning, so that later versions are told apart. */
const SEALED_FORMAT = 1;
const XWING_CIPHERTEXT_BYTES = 1120;

function sealedKey(sharedSecret, ciphertext, label, recipient) {
  return hkdf(
    sha256, sharedSecret, sha256(concatBytes(ciphertext, recipient.encryptionKey)),
    concatBytes(utf8(`${label}|`), recipient.id), 32,
  );
}

/** Encrypts to the owner of `recipient`: `format || X-Wing ciphertext || AES-256-GCM output`. */
export async function sealFrame(frame, label, recipient) {
  const { cipherText, sharedSecret } = xwing.encapsulate(recipient.encryptionKey);
  // The key is used once, so the nonce can be constant.
  const box = await aesGcm('encrypt', sealedKey(sharedSecret, cipherText, label, recipient), new Uint8Array(12), frame);
  return concatBytes(Uint8Array.of(SEALED_FORMAT), cipherText, box);
}

/** Decrypts a message sealed to `keys`, or returns null. */
export async function openSealedFrame(sealed, label, keys) {
  if (sealed?.[0] !== SEALED_FORMAT || sealed.length < 1 + XWING_CIPHERTEXT_BYTES + 16) return null;
  const ciphertext = sealed.subarray(1, 1 + XWING_CIPHERTEXT_BYTES);
  try {
    const sharedSecret = xwing.decapsulate(ciphertext, keys.xwingSecretKey);
    return await aesGcm(
      'decrypt', sealedKey(sharedSecret, ciphertext, label, keys.publicKeys), new Uint8Array(12),
      sealed.subarray(1 + XWING_CIPHERTEXT_BYTES),
    );
  } catch {
    return null;
  }
}

// MARK: Key cards

function keyCardKey(peerID) {
  return hkdf(sha256, peerID, utf8('aftertalk.key-card.v2'), utf8('content'), 32);
}

/** The public keys as published on the relays, readable for those who know the peer ID. */
export async function sealKeyCard(publicKeys) {
  const nonce = randomBytes(12);
  return bytesToBase64(concatBytes(nonce, await aesGcm('encrypt', keyCardKey(publicKeys.id), nonce, publicKeys.bundle)));
}

/** Opens a key card and checks that it holds the keys that belong to `peerID` (hex). */
export async function openKeyCard(content, peerID) {
  const bytes = base64ToBytes(content);
  const id = hexToBytes(peerID);
  if (!bytes || bytes.length < 12 || id?.length !== 32) return null;
  try {
    const keys = new NodePublicKeys(await aesGcm('decrypt', keyCardKey(id), bytes.subarray(0, 12), bytes.subarray(12)));
    return keys.peerID === peerID ? keys : null;
  } catch {
    return null;
  }
}

// MARK: Secure sessions

/** Creates the one-time key pair of a session's initiator. */
export function newSessionKeyPair() {
  return xwing.keygen();
}

/** Both sides derive the same keys from a one-time secret and everything they said to agree on it. */
export class SessionSecrets {
  constructor(sharedSecret, transcriptHash) {
    this._prk = extract(sha256, sharedSecret, transcriptHash);
  }

  /** @param {'initiator'|'responder'} sender */
  key(channel, sender) {
    return expand(sha256, this._prk, utf8(`aftertalk.session.v1|${channel}|${sender}`), 32);
  }
}

const RECORD_COUNTER_BYTES = 8;
export const RECORD_OVERHEAD = RECORD_COUNTER_BYTES + 16;
const WINDOW_SIZE = 1024;

function counterBytes(counter) {
  const out = new Uint8Array(RECORD_COUNTER_BYTES);
  new DataView(out.buffer).setBigUint64(0, BigInt(counter));
  return out;
}

const recordNonce = (counter) => concatBytes(new Uint8Array(4), counter);

/** Refuses counters seen before; see `RecordOpener` in Swift. */
class ReplayWindow {
  constructor(isStrict) {
    this._isStrict = isStrict;
    this._next = 0;
    this._seen = new Uint8Array(WINDOW_SIZE);
  }

  accepts(counter) {
    if (this._isStrict) return counter === this._next;
    if (counter >= this._next) return true;
    return this._next - counter <= WINDOW_SIZE && this._seen[counter % WINDOW_SIZE] === 0;
  }

  mark(counter) {
    if (counter >= this._next) {
      if (counter - this._next >= WINDOW_SIZE) this._seen.fill(0);
      else for (let c = this._next; c < counter; c++) this._seen[c % WINDOW_SIZE] = 0;
      this._next = counter + 1;
    }
    this._seen[counter % WINDOW_SIZE] = 1;
  }
}

/**
 * Encrypts one channel of a session. WebCrypto is asynchronous, so each direction works through a
 * queue: messages leave and arrive in the order of the calls.
 */
export class SecureChannel {
  /**
   * @param {object} options
   * @param {SessionSecrets} options.secrets
   * @param {string} options.name channel name
   * @param {'initiator'|'responder'} options.role this side's role
   * @param {boolean} options.isStrict the channel below is reliable and ordered, so any gap or
   *   repetition is an attack
   * @param {(record: Uint8Array) => void} options.send
   * @param {(message: Uint8Array) => void} options.receive
   * @param {(error: Error) => void} [options.fail] called once if a strict channel is broken
   */
  constructor({ secrets, name, role, isStrict, send, receive, fail = () => {} }) {
    const peerRole = role === 'initiator' ? 'responder' : 'initiator';
    const importKey = (sender, usage) => crypto.subtle.importKey('raw', secrets.key(name, sender), 'AES-GCM', false, [usage]);
    this._sendKey = importKey(role, 'encrypt');
    this._receiveKey = importKey(peerRole, 'decrypt');
    this._isStrict = isStrict;
    this._window = new ReplayWindow(isStrict);
    this._counter = 0;
    this._sending = Promise.resolve();
    this._receiving = Promise.resolve();
    this._hasFailed = false;
    this._sendRecord = send;
    this._receiveMessage = receive;
    this._fail = fail;
  }

  /** Encrypts and sends a message. The promise settles once it was handed to the channel below. */
  send(message) {
    const plaintext = message.slice();
    this._sending = this._sending.then(async () => {
      const counter = counterBytes(this._counter++);
      const box = await aesGcm('encrypt', await this._sendKey, recordNonce(counter), plaintext);
      if (!this._hasFailed) this._sendRecord(concatBytes(counter, box));
    }).catch(() => {});
    return this._sending;
  }

  /** Takes a record that arrived; `receive` gets the message if it is genuine and new. */
  handleRecord(record) {
    const bytes = record.slice();
    this._receiving = this._receiving.then(async () => {
      if (this._hasFailed) return;
      const message = await this._open(bytes);
      if (message) this._receiveMessage(message);
      else if (this._isStrict) {
        this._hasFailed = true;
        this._fail(new Error('The encrypted connection was tampered with.'));
      }
    }).catch(() => {});
    return this._receiving;
  }

  async _open(record) {
    if (record.length < RECORD_OVERHEAD) return null;
    const counterField = record.subarray(0, RECORD_COUNTER_BYTES);
    const wide = new DataView(record.buffer, record.byteOffset).getBigUint64(0);
    if (wide > BigInt(Number.MAX_SAFE_INTEGER)) return null;
    const counter = Number(wide);
    if (!this._window.accepts(counter)) return null;
    try {
      const message = await aesGcm(
        'decrypt', await this._receiveKey, recordNonce(counterField), record.subarray(RECORD_COUNTER_BYTES),
      );
      this._window.mark(counter);
      return message;
    } catch {
      return null;
    }
  }
}


// LobbyKeys is synchronous in the Swift mesh. Use the same frame format as sealFrame
// (§3.2), with noble's synchronous AES-GCM and the seed-backed Ed25519 signer.
export function lobbyCrypto(seed) {
  const keys = nodeKeysFromSeed(deriveNodeSecret(seed, 'lobby'));
  const context = 'aftertalk.lobby.v1';
  const label = 'aftertalk.lobby-sealed.v1';
  const cipher = (secret, ciphertext, recipient) =>
    gcm(sealedKey(secret, ciphertext, label, recipient), new Uint8Array(12));

  return (operation, data, bundle, signature) => {
    switch (operation) {
      case 0: return keys.publicKeys.bundle;
      case 1: return sha256(data);
      case 2: return new NodePublicKeys(bundle).id;
      case 3: return concatBytes(...signatureParts(data, context, keys));
      case 4: return Uint8Array.of(Number(hybridVerify(signature, data, context, new NodePublicKeys(bundle).signingKey)));
      case 5: {
        const recipient = new NodePublicKeys(bundle);
        const { cipherText, sharedSecret } = xwing.encapsulate(recipient.encryptionKey);
        const box = cipher(sharedSecret, cipherText, recipient).encrypt(data);
        return concatBytes(Uint8Array.of(SEALED_FORMAT), cipherText, box);
      }
      case 6: {
        const offset = 1 + XWING_CIPHERTEXT_BYTES;
        if (data[0] !== SEALED_FORMAT || data.length < offset + 16) return null;
        const ciphertext = data.slice(1, offset);
        const secret = xwing.decapsulate(ciphertext, keys.xwingSecretKey);
        return cipher(secret, ciphertext, keys.publicKeys).decrypt(data.slice(offset));
      }
      default: return null;
    }
  };
}
