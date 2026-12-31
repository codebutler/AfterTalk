// bech32.mjs
// Bech32 (BIP-173 without its length limit), as in `P2PIdentity+PeerCode.swift`: the text form of peer
// codes (`aft1...`) and admin keys (`aftadmin1...`).

import { bytesToHex, concatBytes, hexToBytes } from './hybrid.mjs';

const CHARSET = 'qpzry9x8gf2tvdw0s3jn54khce6mua7l';
const GENERATOR = [0x3b6a57b2, 0x26508e6d, 0x1ea119fa, 0x3d4233dd, 0x2a1462b3];
const CHECKSUM_LENGTH = 6;

function polymod(values) {
  let checksum = 1;
  for (const value of values) {
    const top = checksum >>> 25;
    checksum = (((checksum & 0x1ffffff) << 5) ^ value) >>> 0;
    for (let i = 0; i < 5; i++) {
      if ((top >>> i) & 1) checksum = (checksum ^ GENERATOR[i]) >>> 0;
    }
  }
  return checksum;
}

function expandPrefix(prefix) {
  const codes = Array.from(prefix, (c) => c.charCodeAt(0));
  return [...codes.map((c) => c >>> 5), 0, ...codes.map((c) => c & 31)];
}

/** Regroups bits. Without `pad`, returns null if the left-over bits are not zero padding. */
function convertBits(data, from, to, pad) {
  let accumulator = 0;
  let bits = 0;
  const out = [];
  const mask = (1 << to) - 1;
  for (const value of data) {
    accumulator = ((accumulator << from) | value) & 0xffff;
    bits += from;
    while (bits >= to) {
      bits -= to;
      out.push((accumulator >>> bits) & mask);
    }
  }
  const rest = (accumulator << (to - bits)) & mask;
  if (pad) {
    if (bits > 0) out.push(rest);
  } else if (bits >= from || rest !== 0) {
    return null;
  }
  return out;
}

export function bech32Encode(prefix, bytes) {
  const words = convertBits(bytes, 8, 5, true);
  const checksum = polymod([...expandPrefix(prefix), ...words, 0, 0, 0, 0, 0, 0]) ^ 1;
  for (let i = 0; i < CHECKSUM_LENGTH; i++) words.push((checksum >>> (5 * (5 - i))) & 31);
  return `${prefix}1${words.map((word) => CHARSET[word]).join('')}`;
}

/** @returns {{prefix: string, bytes: Uint8Array} | null} */
export function bech32Decode(text) {
  const trimmed = text.trim();
  const lower = trimmed.toLowerCase();
  // BIP-173: a decoder refuses mixed case.
  if (trimmed !== lower && trimmed !== trimmed.toUpperCase()) return null;
  const separator = lower.lastIndexOf('1');
  if (separator < 1 || separator + 1 + CHECKSUM_LENGTH > lower.length) return null;
  const prefix = lower.slice(0, separator);
  const words = Array.from(lower.slice(separator + 1), (c) => CHARSET.indexOf(c));
  if (words.includes(-1) || polymod([...expandPrefix(prefix), ...words]) !== 1) return null;
  const bytes = convertBits(words.slice(0, -CHECKSUM_LENGTH), 5, 8, false);
  return bytes && { prefix, bytes: Uint8Array.from(bytes) };
}

// MARK: Peer codes (docs/P2P_PROTOCOL.md section 2)

/** The version of the peer code format, its first byte. */
const PEER_CODE_VERSION = 1;

/** The bytes of a peer ID in its only valid spelling, 64 lowercase hex digits; IDs are compared as strings. */
export function peerIDToBytes(peerID) {
  const bytes = hexToBytes(peerID);
  return bytes?.length === 32 && bytesToHex(bytes) === peerID ? bytes : null;
}

export function peerCodeFor(peerID) {
  return bech32Encode('aft', concatBytes(Uint8Array.of(PEER_CODE_VERSION), peerIDToBytes(peerID)));
}

/** The peer ID in an `aft1...` code, or null. */
export function peerIDFromCode(code) {
  const decoded = bech32Decode(code);
  if (decoded?.prefix !== 'aft' || decoded.bytes.length !== 33 || decoded.bytes[0] !== PEER_CODE_VERSION) return null;
  return bytesToHex(decoded.bytes.subarray(1));
}
