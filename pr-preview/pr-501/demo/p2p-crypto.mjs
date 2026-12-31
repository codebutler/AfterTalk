// p2p-crypto.mjs
// Pure-JS + WebCrypto cryptographic primitives for AfterTalk browser P2P,
// 100% byte-for-byte wire-compatible with native Swift `Sources/AppleTalkP2P/`:
// - Ed25519 signing/verification (RFC 8032)
// - X25519 Diffie-Hellman (RFC 7748) + HKDF-SHA256 (RFC 5869)
// - Persistent NodeIdentity (32-byte seed -> Ed25519 + X25519 + Bech32 `aft1...` + fingerprint)
// - X25519 ephemeral sealed box (Trust Inbox: `[32B ephPub][12B nonce][ct][16B GCM tag]`)
// - Pairwise ECDH + AES-256-GCM signaling (`aftertalk.pair.v1`)
// - BIP-340 secp256k1 Schnorr signing & verification (outer Nostr NIP-01 relay envelopes)
// - NIP-13 Proof-of-Work mining & verification
// - SignedDirectoryCard & SignedInboxMessage creation & verification

const textEncoder = new TextEncoder();
const textDecoder = new TextDecoder();

// ---------------------------------------------------------------------------
// Byte / Hex / Base64 Helpers
// ---------------------------------------------------------------------------

export function concatBytes(...arrays) {
  let total = 0;
  for (const a of arrays) total += a.byteLength;
  const out = new Uint8Array(total);
  let off = 0;
  for (const a of arrays) {
    out.set(a, off);
    off += a.byteLength;
  }
  return out;
}

export function bytesToHex(bytes) {
  let out = '';
  for (let i = 0; i < bytes.byteLength; i++) {
    out += bytes[i].toString(16).padStart(2, '0');
  }
  return out;
}

export function hexToBytes(hex) {
  if (typeof hex !== 'string') return null;
  const s = hex.trim();
  if (s.length % 2 !== 0 || !/^[0-9a-fA-F]*$/.test(s)) return null;
  const out = new Uint8Array(s.length / 2);
  for (let i = 0; i < out.length; i++) {
    out[i] = parseInt(s.slice(i * 2, i * 2 + 2), 16);
  }
  return out;
}

export function bytesToBase64(bytes) {
  let bin = '';
  const chunkSize = 0x8000;
  for (let i = 0; i < bytes.byteLength; i += chunkSize) {
    const slice = bytes.subarray(i, Math.min(i + chunkSize, bytes.byteLength));
    bin += String.fromCharCode(...slice);
  }
  return btoa(bin);
}

export function base64ToBytes(b64) {
  if (typeof b64 !== 'string') return null;
  try {
    const bin = atob(b64.trim());
    const out = new Uint8Array(bin.length);
    for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
    return out;
  } catch {
    return null;
  }
}

export function randomBytes(len) {
  const out = new Uint8Array(len);
  globalThis.crypto.getRandomValues(out);
  return out;
}

function utf8(str) {
  return textEncoder.encode(str);
}

// ---------------------------------------------------------------------------
// Pure-JS SHA-256 (FIPS 180-4)
// ---------------------------------------------------------------------------

const SHA256_K = new Uint32Array([
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
  0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
  0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
  0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
  0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
  0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
]);

const SHA256_W = new Uint32Array(64);

export function sha256(data) {
  const input = data instanceof Uint8Array ? data : utf8(String(data));
  const len = input.byteLength;
  const bitLenHi = Math.floor((len * 8) / 0x100000000);
  const bitLenLo = (len * 8) >>> 0;
  const padLen = ((len + 9 + 63) & ~63);
  const buf = new Uint8Array(padLen);
  buf.set(input);
  buf[len] = 0x80;
  const dv = new DataView(buf.buffer);
  dv.setUint32(padLen - 8, bitLenHi, false);
  dv.setUint32(padLen - 4, bitLenLo, false);

  let h0 = 0x6a09e667;
  let h1 = 0xbb67ae85;
  let h2 = 0x3c6ef372;
  let h3 = 0xa54ff53a;
  let h4 = 0x510e527f;
  let h5 = 0x9b05688c;
  let h6 = 0x1f83d9ab;
  let h7 = 0x5be0cd19;

  for (let off = 0; off < padLen; off += 64) {
    for (let i = 0; i < 16; i++) {
      SHA256_W[i] = dv.getUint32(off + i * 4, false);
    }
    for (let i = 16; i < 64; i++) {
      const w15 = SHA256_W[i - 15];
      const w2 = SHA256_W[i - 2];
      const s0 = ((w15 >>> 7) | (w15 << 25)) ^ ((w15 >>> 18) | (w15 << 14)) ^ (w15 >>> 3);
      const s1 = ((w2 >>> 17) | (w2 << 15)) ^ ((w2 >>> 19) | (w2 << 13)) ^ (w2 >>> 10);
      SHA256_W[i] = (SHA256_W[i - 16] + s0 + SHA256_W[i - 7] + s1) >>> 0;
    }

    let a = h0, b = h1, c = h2, d = h3, e = h4, f = h5, g = h6, h = h7;
    for (let i = 0; i < 64; i++) {
      const S1 = ((e >>> 6) | (e << 26)) ^ ((e >>> 11) | (e << 21)) ^ ((e >>> 25) | (e << 7));
      const ch = (e & f) ^ (~e & g);
      const t1 = (h + S1 + ch + SHA256_K[i] + SHA256_W[i]) >>> 0;
      const S0 = ((a >>> 2) | (a << 30)) ^ ((a >>> 13) | (a << 19)) ^ ((a >>> 22) | (a << 10));
      const maj = (a & b) ^ (a & c) ^ (b & c);
      const t2 = (S0 + maj) >>> 0;
      h = g; g = f; f = e; e = (d + t1) >>> 0;
      d = c; c = b; b = a; a = (t1 + t2) >>> 0;
    }

    h0 = (h0 + a) >>> 0;
    h1 = (h1 + b) >>> 0;
    h2 = (h2 + c) >>> 0;
    h3 = (h3 + d) >>> 0;
    h4 = (h4 + e) >>> 0;
    h5 = (h5 + f) >>> 0;
    h6 = (h6 + g) >>> 0;
    h7 = (h7 + h) >>> 0;
  }

  const out = new Uint8Array(32);
  const odv = new DataView(out.buffer);
  odv.setUint32(0, h0, false); odv.setUint32(4, h1, false);
  odv.setUint32(8, h2, false); odv.setUint32(12, h3, false);
  odv.setUint32(16, h4, false); odv.setUint32(20, h5, false);
  odv.setUint32(24, h6, false); odv.setUint32(28, h7, false);
  return out;
}

// ---------------------------------------------------------------------------
// Pure-JS SHA-512 (FIPS 180-4, used by RFC 8032 Ed25519)
// ---------------------------------------------------------------------------

