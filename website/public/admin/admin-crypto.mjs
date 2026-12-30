// admin-crypto.mjs
// Browser Admin GUI persistent Ed25519 identity (IndexedDB) + BIP-173 Bech32
// `aft1...` / `aftadmin1...` codec matching `Sources/AfterTalkDaemon/AdminPairing.swift`.

const BECH32_CHARSET = 'qpzry9x8gf2tvdw0s3jn54khce6mua7l';
const BECH32_GEN = [0x3b6a57b2, 0x26508e6d, 0x1ea119fa, 0x3d4233dd, 0x2a1462b3];
const DB_NAME = 'aftertalk-admin-db';
const DB_VERSION = 1;

function polymod(values) {
  let chk = 1;
  for (const v of values) {
    const b = chk >> 25;
    chk = ((chk & 0x1ffffff) << 5) ^ v;
    for (let i = 0; i < 5; i++) {
      if ((b >> i) & 1) chk ^= BECH32_GEN[i];
    }
  }
  return chk;
}

function hrpExpand(hrp) {
  const out = [];
  for (let i = 0; i < hrp.length; i++) out.push(hrp.charCodeAt(i) >> 5);
  out.push(0);
  for (let i = 0; i < hrp.length; i++) out.push(hrp.charCodeAt(i) & 31);
  return out;
}

function convertBits(data, fromBits, toBits, pad) {
  let acc = 0;
  let bits = 0;
  const ret = [];
  const maxv = (1 << toBits) - 1;
  for (const value of data) {
    acc = (acc << fromBits) | value;
    bits += fromBits;
    while (bits >= toBits) {
      bits -= toBits;
      ret.push((acc >> bits) & maxv);
    }
  }
  if (pad) {
    if (bits > 0) ret.push((acc << (toBits - bits)) & maxv);
  } else if (bits >= fromBits || ((acc << (toBits - bits)) & maxv)) {
    return null;
  }
  return ret;
}

export function bech32Encode(hrp, bytes) {
  const words = convertBits(bytes, 8, 5, true);
  const combined = [...hrpExpand(hrp), ...words, 0, 0, 0, 0, 0, 0];
  const mod = polymod(combined) ^ 1;
  const checksum = [];
  for (let p = 0; p < 6; p++) checksum.push((mod >> (5 * (5 - p))) & 31);
  return hrp + '1' + [...words, ...checksum].map((v) => BECH32_CHARSET[v]).join('');
}

export function bech32Decode(str) {
  const lower = str.trim().toLowerCase();
  const pos = lower.lastIndexOf('1');
  if (pos < 1 || pos + 7 > lower.length) return null;
  const hrp = lower.slice(0, pos);
  const data = [];
  for (let i = pos + 1; i < lower.length; i++) {
    const idx = BECH32_CHARSET.indexOf(lower[i]);
    if (idx === -1) return null;
    data.push(idx);
  }
  if (polymod([...hrpExpand(hrp), ...data]) !== 1) return null;
  const bytes = convertBits(data.slice(0, -6), 5, 8, false);
  if (!bytes) return null;
  return { hrp, bytes: new Uint8Array(bytes) };
}

export function bytesToHex(bytes) {
  return Array.from(bytes, (b) => b.toString(16).padStart(2, '0')).join('');
}

export function hexToBytes(hex) {
  const clean = (hex || '').trim();
  if (!clean || clean.length % 2 !== 0) return null;
  const out = new Uint8Array(clean.length / 2);
  for (let i = 0; i < out.length; i++) {
    const byte = parseInt(clean.slice(i * 2, i * 2 + 2), 16);
    if (Number.isNaN(byte)) return null;
    out[i] = byte;
  }
  return out;
}

export function resolvePeerPublicKeyBytes(peerIDOrCode) {
  const trimmed = (peerIDOrCode || '').trim();
  if (!trimmed) return null;
  if (trimmed.toLowerCase().startsWith('aft1')) {
    const decoded = bech32Decode(trimmed);
    if (decoded && decoded.hrp === 'aft' && (decoded.bytes.length === 32 || decoded.bytes.length === 64)) {
      // 64-byte `aft1...` peer codes pack `[32-byte Ed25519 signingKey][32-byte X25519 keyAgreementKey]`.
      return decoded.bytes.slice(0, 32);
    }
    return null;
  }
  const bytes = hexToBytes(trimmed);
  return bytes && bytes.length === 32 ? bytes : null;
}