const MASK64 = 0xffffffffffffffffn;
const SHA512_K = [
  0x428a2f98d728ae22n, 0x7137449123ef65cdn, 0xb5c0fbcfec4d3b2fn, 0xe9b5dba58189dbbcn,
  0x3956c25bf348b538n, 0x59f111f1b605d019n, 0x923f82a4af194f9bn, 0xab1c5ed5da6d8118n,
  0xd807aa98a3030242n, 0x12835b0145706fben, 0x243185be4ee4b28cn, 0x550c7dc3d5ffb4e2n,
  0x72be5d74f27b896fn, 0x80deb1fe3b1696b1n, 0x9bdc06a725c71235n, 0xc19bf174cf692694n,
  0xe49b69c19ef14ad2n, 0xefbe4786384f25e3n, 0x0fc19dc68b8cd5b5n, 0x240ca1cc77ac9c65n,
  0x2de92c6f592b0275n, 0x4a7484aa6ea6e483n, 0x5cb0a9dcbd41fbd4n, 0x76f988da831153b5n,
  0x983e5152ee66dfabn, 0xa831c66d2db43210n, 0xb00327c898fb213fn, 0xbf597fc7beef0ee4n,
  0xc6e00bf33da88fc2n, 0xd5a79147930aa725n, 0x06ca6351e003826fn, 0x142929670a0e6e70n,
  0x27b70a8546d22ffcn, 0x2e1b21385c26c926n, 0x4d2c6dfc5ac42aedn, 0x53380d139d95b3dfn,
  0x650a73548baf63den, 0x766a0abb3c77b2a8n, 0x81c2c92e47edaee6n, 0x92722c851482353bn,
  0xa2bfe8a14cf10364n, 0xa81a664bbc423001n, 0xc24b8b70d0f89791n, 0xc76c51a30654be30n,
  0xd192e819d6ef5218n, 0xd69906245565a910n, 0xf40e35855771202an, 0x106aa07032bbd1b8n,
  0x19a4c116b8d2d0c8n, 0x1e376c085141ab53n, 0x2748774cdf8eeb99n, 0x34b0bcb5e19b48a8n,
  0x391c0cb3c5c95a63n, 0x4ed8aa4ae3418acbn, 0x5b9cca4f7763e373n, 0x682e6ff3d6b2b8a3n,
  0x748f82ee5defb2fcn, 0x78a5636f43172f60n, 0x84c87814a1f0ab72n, 0x8cc702081a6439ecn,
  0x90befffa23631e28n, 0xa4506cebde82bde9n, 0xbef9a3f7b2c67915n, 0xc67178f2e372532bn,
  0xca273eceea26619cn, 0xd186b8c721c0c207n, 0xeada7dd6cde0eb1en, 0xf57d4f7fee6ed178n,
  0x06f067aa72176fban, 0x0a637dc5a2c898a6n, 0x113f9804bef90daen, 0x1b710b35131c471bn,
  0x28db77f523047d84n, 0x32caab7b40c72493n, 0x3c9ebe0a15c9bebcn, 0x431d67c49c100d4cn,
  0x4cc5d4becb3e42b6n, 0x597f299cfc657e2an, 0x5fcb6fab3ad6faecn, 0x6c44198c4a475817n,
];

function rotr64(x, n) {
  return ((x >> n) | (x << (64n - n))) & MASK64;
}

export function sha512(data) {
  const input = data instanceof Uint8Array ? data : utf8(String(data));
  const len = input.byteLength;
  const padLen = ((len + 17 + 127) & ~127);
  const buf = new Uint8Array(padLen);
  buf.set(input);
  buf[len] = 0x80;
  const dv = new DataView(buf.buffer);
  const bitLen = BigInt(len) * 8n;
  dv.setBigUint64(padLen - 16, bitLen >> 64n, false);
  dv.setBigUint64(padLen - 8, bitLen & MASK64, false);

  let h0 = 0x6a09e667f3bcc908n;
  let h1 = 0xbb67ae8584caa73bn;
  let h2 = 0x3c6ef372fe94f82bn;
  let h3 = 0xa54ff53a5f1d36f1n;
  let h4 = 0x510e527fade682d1n;
  let h5 = 0x9b05688c2b3e6c1fn;
  let h6 = 0x1f83d9abfb41bd6bn;
  let h7 = 0x5be0cd19137e2179n;

  const W = new Array(80);
  for (let off = 0; off < padLen; off += 128) {
    for (let i = 0; i < 16; i++) {
      W[i] = dv.getBigUint64(off + i * 8, false);
    }
    for (let i = 16; i < 80; i++) {
      const w15 = W[i - 15];
      const w2 = W[i - 2];
      const s0 = rotr64(w15, 1n) ^ rotr64(w15, 8n) ^ (w15 >> 7n);
      const s1 = rotr64(w2, 19n) ^ rotr64(w2, 61n) ^ (w2 >> 6n);
      W[i] = (W[i - 16] + s0 + W[i - 7] + s1) & MASK64;
    }

    let a = h0, b = h1, c = h2, d = h3, e = h4, f = h5, g = h6, h = h7;
    for (let i = 0; i < 80; i++) {
      const S1 = rotr64(e, 14n) ^ rotr64(e, 18n) ^ rotr64(e, 41n);
      const ch = (e & f) ^ ((~e & MASK64) & g);
      const t1 = (h + S1 + ch + SHA512_K[i] + W[i]) & MASK64;
      const S0 = rotr64(a, 28n) ^ rotr64(a, 34n) ^ rotr64(a, 39n);
      const maj = (a & b) ^ (a & c) ^ (b & c);
      const t2 = (S0 + maj) & MASK64;
      h = g; g = f; f = e; e = (d + t1) & MASK64;
      d = c; c = b; b = a; a = (t1 + t2) & MASK64;
    }

    h0 = (h0 + a) & MASK64; h1 = (h1 + b) & MASK64;
    h2 = (h2 + c) & MASK64; h3 = (h3 + d) & MASK64;
    h4 = (h4 + e) & MASK64; h5 = (h5 + f) & MASK64;
    h6 = (h6 + g) & MASK64; h7 = (h7 + h) & MASK64;
  }

  const out = new Uint8Array(64);
  const odv = new DataView(out.buffer);
  odv.setBigUint64(0, h0, false); odv.setBigUint64(8, h1, false);
  odv.setBigUint64(16, h2, false); odv.setBigUint64(24, h3, false);
  odv.setBigUint64(32, h4, false); odv.setBigUint64(40, h5, false);
  odv.setBigUint64(48, h6, false); odv.setBigUint64(56, h7, false);
  return out;
}

// ---------------------------------------------------------------------------
// HMAC-SHA256 & HKDF-SHA256 (RFC 2104 / RFC 5869)
// ---------------------------------------------------------------------------

export function hmacSha256(key, data) {
  let k = key instanceof Uint8Array ? key : utf8(String(key));
  const msg = data instanceof Uint8Array ? data : utf8(String(data));
  if (k.byteLength > 64) k = sha256(k);
  const block = new Uint8Array(64);
  block.set(k);
  const ipad = new Uint8Array(64);
  const opad = new Uint8Array(64);
  for (let i = 0; i < 64; i++) {
    ipad[i] = block[i] ^ 0x36;
    opad[i] = block[i] ^ 0x5c;
  }
  return sha256(concatBytes(opad, sha256(concatBytes(ipad, msg))));
}

export function hkdfSha256(ikm, salt, info, outputLength = 32) {
  const actualSalt = salt && salt.byteLength > 0 ? salt : new Uint8Array(32);
  const infoBytes = info instanceof Uint8Array ? info : utf8(String(info ?? ''));
  const prk = hmacSha256(actualSalt, ikm);
  const blocks = Math.ceil(outputLength / 32);
  const out = new Uint8Array(blocks * 32);
  let prev = new Uint8Array(0);
  for (let i = 1; i <= blocks; i++) {
    prev = hmacSha256(prk, concatBytes(prev, infoBytes, new Uint8Array([i])));
    out.set(prev, (i - 1) * 32);
  }
  return out.subarray(0, outputLength);
}

// ---------------------------------------------------------------------------
// Modular Arithmetic Helpers (BigInt)
// ---------------------------------------------------------------------------

function mod(a, m) {
  const r = a % m;
  return r >= 0n ? r : r + m;
}

function modPow(base, exp, m) {
  let res = 1n;
  let b = mod(base, m);
  let e = exp;
  while (e > 0n) {
    if ((e & 1n) === 1n) res = (res * b) % m;
    b = (b * b) % m;
    e >>= 1n;
  }
  return res;
}

function modInv(a, m) {
  // Fermat's little theorem (valid for prime m)
  return modPow(a, m - 2n, m);
}

function leBytesToBigInt(bytes) {
  let v = 0n;
  for (let i = bytes.length - 1; i >= 0; i--) {
    v = (v << 8n) | BigInt(bytes[i]);
  }
  return v;
}

function bigIntToLeBytes32(n) {
  const out = new Uint8Array(32);
  let v = n;
  for (let i = 0; i < 32; i++) {
    out[i] = Number(v & 0xffn);
    v >>= 8n;
  }
  return out;
}

function beBytesToBigInt(bytes) {
  let v = 0n;
  for (let i = 0; i < bytes.length; i++) {
    v = (v << 8n) | BigInt(bytes[i]);
  }
  return v;
}

function bigIntToBeBytes32(n) {
  const out = new Uint8Array(32);
  let v = n;
  for (let i = 31; i >= 0; i--) {
    out[i] = Number(v & 0xffn);
    v >>= 8n;
  }
  return out;
}

// ---------------------------------------------------------------------------
// Curve25519 Field & X25519 Diffie-Hellman (RFC 7748)
// ---------------------------------------------------------------------------

const P25519 = (1n << 255n) - 19n;
const A24 = 121665n;

function clampScalar25519(raw32) {
  const k = raw32.slice();
  k[0] &= 248;
  k[31] &= 127;
  k[31] |= 64;
  return k;
}

export function x25519(scalar32, uCoord32) {
  if (scalar32.byteLength !== 32 || uCoord32.byteLength !== 32) {
    throw new Error('X25519 requires 32-byte scalar and u-coordinate');
  }
  const k = leBytesToBigInt(clampScalar25519(scalar32));
  const uBytes = uCoord32.slice();
  uBytes[31] &= 127; // RFC 7748 §5: clear MSB
  const x1 = leBytesToBigInt(uBytes) % P25519;

  let x2 = 1n;
  let z2 = 0n;
  let x3 = x1;
  let z3 = 1n;
  let swap = 0n;

  for (let t = 254; t >= 0; t--) {
    const kt = (k >> BigInt(t)) & 1n;
    swap ^= kt;
    if (swap) {
      [x2, x3] = [x3, x2];
      [z2, z3] = [z3, z2];
    }
    swap = kt;

    const A = (x2 + z2) % P25519;
    const AA = (A * A) % P25519;
    const B = mod(x2 - z2, P25519);
    const BB = (B * B) % P25519;
    const E = mod(AA - BB, P25519);
    const C = (x3 + z3) % P25519;
    const D = mod(x3 - z3, P25519);
    const DA = (D * A) % P25519;
    const CB = (C * B) % P25519;
    x3 = ((DA + CB) % P25519);
    x3 = (x3 * x3) % P25519;
    const diff = mod(DA - CB, P25519);
    z3 = (x1 * ((diff * diff) % P25519)) % P25519;
    x2 = (AA * BB) % P25519;
    z2 = (E * (AA + ((A24 * E) % P25519))) % P25519;
  }

  if (swap) {
    [x2, x3] = [x3, x2];
    [z2, z3] = [z3, z2];
  }

  const out = (x2 * modInv(z2, P25519)) % P25519;
  return bigIntToLeBytes32(out);
}

const X25519_BASEPOINT = (() => {
  const b = new Uint8Array(32);
  b[0] = 9;
  return b;
})();

export function x25519PublicKey(priv32) {
  return x25519(priv32, X25519_BASEPOINT);
}

// ---------------------------------------------------------------------------
// Ed25519 Signing & Verification (RFC 8032 §5.1)
// ---------------------------------------------------------------------------

const ED_L = (1n << 252n) + 27742317777372353535851937790883648493n;
const ED_D = mod(-121665n * modInv(121666n, P25519), P25519);
const ED_2D = (2n * ED_D) % P25519;
const ED_SQRT_M1 = modPow(2n, (P25519 - 1n) / 4n, P25519);

const ED_BY = (4n * modInv(5n, P25519)) % P25519;
const ED_BX = (() => {
  const y2 = (ED_BY * ED_BY) % P25519;
  const u = mod(y2 - 1n, P25519);
  const v = (ED_D * y2 + 1n) % P25519;
  let x = modPow((u * modInv(v, P25519)) % P25519, (P25519 + 3n) / 8n, P25519);
  if ((v * x * x) % P25519 !== u) {
    x = (x * ED_SQRT_M1) % P25519;
  }
  if ((x & 1n) !== 0n) x = P25519 - x;
  return x;
})();

const ED_B = [ED_BX, ED_BY, 1n, (ED_BX * ED_BY) % P25519];
const ED_IDENTITY = [0n, 1n, 1n, 0n];

function edAdd(p1, p2) {
  const [x1, y1, z1, t1] = p1;
  const [x2, y2, z2, t2] = p2;
  const A = (mod(y1 - x1, P25519) * mod(y2 - x2, P25519)) % P25519;
  const B = (((y1 + x1) % P25519) * ((y2 + x2) % P25519)) % P25519;
  const C = (((t1 * ED_2D) % P25519) * t2) % P25519;
  const D = (2n * ((z1 * z2) % P25519)) % P25519;
  const E = mod(B - A, P25519);
  const F = mod(D - C, P25519);
  const G = (D + C) % P25519;
  const H = (B + A) % P25519;
  return [
    (E * F) % P25519,
    (G * H) % P25519,
    (F * G) % P25519,
    (E * H) % P25519,
  ];
}

function edScalarMul(point, scalar) {
  let acc = ED_IDENTITY;
  let cur = point;
  let k = scalar;
  while (k > 0n) {
    if ((k & 1n) === 1n) acc = edAdd(acc, cur);
    cur = edAdd(cur, cur);
    k >>= 1n;
  }
  return acc;
}

function edEncodePoint(pt) {
  const zInv = modInv(pt[2], P25519);
  const x = (pt[0] * zInv) % P25519;
  const y = (pt[1] * zInv) % P25519;
  const out = bigIntToLeBytes32(y);
  if ((x & 1n) === 1n) out[31] |= 0x80;
  return out;
}

function edDecodePoint(bytes32) {
  if (bytes32.byteLength !== 32) return null;
  const sign = (bytes32[31] >> 7) & 1;
  const copy = bytes32.slice();
  copy[31] &= 0x7f;
  const y = leBytesToBigInt(copy);
  if (y >= P25519) return null;
  const y2 = (y * y) % P25519;
  const u = mod(y2 - 1n, P25519);
  const v = (ED_D * y2 + 1n) % P25519;
  const v3 = (((v * v) % P25519) * v) % P25519;
  const v7 = ((((v3 * v3) % P25519) * v) % P25519);
  let x = (u * v3 % P25519) * modPow((u * v7) % P25519, (P25519 - 5n) / 8n, P25519) % P25519;
  const vx2 = (v * ((x * x) % P25519)) % P25519;
  if (vx2 !== u) {
    if (vx2 === mod(-u, P25519)) {
      x = (x * ED_SQRT_M1) % P25519;
    } else {
      return null;
    }
  }
  if ((v * ((x * x) % P25519)) % P25519 !== u) return null;
  if (x === 0n && sign === 1) return null;
  if (Number(x & 1n) !== sign) x = P25519 - x;
  return [x, y, 1n, (x * y) % P25519];
}

function edPointsEqual(p1, p2) {
  return (
    (p1[0] * p2[2]) % P25519 === (p2[0] * p1[2]) % P25519 &&
    (p1[1] * p2[2]) % P25519 === (p2[1] * p1[2]) % P25519
  );
}