const utf8 = (text) => new TextEncoder().encode(text);

/**
 * Transcript hash of the admin handshake, version 2 (docs/P2P_PROTOCOL.md, section 10.1). Matches
 * `AdminHandshakeCrypto.transcript` byte for byte.
 */
export async function computeHandshakeTranscript(clientPub, daemonPub, clientNonce, daemonNonce, channelBinding) {
  return sha256Bytes(concatBytes(
    utf8('aftertalk-admin-handshake-v2'), clientPub, daemonPub, clientNonce, daemonNonce, utf8(channelBinding),
  ));
}

/** Whether the daemon's key signed this transcript. */
export async function verifyDaemonChallenge(daemonPub, transcript, signature) {
  const key = await crypto.subtle.importKey('raw', daemonPub, { name: 'Ed25519' }, false, ['verify']);
  return crypto.subtle.verify('Ed25519', key, signature, concatBytes(utf8('aftertalk-admin-challenge-v2'), transcript));
}

/** The message that a paired client signs. Matches `AdminHandshakeCrypto.authMessage`. */
export function authMessage(transcript) {
  return concatBytes(utf8('aftertalk-admin-auth-v2'), transcript);
}

/**
 * SHA-256("aftertalk-admin-pair-v2" || clientPub || daemonPub || nonce || hmacProof || sessionTranscript).
 * Matches `AdminPairingAuthority.signingTranscript`.
 */
export async function computePairingTranscript(clientPub, daemonPub, nonce, hmacProof, sessionTranscript) {
  return sha256Bytes(concatBytes(
    utf8('aftertalk-admin-pair-v2'), clientPub, daemonPub, nonce, hmacProof, sessionTranscript,
  ));
}

/** Names a WebRTC channel by both SDPs. Matches `AdminChannelBinding.webRTC`. */
export async function webRTCChannelBinding(offerSDP, answerSDP) {
  const text = `aftertalk-admin-webrtc-v2\n${await sha256Hex(offerSDP)}\n${await sha256Hex(answerSDP)}`;
  return `webrtc:${await sha256Hex(text)}`;
}

/** The text that a signaling message (version 2) signs. Matches `P2PAdminSignalMessage`. */
export function signalMessageBytes(msg) {
  return utf8([
    'aftertalk-admin-signal-v2', msg.kind, msg.session_id, msg.from_peer_id, msg.to_peer_id, msg.offer_sha256, msg.sdp,
  ].join('\n'));
}

/** Whether `msg` is a version 2 signaling message signed by `publicKey`. */
export async function verifySignalMessage(msg, publicKey) {
  const fields = [msg.kind, msg.session_id, msg.from_peer_id, msg.to_peer_id, msg.offer_sha256];
  if (msg.v !== 2 || typeof msg.sdp !== 'string' || typeof msg.signature !== 'string') return false;
  if (fields.some((f) => typeof f !== 'string' || /[\r\n]/.test(f))) return false;
  if (msg.from_peer_id.toLowerCase() !== bytesToHex(publicKey)) return false;
  try {
    const signature = base64ToBytes(msg.signature);
    const key = await crypto.subtle.importKey('raw', publicKey, { name: 'Ed25519' }, false, ['verify']);
    return await crypto.subtle.verify('Ed25519', key, signature, signalMessageBytes(msg));
  } catch {
    return false;
  }
}

export function bytesToBase64(bytes) {
  return btoa(String.fromCharCode(...bytes));
}

function base64ToBytes(text) {
  return Uint8Array.from(atob(text), (c) => c.charCodeAt(0));
}

/**
 * Signs `messageBytes` with the browser's IndexedDB Ed25519 private key via WebCrypto.
 */
export async function signEd25519(identity, messageBytes) {
  if (!identity?.privateKey) {
    throw new Error('This browser does not support WebCrypto Ed25519 signing.');
  }
  const sig = await crypto.subtle.sign('Ed25519', identity.privateKey, messageBytes);
  return new Uint8Array(sig);
}