export function ed25519PublicKey(seed32) {
  if (seed32.byteLength !== 32) throw new Error('Ed25519 seed must be 32 bytes');
  const h = sha512(seed32);
  const a = leBytesToBigInt(clampScalar25519(h.subarray(0, 32)));
  return edEncodePoint(edScalarMul(ED_B, a));
}

export function ed25519Sign(message, seed32) {
  if (seed32.byteLength !== 32) throw new Error('Ed25519 seed must be 32 bytes');
  const msg = message instanceof Uint8Array ? message : utf8(String(message));
  const h = sha512(seed32);
  const a = leBytesToBigInt(clampScalar25519(h.subarray(0, 32)));
  const prefix = h.subarray(32, 64);
  const pubBytes = edEncodePoint(edScalarMul(ED_B, a));

  const r = leBytesToBigInt(sha512(concatBytes(prefix, msg))) % ED_L;
  const rBytes = edEncodePoint(edScalarMul(ED_B, r));
  const k = leBytesToBigInt(sha512(concatBytes(rBytes, pubBytes, msg))) % ED_L;
  const s = (r + k * a) % ED_L;
  return concatBytes(rBytes, bigIntToLeBytes32(s));
}

export function ed25519Verify(sig64, message, pub32) {
  if (!sig64 || sig64.byteLength !== 64 || !pub32 || pub32.byteLength !== 32) return false;
  const msg = message instanceof Uint8Array ? message : utf8(String(message));
  const A = edDecodePoint(pub32);
  if (!A) return false;
  const R = edDecodePoint(sig64.subarray(0, 32));
  if (!R) return false;
  const S = leBytesToBigInt(sig64.subarray(32, 64));
  if (S >= ED_L) return false;
  const k = leBytesToBigInt(sha512(concatBytes(sig64.subarray(0, 32), pub32, msg))) % ED_L;
  const lhs = edScalarMul(ED_B, S);
  const rhs = edAdd(R, edScalarMul(A, k));
  return edPointsEqual(lhs, rhs);
}

// ---------------------------------------------------------------------------
// BIP-340 secp256k1 Schnorr Sign & Verify (Outer Nostr NIP-01 Envelopes)
// ---------------------------------------------------------------------------

const SECP_P = 0xfffffffffffffffffffffffffffffffffffffffffffffffffffffffefffffc2fn;
const SECP_N = 0xfffffffffffffffffffffffffffffffebaaedce6af48a03bbfd25e8cd0364141n;
const SECP_GX = 0x79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798n;
const SECP_GY = 0x483ada7726a3c4655da4fbfc0e1108a8fd17b448a68554199c47d08ffb10d4b8n;

function secpDouble(pt) {
  if (!pt || pt[2] === 0n || pt[1] === 0n) return null;
  const [x, y, z] = pt;
  const y2 = (y * y) % SECP_P;
  const s = (4n * x * y2) % SECP_P;
  const m = (3n * x * x) % SECP_P;
  const x3 = mod(m * m - 2n * s, SECP_P);
  const y4 = (y2 * y2) % SECP_P;
  const y3 = mod(m * mod(s - x3, SECP_P) - 8n * y4, SECP_P);
  const z3 = (2n * y * z) % SECP_P;
  return [x3, y3, z3];
}

function secpAdd(p1, p2) {
  if (!p1) return p2;
  if (!p2) return p1;
  const [x1, y1, z1] = p1;
  const [x2, y2, z2] = p2;
  const z1z1 = (z1 * z1) % SECP_P;
  const z2z2 = (z2 * z2) % SECP_P;
  const u1 = (x1 * z2z2) % SECP_P;
  const u2 = (x2 * z1z1) % SECP_P;
  const s1 = (y1 * z2 % SECP_P * z2z2) % SECP_P;
  const s2 = (y2 * z1 % SECP_P * z1z1) % SECP_P;
  if (u1 === u2) {
    if (s1 === s2) return secpDouble(p1);
    return null;
  }
  const h = mod(u2 - u1, SECP_P);
  const r = mod(s2 - s1, SECP_P);
  const hh = (h * h) % SECP_P;
  const hhh = (h * hh) % SECP_P;
  const v = (u1 * hh) % SECP_P;
  const x3 = mod(r * r - hhh - 2n * v, SECP_P);
  const y3 = mod(r * mod(v - x3, SECP_P) - s1 * hhh, SECP_P);
  const z3 = (h * z1 % SECP_P * z2) % SECP_P;
  return [x3, y3, z3];
}

function secpToAffine(pt) {
  if (!pt || pt[2] === 0n) return null;
  const zInv = modInv(pt[2], SECP_P);
  const zInv2 = (zInv * zInv) % SECP_P;
  const zInv3 = (zInv2 * zInv) % SECP_P;
  return { x: (pt[0] * zInv2) % SECP_P, y: (pt[1] * zInv3) % SECP_P };
}

function secpScalarMul(pt, k) {
  let acc = null;
  let cur = pt;
  let s = mod(k, SECP_N);
  while (s > 0n) {
    if ((s & 1n) === 1n) acc = secpAdd(acc, cur);
    cur = secpDouble(cur);
    s >>= 1n;
  }
  return acc;
}

const SECP_G = [SECP_GX, SECP_GY, 1n];

function bip340TaggedHash(tag, data) {
  const th = sha256(utf8(tag));
  return sha256(concatBytes(th, th, data));
}

export function bip340PublicKey(secret32) {
  if (secret32.byteLength !== 32) return null;
  let d = beBytesToBigInt(secret32);
  if (d >= SECP_N) d -= SECP_N;
  if (d === 0n) return null;
  const pt = secpToAffine(secpScalarMul(SECP_G, d));
  return pt ? bigIntToBeBytes32(pt.x) : null;
}

export function bip340Sign(message32, secret32, auxRand32 = new Uint8Array(32)) {
  if (message32.byteLength !== 32 || secret32.byteLength !== 32 || auxRand32.byteLength !== 32) {
    return null;
  }
  let d0 = beBytesToBigInt(secret32);
  if (d0 >= SECP_N) d0 -= SECP_N;
  if (d0 === 0n) return null;
  const P = secpToAffine(secpScalarMul(SECP_G, d0));
  if (!P) return null;
  const d = (P.y & 1n) === 0n ? d0 : SECP_N - d0;

  const auxHash = bip340TaggedHash('BIP0340/aux', auxRand32);
  const dBytes = bigIntToBeBytes32(d);
  const t = new Uint8Array(32);
  for (let i = 0; i < 32; i++) t[i] = dBytes[i] ^ auxHash[i];

  const pxBytes = bigIntToBeBytes32(P.x);
  const rand = bip340TaggedHash('BIP0340/nonce', concatBytes(t, pxBytes, message32));
  let k0 = beBytesToBigInt(rand);
  if (k0 >= SECP_N) k0 -= SECP_N;
  if (k0 === 0n) return null;
  const R = secpToAffine(secpScalarMul(SECP_G, k0));
  if (!R) return null;
  const k = (R.y & 1n) === 0n ? k0 : SECP_N - k0;

  const rxBytes = bigIntToBeBytes32(R.x);
  const eHash = bip340TaggedHash('BIP0340/challenge', concatBytes(rxBytes, pxBytes, message32));
  let e = beBytesToBigInt(eHash);
  if (e >= SECP_N) e -= SECP_N;

  const s = (k + ((e * d) % SECP_N)) % SECP_N;
  return concatBytes(rxBytes, bigIntToBeBytes32(s));
}

export function bip340Verify(sig64, message32, pub32) {
  if (!sig64 || sig64.byteLength !== 64 || !message32 || message32.byteLength !== 32 || !pub32 || pub32.byteLength !== 32) {
    return false;
  }
  const px = beBytesToBigInt(pub32);
  if (px >= SECP_P) return false;
  const c = (modPow(px, 3n, SECP_P) + 7n) % SECP_P;
  let py = modPow(c, (SECP_P + 1n) / 4n, SECP_P);
  if ((py * py) % SECP_P !== c) return false;
  if ((py & 1n) !== 0n) py = SECP_P - py;

  const rxBytes = sig64.subarray(0, 32);
  const r = beBytesToBigInt(rxBytes);
  const s = beBytesToBigInt(sig64.subarray(32, 64));
  if (r >= SECP_P || s >= SECP_N) return false;

  const eHash = bip340TaggedHash('BIP0340/challenge', concatBytes(rxBytes, pub32, message32));
  const e = beBytesToBigInt(eHash) % SECP_N;

  const sG = secpScalarMul(SECP_G, s);
  const negE = e === 0n ? 0n : SECP_N - e;
  const negEP = secpScalarMul([px, py, 1n], negE);
  const R = secpToAffine(secpAdd(sG, negEP));
  if (!R) return false;
  if ((R.y & 1n) !== 0n) return false;
  return R.x === r;
}

// ---------------------------------------------------------------------------
// Bech32 Encoding (`aft1...`) — Matches `P2PIdentity.swift`
// ---------------------------------------------------------------------------

const BECH32_CHARSET = 'qpzry9x8gf2tvdw0s3jn54khce6mua7l';
const BECH32_REV = new Map(Array.from(BECH32_CHARSET, (ch, i) => [ch, i]));
const BECH32_GEN = [0x3b6a57b2, 0x26508e6d, 0x1ea119fa, 0x3d4233dd, 0x2a1462b3];

function bech32Polymod(values) {
  let chk = 1;
  for (const v of values) {
    const b = chk >>> 25;
    chk = (((chk & 0x1ffffff) << 5) ^ v) >>> 0;
    for (let i = 0; i < 5; i++) {
      if ((b >>> i) & 1) chk = (chk ^ BECH32_GEN[i]) >>> 0;
    }
  }
  return chk >>> 0;
}

function bech32HrpExpand(hrp) {
  const ret = [];
  for (let i = 0; i < hrp.length; i++) ret.push(hrp.charCodeAt(i) >>> 5);
  ret.push(0);
  for (let i = 0; i < hrp.length; i++) ret.push(hrp.charCodeAt(i) & 31);
  return ret;
}

function convertBits(data, from, to, pad) {
  let acc = 0;
  let bits = 0;
  const ret = [];
  const maxv = (1 << to) - 1;
  for (const value of data) {
    acc = (acc << from) | value;
    bits += from;
    while (bits >= to) {
      bits -= to;
      ret.push((acc >>> bits) & maxv);
    }
  }
  if (pad) {
    if (bits > 0) ret.push((acc << (to - bits)) & maxv);
  } else if (bits >= from || ((acc << (to - bits)) & maxv) !== 0) {
    return null;
  }
  return ret;
}

export function bech32Encode(hrp, dataBytes) {
  const words = convertBits(dataBytes, 8, 5, true) || [];
  const values = [...bech32HrpExpand(hrp), ...words, 0, 0, 0, 0, 0, 0];
  const modVal = (bech32Polymod(values) ^ 1) >>> 0;
  const checksum = [];
  for (let i = 0; i < 6; i++) {
    checksum.push((modVal >>> (5 * (5 - i))) & 31);
  }
  return `${hrp}1${[...words, ...checksum].map((v) => BECH32_CHARSET[v]).join('')}`;
}

export function bech32Decode(encoded) {
  if (typeof encoded !== 'string') return null;
  const lower = encoded.trim().toLowerCase();
  const sep = lower.lastIndexOf('1');
  if (sep <= 0 || lower.length - sep - 1 < 6) return null;
  const hrp = lower.slice(0, sep);
  const dataPart = lower.slice(sep + 1);
  const values = [];
  for (const ch of dataPart) {
    if (!BECH32_REV.has(ch)) return null;
    values.push(BECH32_REV.get(ch));
  }
  if (bech32Polymod([...bech32HrpExpand(hrp), ...values]) !== 1) return null;
  const bytes = convertBits(values.slice(0, -6), 5, 8, false);
  if (!bytes) return null;
  return { hrp, data: new Uint8Array(bytes) };
}

// ---------------------------------------------------------------------------
// NodeIdentity (Byte-for-Byte Match with `Sources/AppleTalkP2P/P2PIdentity.swift`)
// ---------------------------------------------------------------------------

export function fingerprintForSigningPublicKey(pub32) {
  const hash = sha256(pub32);
  const hi = bytesToHex(hash.subarray(0, 2)).toUpperCase();
  const lo = bytesToHex(hash.subarray(2, 4)).toUpperCase();
  return `${hi}-${lo}`;
}