export async function fingerprintForPubKey(pubKeyBytes) {
  const digest = new Uint8Array(await crypto.subtle.digest('SHA-256', pubKeyBytes));
  const hex = bytesToHex(digest.slice(0, 4)).toUpperCase();
  return `${hex.slice(0, 4)}-${hex.slice(4, 8)}`;
}

/**
 * Parses a single-use `aftadmin1...` key or `aftertalk://admin/...` URI.
 * Wire payload (65 bytes): [0x01 version][32-byte daemonPeerID][32-byte oneTimeSecret].
 */
export function parseAdminPairingKey(raw) {
  let trimmed = (raw || '').trim();
  if (!trimmed) throw new Error('Paste an admin key or link (aftadmin1... or aftertalk://admin/...).');

  // Also accept full Browser Admin URLs containing `#key=...` or `#aftertalk://admin/...`
  if (/^https?:\/\//i.test(trimmed)) {
    try {
      const webURL = new URL(trimmed);
      const hash = webURL.hash.replace(/^#/, '');
      if (hash.toLowerCase().startsWith('aftertalk://admin/')) {
        trimmed = hash;
      } else {
        const hp = new URLSearchParams(hash);
        const extracted = hp.get('key') || webURL.searchParams.get('key');
        if (extracted) trimmed = extracted.trim();
      }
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
  if (!decoded || decoded.hrp !== 'aftadmin') {
    throw new Error('Invalid admin key or link (expected aftadmin1... or aftertalk://admin/...).');
  }
  if (decoded.bytes.length !== 65 || decoded.bytes[0] !== 0x01) {
    throw new Error(`Invalid admin key payload (${decoded.bytes.length} bytes).`);
  }

  const daemonPubKey = decoded.bytes.slice(1, 33);
  const oneTimeSecret = decoded.bytes.slice(33, 65);
  return {
    daemonPeerID: bytesToHex(daemonPubKey),
    daemonPeerCode: bech32Encode('aft', daemonPubKey),
    daemonPubKey,
    oneTimeSecret,
    hostNameHint,
    lanWsHint,
    relayHints,
  };
}

/**
 * RFC 2104 HMAC-SHA256(key: SHA-256(oneTimeSecret), clientPub || daemonPub || nonce || sessionTranscript).
 * The daemon stores only the hash of the secret, and the secret itself is never sent.
 */
export async function computePairingHMAC(oneTimeSecret, clientPub, daemonPub, nonce, sessionTranscript) {
  const key = await crypto.subtle.importKey(
    'raw',
    await sha256Bytes(oneTimeSecret),
    { name: 'HMAC', hash: 'SHA-256' },
    false,
    ['sign']
  );
  const mac = await crypto.subtle.sign('HMAC', key, concatBytes(clientPub, daemonPub, nonce, sessionTranscript));
  return new Uint8Array(mac);
}

// MARK: - IndexedDB Persistent Ed25519 Identity & Saved Hosts

function openAdminDB() {
  return new Promise((resolve, reject) => {
    const req = indexedDB.open(DB_NAME, DB_VERSION);
    req.onupgradeneeded = () => {
      const db = req.result;
      if (!db.objectStoreNames.contains('identity')) db.createObjectStore('identity');
      if (!db.objectStoreNames.contains('saved_hosts')) db.createObjectStore('saved_hosts', { keyPath: 'id' });
    };
    req.onsuccess = () => resolve(req.result);
    req.onerror = () => reject(req.error);
  });
}

function idbGet(db, storeName, key) {
  return new Promise((resolve, reject) => {
    const tx = db.transaction(storeName, 'readonly');
    const req = tx.objectStore(storeName).get(key);
    req.onsuccess = () => resolve(req.result);
    req.onerror = () => reject(req.error);
  });
}

function idbPut(db, storeName, value, key) {
  return new Promise((resolve, reject) => {
    const tx = db.transaction(storeName, 'readwrite');
    const store = tx.objectStore(storeName);
    const req = key !== undefined ? store.put(value, key) : store.put(value);
    req.onsuccess = () => resolve(req.result);
    req.onerror = () => reject(req.error);
  });
}

function idbGetAll(db, storeName) {
  return new Promise((resolve, reject) => {
    const tx = db.transaction(storeName, 'readonly');
    const req = tx.objectStore(storeName).getAll();
    req.onsuccess = () => resolve(req.result || []);
    req.onerror = () => reject(req.error);
  });
}

function idbDelete(db, storeName, key) {
  return new Promise((resolve, reject) => {
    const tx = db.transaction(storeName, 'readwrite');
    const req = tx.objectStore(storeName).delete(key);
    req.onsuccess = () => resolve();
    req.onerror = () => reject(req.error);
  });
}

export async function loadOrCreateBrowserIdentity() {
  const db = await openAdminDB();
  const existing = await idbGet(db, 'identity', 'ed25519-v1');
  if (existing && existing.publicKeyBytes && existing.peerCode) {
    return existing;
  }

  let publicKeyBytes;
  let privateKey = null;
  let algorithm = 'Ed25519';

  try {
    // Not extractable: page script can use the key but not copy it. IndexedDB stores it as is, and
    // the public key can always be exported.
    const kp = await crypto.subtle.generateKey({ name: 'Ed25519' }, false, ['sign', 'verify']);
    publicKeyBytes = new Uint8Array(await crypto.subtle.exportKey('raw', kp.publicKey));
    privateKey = kp.privateKey;
  } catch {
    // Deterministic 32-byte fallback for browsers without WebCrypto Ed25519
    publicKeyBytes = crypto.getRandomValues(new Uint8Array(32));
    algorithm = 'Ed25519-seed';
  }

  const record = {
    algorithm,
    publicKeyBytes,
    privateKey,
    peerID: bytesToHex(publicKeyBytes),
    peerCode: bech32Encode('aft', publicKeyBytes),
    fingerprint: await fingerprintForPubKey(publicKeyBytes),
    createdAt: new Date().toISOString(),
  };
  await idbPut(db, 'identity', record, 'ed25519-v1');
  return record;
}

export async function loadSavedHosts() {
  const db = await openAdminDB();
  const list = await idbGetAll(db, 'saved_hosts');
  return list.sort((a, b) => (b.lastConnectedAt || '').localeCompare(a.lastConnectedAt || ''));
}

export async function saveRemoteHost(host) {
  const db = await openAdminDB();
  await idbPut(db, 'saved_hosts', host);
}

export async function deleteRemoteHost(id) {
  const db = await openAdminDB();
  await idbDelete(db, 'saved_hosts', id);
}

// MARK: - Nostr NIP-01 Topic & Pure-JS BIP-340 secp256k1 Schnorr Signing

export async function sha256Bytes(bytes) {
  const data = typeof bytes === 'string' ? new TextEncoder().encode(bytes) : bytes;
  return new Uint8Array(await crypto.subtle.digest('SHA-256', data));
}

export async function sha256Hex(input) {
  return bytesToHex(await sha256Bytes(input));
}

/**
 * Deterministic Nostr `#t` topic tag matching
 * `P2PAdminSignalingConfig.topicTag(daemonPeerIDHex:)`.
 */
export async function computeAdminTopicTag(daemonPeerIDHex) {
  return sha256Hex(`aftertalk.admin.v1:${String(daemonPeerIDHex || '').toLowerCase()}`);
}

const SECP_P = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEFFFFFC2Fn;
const SECP_N = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141n;
const SECP_GX = 0x79BE667EF9DCBBAC55A06295CE870B07029BFCDB2DCE28D959F2815B16F81798n;
const SECP_GY = 0x483ADA7726A3C4655DA4FBFC0E1108A8FD17B448A68554199C47D08FFB10D4B8n;

function mod(a, m) {
  const r = a % m;
  return r >= 0n ? r : r + m;
}

function modPow(base, exp, m) {
  let result = 1n;
  let b = mod(base, m);
  let e = exp;
  while (e > 0n) {
    if (e & 1n) result = (result * b) % m;
    b = (b * b) % m;
    e >>= 1n;
  }
  return result;
}

function modInv(a, m) {
  return modPow(a, m - 2n, m);
}

function pointAdd(p1, p2) {
  if (!p1) return p2;
  if (!p2) return p1;
  if (p1.x === p2.x) {
    if (p1.y !== p2.y) return null;
    const lam = mod(3n * p1.x * p1.x * modInv(2n * p1.y, SECP_P), SECP_P);
    const x3 = mod(lam * lam - 2n * p1.x, SECP_P);
    const y3 = mod(lam * (p1.x - x3) - p1.y, SECP_P);
    return { x: x3, y: y3 };
  }
  const lam = mod((p2.y - p1.y) * modInv(p2.x - p1.x, SECP_P), SECP_P);
  const x3 = mod(lam * lam - p1.x - p2.x, SECP_P);
  const y3 = mod(lam * (p1.x - x3) - p1.y, SECP_P);
  return { x: x3, y: y3 };
}

function pointMul(k, point = { x: SECP_GX, y: SECP_GY }) {
  let r = null;
  let a = point;
  let n = mod(k, SECP_N);
  while (n > 0n) {
    if (n & 1n) r = pointAdd(r, a);
    a = pointAdd(a, a);
    n >>= 1n;
  }
  return r;
}

function bytesToBigInt(bytes) {
  let v = 0n;
  for (const b of bytes) v = (v << 8n) | BigInt(b);
  return v;
}

function bigIntTo32Bytes(v) {
  const out = new Uint8Array(32);
  let x = v;
  for (let i = 31; i >= 0; i--) {
    out[i] = Number(x & 0xffn);
    x >>= 8n;
  }
  return out;
}

function concatBytes(...arrays) {
  const total = arrays.reduce((sum, a) => sum + a.length, 0);
  const out = new Uint8Array(total);
  let off = 0;
  for (const a of arrays) {
    out.set(a, off);
    off += a.length;
  }
  return out;
}

async function bip340TaggedHash(tag, msgBytes) {
  const tagHash = await sha256Bytes(tag);
  return sha256Bytes(concatBytes(tagHash, tagHash, msgBytes));
}

async function bip340Sign(msg32, secret32) {
  let d = bytesToBigInt(secret32);
  if (d <= 0n || d >= SECP_N) {
    d = mod(d, SECP_N - 1n) + 1n;
  }
  const P = pointMul(d);
  if ((P.y & 1n) !== 0n) d = SECP_N - d;
  const pxBytes = bigIntTo32Bytes(P.x);

  const aux = crypto.getRandomValues(new Uint8Array(32));
  const t = d ^ bytesToBigInt(await bip340TaggedHash('BIP0340/aux', aux));
  const rand = await bip340TaggedHash('BIP0340/nonce', concatBytes(bigIntTo32Bytes(t), pxBytes, msg32));
  const k0 = mod(bytesToBigInt(rand), SECP_N);
  if (k0 === 0n) throw new Error('BIP-340 nonce zero');
  const R = pointMul(k0);
  const k = (R.y & 1n) === 0n ? k0 : SECP_N - k0;
  const rxBytes = bigIntTo32Bytes(R.x);
  const e = mod(bytesToBigInt(await bip340TaggedHash('BIP0340/challenge', concatBytes(rxBytes, pxBytes, msg32))), SECP_N);
  const s = mod(k + e * d, SECP_N);
  return {
    pubkeyHex: bytesToHex(pxBytes),
    sigHex: bytesToHex(concatBytes(rxBytes, bigIntTo32Bytes(s))),
  };
}

/**
 * Builds a valid BIP-340 signed NIP-01 `["EVENT", {...}]` frame matching
 * `NostrEventBuilder.makeSignedEventFrame` in `Sources/AppleTalkP2P/TrysteroSignaling.swift`.
 */
export async function makeSignedNostrEventFrame({ secretKey32, kind = 20000, topicTag, content }) {
  let d = bytesToBigInt(secretKey32);
  if (d <= 0n || d >= SECP_N) d = mod(d, SECP_N - 1n) + 1n;
  const pubHex = bytesToHex(bigIntTo32Bytes(pointMul(d).x));
  const createdAt = Math.floor(Date.now() / 1000);
  const tags = [['t', topicTag]];
  const canonical = JSON.stringify([0, pubHex, createdAt, kind, tags, content]);
  const idBytes = await sha256Bytes(canonical);
  const idHex = bytesToHex(idBytes);
  const { sigHex } = await bip340Sign(idBytes, secretKey32);
  const eventObj = {
    id: idHex,
    pubkey: pubHex,
    created_at: createdAt,
    kind,
    tags,
    content,
    sig: sigHex,
  };
  return {
    id: idHex,
    frame: JSON.stringify(['EVENT', eventObj]),
  };
}