export function fingerprintForPeerID(peerID) {
  const bytes = hexToBytes(peerID);
  if (bytes && bytes.byteLength === 32) {
    return fingerprintForSigningPublicKey(bytes);
  }
  return String(peerID || '').slice(0, 8).toUpperCase();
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

export function defaultVirtualNetwork(pub32) {
  const hash = sha256(concatBytes(utf8('aftertalk.net.v1:'), pub32));
  const raw = (hash[0] << 8) | hash[1];
  return 10000 + (raw % 55000);
}

export function defaultVirtualNode(pub32) {
  const hash = sha256(concatBytes(utf8('aftertalk.node.v1:'), pub32));
  return 1 + (hash[0] % 253);
}

export function deriveEncryptionSeed(ed25519Seed32) {
  return hkdfSha256(ed25519Seed32, utf8('aftertalk.x25519.v1'), utf8('encryption-key'), 32);
}

/**
 * Derives the full AfterTalk `NodeIdentity` from a 32-byte master seed (or
 * generates a fresh cryptographically random 32-byte seed).
 *
 * Matches native Swift `NodeIdentity(seed:)` in `Sources/AppleTalkP2P/P2PIdentity.swift`
 * byte-for-byte.
 *
 * @param {Uint8Array|string|null} [seedInput]
 */
export function deriveNodeIdentity(seedInput = null) {
  let seed;
  if (seedInput instanceof Uint8Array) {
    if (seedInput.byteLength !== 32) throw new Error('Expected 32-byte Ed25519 seed');
    seed = seedInput.slice();
  } else if (typeof seedInput === 'string' && seedInput.trim().length > 0) {
    const parsed = hexToBytes(seedInput);
    if (!parsed || parsed.byteLength !== 32) throw new Error('Expected 64-char hex Ed25519 seed');
    seed = parsed;
  } else {
    seed = randomBytes(32);
  }

  const signingPublicKey = ed25519PublicKey(seed);
  const encryptionSeed = deriveEncryptionSeed(seed);
  const encryptionPublicKey = x25519PublicKey(encryptionSeed);
  const peerID = bytesToHex(signingPublicKey);
  const encryptionPublicKeyHex = bytesToHex(encryptionPublicKey);
  const peerCode = bech32Encode('aft', concatBytes(signingPublicKey, encryptionPublicKey));
  const fingerprint = fingerprintForSigningPublicKey(signingPublicKey);
  const virtualNetwork = defaultVirtualNetwork(signingPublicKey);
  const virtualNode = defaultVirtualNode(signingPublicKey);

  return {
    seed,
    seedHex: bytesToHex(seed),
    signingPublicKey,
    encryptionSeed,
    encryptionPublicKey,
    peerID,
    encryptionPublicKeyHex,
    peerCode,
    peerURI: `aftertalk://peer/${peerCode}`,
    fingerprint,
    defaultVirtualNetwork: virtualNetwork,
    defaultVirtualNode: virtualNode,
    sign(message) {
      return ed25519Sign(message, seed);
    },
  };
}

/**
 * Parses an `aft1...` Bech32 peer code, hex peer ID, or `aftertalk://peer/aft1...?invite=...` URI.
 */
export function parsePeerReference(raw) {
  if (typeof raw !== 'string') return null;
  const trimmed = raw.trim();
  if (!trimmed) return null;

  let codePart = trimmed;
  let inviteToken = null;
  let displayNameHint = null;

  if (trimmed.toLowerCase().startsWith('aftertalk://')) {
    try {
      const url = new URL(trimmed);
      const pathToken = url.pathname.replace(/^\/+|\/+$/g, '');
      if (url.hostname.toLowerCase() === 'peer' && pathToken) {
        codePart = pathToken;
      } else if (url.hostname) {
        codePart = url.hostname;
      } else {
        return null;
      }
      inviteToken = url.searchParams.get('invite') || null;
      displayNameHint = url.searchParams.get('name') || null;
    } catch {
      return null;
    }
  }

  const decoded = bech32Decode(codePart);
  if (decoded && decoded.hrp === 'aft') {
    if (decoded.data.byteLength === 64) {
      const signingPublicKey = decoded.data.subarray(0, 32);
      const encryptionPublicKey = decoded.data.subarray(32, 64);
      return {
        peerID: bytesToHex(signingPublicKey),
        signingPublicKey,
        encryptionPublicKey,
        encryptionPublicKeyHex: bytesToHex(encryptionPublicKey),
        inviteToken,
        displayNameHint,
      };
    }
    if (decoded.data.byteLength === 32) {
      const signingPublicKey = decoded.data;
      return {
        peerID: bytesToHex(signingPublicKey),
        signingPublicKey,
        encryptionPublicKey: null,
        encryptionPublicKeyHex: null,
        inviteToken,
        displayNameHint,
      };
    }
  }

  const hexData = hexToBytes(codePart);
  if (hexData && hexData.byteLength === 32) {
    return {
      peerID: bytesToHex(hexData),
      signingPublicKey: hexData,
      encryptionPublicKey: null,
      encryptionPublicKeyHex: null,
      inviteToken,
      displayNameHint,
    };
  }

  return null;
}

// ---------------------------------------------------------------------------
// AES-256-GCM (WebCrypto), X25519 Sealed Box, and Pairwise ECDH Key
// ---------------------------------------------------------------------------

async function importAesKey(key32) {
  return globalThis.crypto.subtle.importKey(
    'raw',
    key32,
    { name: 'AES-GCM' },
    false,
    ['encrypt', 'decrypt'],
  );
}

export async function aesGcmSealCombined(key32, plaintext, nonce12 = null) {
  const iv = nonce12 ? nonce12.slice() : randomBytes(12);
  const ck = await importAesKey(key32);
  const ctAndTag = new Uint8Array(
    await globalThis.crypto.subtle.encrypt(
      { name: 'AES-GCM', iv, tagLength: 128 },
      ck,
      plaintext,
    ),
  );
  return concatBytes(iv, ctAndTag);
}

export async function aesGcmOpenCombined(key32, combined) {
  if (!combined || combined.byteLength < 12 + 16) {
    throw new Error('Ciphertext too short');
  }
  const iv = combined.subarray(0, 12);
  const ctAndTag = combined.subarray(12);
  const ck = await importAesKey(key32);
  return new Uint8Array(
    await globalThis.crypto.subtle.decrypt(
      { name: 'AES-GCM', iv, tagLength: 128 },
      ck,
      ctAndTag,
    ),
  );
}

/**
 * Derives the 32-byte pairwise symmetric key `K_AB = HKDF-SHA256(X25519(myPriv, peerEncPub), info)`
 * matching `NodeIdentity.derivePairwiseKey(peerEncryptionPublicKey:info:)`.
 */
export function derivePairwiseKey(identity, peerEncPub32, info = 'aftertalk.pair.v1') {
  const pub = typeof peerEncPub32 === 'string' ? hexToBytes(peerEncPub32) : peerEncPub32;
  if (!pub || pub.byteLength !== 32) throw new Error('Invalid peer X25519 public key');
  const shared = x25519(identity.encryptionSeed, pub);
  return hkdfSha256(shared, utf8('aftertalk.p2p.salt.v1'), utf8(info), 32);
}

/**
 * X25519 ephemeral sealed box matching `NodeIdentity.seal(plaintext:toRecipientEncryptionKey:)`.
 * Wire layout: `[32B ephemeral X25519 pub][12B nonce][ciphertext][16B GCM tag]`.
 */
export async function sealInboxBox(plaintext, recipientEncPub32) {
  const pub = typeof recipientEncPub32 === 'string' ? hexToBytes(recipientEncPub32) : recipientEncPub32;
  if (!pub || pub.byteLength !== 32) throw new Error('Invalid recipient X25519 public key');
  const pt = plaintext instanceof Uint8Array ? plaintext : utf8(String(plaintext));
  const ephPriv = randomBytes(32);
  const ephPub = x25519PublicKey(ephPriv);
  const shared = x25519(ephPriv, pub);
  const sym = hkdfSha256(shared, concatBytes(ephPub, pub), utf8('aftertalk.inbox.v1'), 32);
  const combined = await aesGcmSealCombined(sym, pt);
  return concatBytes(ephPub, combined);
}

/**
 * Decrypts an X25519 ephemeral sealed box matching `NodeIdentity.unseal(_:)`.
 */
export async function unsealInboxBox(sealedBytes, identity) {
  if (!sealedBytes || sealedBytes.byteLength <= 32 + 12 + 16) {
    throw new Error('Invalid sealed inbox envelope');
  }
  const ephPub = sealedBytes.subarray(0, 32);
  const combined = sealedBytes.subarray(32);
  const shared = x25519(identity.encryptionSeed, ephPub);
  const sym = hkdfSha256(
    shared,
    concatBytes(ephPub, identity.encryptionPublicKey),
    utf8('aftertalk.inbox.v1'),
    32,
  );
  return aesGcmOpenCombined(sym, combined);
}

// ---------------------------------------------------------------------------
// NIP-13 Proof-of-Work — Matches `NIP13PoW` in `P2PIdentity.swift`
// ---------------------------------------------------------------------------

export function leadingZeroBits(digest) {
  let bits = 0;
  for (let i = 0; i < digest.byteLength; i++) {
    const b = digest[i];
    if (b === 0) {
      bits += 8;
    } else {
      bits += Math.clz32(b) - 24;
      break;
    }
  }
  return bits;
}

export function minePoW(payloadBytes, difficulty = 12) {
  if (difficulty <= 0) return 0;
  let nonce = 0;
  while (true) {
    const digest = sha256(concatBytes(payloadBytes, utf8(`:${nonce}`)));
    if (leadingZeroBits(digest) >= difficulty) return nonce;
    nonce++;
  }
}

export function verifyPoW(payloadBytes, nonce, difficulty = 12) {
  if (difficulty <= 0) return true;
  const digest = sha256(concatBytes(payloadBytes, utf8(`:${nonce}`)));
  return leadingZeroBits(digest) >= difficulty;
}

// ---------------------------------------------------------------------------
// Trystero Topics & Signed Signaling Payloads (`TrysteroSignaling.swift`)
// ---------------------------------------------------------------------------

export const DEFAULT_NOSTR_RELAYS = Object.freeze([
  'wss://relay.damus.io',
  'wss://nos.lol',
  'wss://relay.primal.net',
]);

export function topicHash(seed) {
  return bytesToHex(sha256(utf8(seed)));
}

export const DIRECTORY_TOPIC_HASH = topicHash('aftertalk.directory.v1');

export function inboxTag(peerID) {
  return topicHash(`aftertalk.inbox.v1:${String(peerID).toLowerCase()}`);
}

export function pairwiseTopicHash(peerA, peerB) {
  const a = String(peerA).toLowerCase();
  const b = String(peerB).toLowerCase();
  const [lo, hi] = a <= b ? [a, b] : [b, a];
  return topicHash(`aftertalk.pair.v1:${lo}:${hi}`);
}

export function isInitiator(localPeerID, remotePeerID) {
  return String(localPeerID).toLowerCase() > String(remotePeerID).toLowerCase();
}

/**
 * The one version number of the AfterTalk P2P protocol, `P2PProtocol.version` in Swift. Peers work
 * together only if theirs are equal. `docs/P2P_PROTOCOL.md` §3.0 says when to raise it, and which
 * formats must never change because they tell the versions apart.
 */
export const P2P_PROTOCOL_VERSION = 3;

function isProtocolVersion(value) {
  return Number.isSafeInteger(value) && value > 0;
}

function directoryCanonicalBytes(card) {
  const sortedServices = [...(card.services || [])].sort().join(',');
  const joined = [
    'dir',
    String(card.version),
    String(card.peerID).toLowerCase(),
    String(card.encryptionPublicKeyHex).toLowerCase(),
    String(card.displayName ?? ''),
    String(card.zoneName ?? ''),
    String(card.note ?? ''),
    String(card.accessMode ?? ''),
    sortedServices,
    String(card.timestamp),
  ].join('|');
  return utf8(joined);
}

/**
 * Signs a `SignedDirectoryCard` matching Swift `SignedDirectoryCard.init(...)` byte-for-byte.
 */
export function createSignedDirectoryCard({
  identity,
  displayName,
  zoneName = 'AfterTalk',
  note = '',
  accessMode = 'public',
  services = ['AppleShare'],
  powDifficulty = 12,
  version = P2P_PROTOCOL_VERSION,
  nowSeconds = Math.floor(Date.now() / 1000),
}) {
  const card = {
    version,
    peerID: identity.peerID,
    encryptionPublicKeyHex: identity.encryptionPublicKeyHex,
    displayName: String(displayName || '').slice(0, 48),
    zoneName: String(zoneName || '').slice(0, 32),
    note: String(note || '').slice(0, 96),
    accessMode,
    services: Array.isArray(services) ? [...services] : ['AppleShare'],
    timestamp: Math.trunc(nowSeconds),
    powNonce: 0,
    signatureHex: '',
  };
  const canonical = directoryCanonicalBytes(card);
  card.powNonce = minePoW(canonical, powDifficulty);
  const signedData = concatBytes(canonical, utf8(`:${card.powNonce}`));
  card.signatureHex = bytesToHex(identity.sign(signedData));
  return card;
}

/** Checks age, proof of work and signature. Accepts every protocol version. */
export function verifySignedDirectoryCard(card, { minPowDifficulty = 0, maxAgeSeconds = 300, nowSeconds = Math.floor(Date.now() / 1000) } = {}) {
  if (!card || !isProtocolVersion(card.version)) return false;
  // `Math.abs(NaN) > max` is false, so a missing or non-numeric timestamp must fail here.
  if (!Number.isSafeInteger(card.timestamp)) return false;
  const pub = canonicalPeerIDToBytes(card.peerID);
  const enc = hexToBytes(card.encryptionPublicKeyHex);
  const sig = hexToBytes(card.signatureHex);
  if (!pub || pub.byteLength !== 32 || !enc || enc.byteLength !== 32 || !sig || sig.byteLength !== 64) {
    return false;
  }
  if (Math.abs(Math.trunc(nowSeconds) - card.timestamp) > maxAgeSeconds) return false;
  const canonical = directoryCanonicalBytes(card);
  if (!verifyPoW(canonical, card.powNonce, minPowDifficulty)) return false;
  const signedData = concatBytes(canonical, utf8(`:${card.powNonce}`));
  return ed25519Verify(sig, signedData, pub);
}

/**
 * Decodes a 32-byte key only from its canonical spelling, 64 lowercase hex digits. Peer IDs are
 * compared as strings, so a signed message must use this one.
 */
function canonicalPeerIDToBytes(hex) {
  const bytes = hexToBytes(hex);
  return bytes && bytes.byteLength === 32 && bytesToHex(bytes) === hex ? bytes : null;
}

/** How long relays keep Trust Requests and replies for a peer that is offline. */
export const INBOX_RETENTION_SECONDS = 7 * 24 * 3600;
/** Accepted clock difference; also the lifetime of a `public_hello` and of a pairwise signal. */
export const SIGNAL_MAX_AGE_SECONDS = 300;

const INBOX_KINDS = new Set(['trust_request', 'trust_accepted', 'trust_revoked', 'public_hello']);

/** Messages a stranger can send unasked carry proof of work, with or without an invite token. */
function inboxKindRequiresPoW(kind) {
  return kind === 'trust_request' || kind === 'public_hello';
}

/** Every field as `<UTF-8 length in decimal>:<bytes>`. */
function lengthPrefixedBytes(fields) {
  return concatBytes(...fields.flatMap((field) => {
    const bytes = utf8(field);
    return [utf8(`${bytes.byteLength}:`), bytes];
  }));
}

/** The signed bytes of an inbox message. */
function inboxCanonicalBytes(msg) {
  return lengthPrefixedBytes([
    'aftertalk.inbox',
    String(msg.version),
    String(msg.kind),
    String(msg.fromPeerID).toLowerCase(),
    String(msg.toPeerID).toLowerCase(),
    String(msg.fromEncryptionPublicKeyHex).toLowerCase(),
    String(msg.displayName ?? ''),
    String(msg.zoneName ?? ''),
    String(msg.note ?? ''),
    String(msg.inviteToken ?? ''),
    msg.viaDirectory === true ? 'directory' : '',
    String(msg.timestamp),
  ]);
}

/** Reserved `kind` of the reply to a message in another protocol version. */
export const VERSION_NOTICE_KIND = 'unsupported_version';

function versionNoticeBytes(notice) {
  return lengthPrefixedBytes([
    'aftertalk.version', String(notice.version), notice.fromPeerID, notice.toPeerID, String(notice.timestamp),
  ]);
}

/** Creates a `P2PVersionNotice` matching Swift (§3.4.1). Its format is the same in every version. */
export function createVersionNotice({
  identity,
  recipientPeerID,
  version = P2P_PROTOCOL_VERSION,
  nowSeconds = Math.floor(Date.now() / 1000),
}) {
  const notice = {
    kind: VERSION_NOTICE_KIND,
    version,
    fromPeerID: identity.peerID,
    toPeerID: String(recipientPeerID).toLowerCase(),
    timestamp: Math.trunc(nowSeconds),
    signatureHex: '',
  };
  notice.signatureHex = bytesToHex(identity.sign(versionNoticeBytes(notice)));
  return notice;
}

/** Checks recipient, age and signature. */
export function verifyVersionNotice(notice, { recipientPeerID, nowSeconds = Math.floor(Date.now() / 1000) }) {
  if (notice?.kind !== VERSION_NOTICE_KIND || !isProtocolVersion(notice.version)) return false;
  if (notice.toPeerID !== recipientPeerID.toLowerCase() || !Number.isSafeInteger(notice.timestamp)) return false;
  if (Math.abs(Math.trunc(nowSeconds) - notice.timestamp) > SIGNAL_MAX_AGE_SECONDS) return false;
  const pub = canonicalPeerIDToBytes(notice.fromPeerID);
  const sig = hexToBytes(notice.signatureHex);
  return Boolean(pub && sig?.byteLength === 64) && ed25519Verify(sig, versionNoticeBytes(notice), pub);
}

/**
 * Creates a `SignedInboxMessage` matching Swift `SignedInboxMessage.init(...)` byte-for-byte.
 */
export function createSignedInboxMessage({
  kind,
  identity,
  recipientPeerID,
  displayName,
  zoneName = 'AfterTalk',
  note = '',
  inviteToken = null,
  viaDirectory = false,
  powDifficulty = 12,
  nowSeconds = Math.floor(Date.now() / 1000),
}) {
  const msg = {
    version: P2P_PROTOCOL_VERSION,
    kind,
    fromPeerID: identity.peerID,
    toPeerID: String(recipientPeerID).toLowerCase(),
    fromEncryptionPublicKeyHex: identity.encryptionPublicKeyHex,
    displayName: String(displayName || '').slice(0, 48),
    zoneName: String(zoneName || '').slice(0, 32),
    note: String(note || '').slice(0, 140),
    ...(inviteToken ? { inviteToken } : {}),
    ...(viaDirectory ? { viaDirectory: true } : {}),
    timestamp: Math.trunc(nowSeconds),
    powNonce: 0,
    signatureHex: '',
  };
  const canonical = inboxCanonicalBytes(msg);
  msg.powNonce = inboxKindRequiresPoW(kind) ? minePoW(canonical, powDifficulty) : 0;
  const signedData = concatBytes(canonical, utf8(`:${msg.powNonce}`));
  msg.signatureHex = bytesToHex(identity.sign(signedData));
  return msg;
}

/** Checks recipient, age, proof of work and signature. */
export function verifySignedInboxMessage(msg, {
  recipientPeerID,
  minRequestPowDifficulty = 0,
  nowSeconds = Math.floor(Date.now() / 1000),
} = {}) {
  if (!msg || msg.version !== P2P_PROTOCOL_VERSION || !INBOX_KINDS.has(msg.kind)) return false;
  if (typeof recipientPeerID !== 'string' || msg.toPeerID !== recipientPeerID.toLowerCase()) return false;
  if (!Number.isSafeInteger(msg.timestamp)) return false;
  const age = Math.trunc(nowSeconds) - msg.timestamp;
  const maxAge = msg.kind === 'public_hello' ? SIGNAL_MAX_AGE_SECONDS : INBOX_RETENTION_SECONDS;
  if (age < -SIGNAL_MAX_AGE_SECONDS || age > maxAge) return false;
  const pub = canonicalPeerIDToBytes(msg.fromPeerID);
  const enc = hexToBytes(msg.fromEncryptionPublicKeyHex);
  const sig = hexToBytes(msg.signatureHex);
  if (!pub || pub.byteLength !== 32 || !enc || enc.byteLength !== 32 || !sig || sig.byteLength !== 64) {
    return false;
  }
  const canonical = inboxCanonicalBytes(msg);
  if (inboxKindRequiresPoW(msg.kind) && minRequestPowDifficulty > 0) {
    if (!verifyPoW(canonical, msg.powNonce, minRequestPowDifficulty)) return false;
  }
  const signedData = concatBytes(canonical, utf8(`:${msg.powNonce}`));
  return ed25519Verify(sig, signedData, pub);
}

export async function sealSignedInboxMessage(msgObj, recipientEncPubHex) {
  const plaintext = utf8(JSON.stringify(msgObj));
  const sealed = await sealInboxBox(plaintext, recipientEncPubHex);
  return bytesToBase64(sealed);
}

/**
 * Opens a sealed inbox message of any protocol version.
 *
 * @returns {Promise<object|null>} a verified message or version notice of this version's format; or
 *   `{ kind: 'other_version', ... }` with the unauthenticated envelope of a message in another
 *   version; or null.
 */
export async function unsealSignedInboxMessage(base64Content, identity, opts = {}) {
  const raw = base64ToBytes(base64Content);
  if (!raw) return null;
  try {
    const plaintext = await unsealInboxBox(raw, identity);
    const msg = JSON.parse(textDecoder.decode(plaintext));
    const verifyOpts = { ...opts, recipientPeerID: identity.peerID };
    if (msg?.kind === VERSION_NOTICE_KIND) return verifyVersionNotice(msg, verifyOpts) ? msg : null;
    if (isProtocolVersion(msg?.version) && msg.version !== P2P_PROTOCOL_VERSION) {
      const enc = hexToBytes(msg.fromEncryptionPublicKeyHex);
      if (!canonicalPeerIDToBytes(msg.fromPeerID) || enc?.byteLength !== 32) return null;
      return {
        kind: 'other_version',
        version: msg.version,
        fromPeerID: msg.fromPeerID,
        fromEncryptionPublicKeyHex: bytesToHex(enc),
      };
    }
    return verifySignedInboxMessage(msg, verifyOpts) ? msg : null;
  } catch {
    return null;
  }
}

export async function encryptPairwiseSignal(signalObj, pairwiseKey32) {
  const plaintext = utf8(JSON.stringify(signalObj));
  const combined = await aesGcmSealCombined(pairwiseKey32, plaintext);
  return bytesToBase64(combined);
}

export async function decryptPairwiseSignal(base64Content, pairwiseKey32) {
  const raw = base64ToBytes(base64Content);
  if (!raw) return null;
  try {
    const plaintext = await aesGcmOpenCombined(pairwiseKey32, raw);
    return JSON.parse(textDecoder.decode(plaintext));
  } catch {
    return null;
  }
}

// ---------------------------------------------------------------------------
// NIP-01 Outer Nostr Event Builder & Verifier (`NostrEventBuilder`)
// ---------------------------------------------------------------------------

export function buildSignedNostrEvent({
  secretKey32,
  kind,
  topicTag,
  content,
  createdAt = Math.floor(Date.now() / 1000),
  dTag = null,
  auxRand32 = null,
}) {
  const pubKey = bip340PublicKey(secretKey32);
  if (!pubKey) return null;
  const pubHex = bytesToHex(pubKey);
  const tags = (kind >= 30000 && kind < 40000)
    ? [['t', topicTag], ['d', dTag || bytesToHex(randomBytes(8))]]
    : [['t', topicTag]];
  const ts = Math.trunc(createdAt);
  const canonical = JSON.stringify([0, pubHex, ts, kind, tags, content]);
  const idBytes = sha256(utf8(canonical));
  const idHex = bytesToHex(idBytes);
  const sig = bip340Sign(idBytes, secretKey32, auxRand32 || randomBytes(32));
  if (!sig) return null;
  const sigHex = bytesToHex(sig);
  const event = {
    id: idHex,
    pubkey: pubHex,
    created_at: ts,
    kind,
    tags,
    content,
    sig: sigHex,
  };
  return {
    id: idHex,
    event,
    frame: JSON.stringify(['EVENT', event]),
  };
}

export function verifyNostrEvent(event) {
  if (!event || typeof event !== 'object') return false;
  const pub = hexToBytes(event.pubkey);
  const sig = hexToBytes(event.sig);
  const idBytes = hexToBytes(event.id);
  if (!pub || pub.byteLength !== 32 || !sig || sig.byteLength !== 64 || !idBytes || idBytes.byteLength !== 32) {
    return false;
  }
  const canonical = JSON.stringify([0, event.pubkey, event.created_at, event.kind, event.tags, event.content]);
  const expectedId = sha256(utf8(canonical));
  if (bytesToHex(expectedId) !== event.id) return false;
  return bip340Verify(sig, expectedId, pub);
}
