// nostr.mjs
// Topics and signed events (NIP-01, BIP-340 Schnorr signatures) for the Nostr relays that carry
// AfterTalk's signaling. `docs/P2P_PROTOCOL.md` section 3.1 describes the topics.

import { bytesToHex, hexToBytes, randomBytes, schnorr, sha256, utf8 } from './hybrid.mjs';

export const DEFAULT_NOSTR_RELAYS = Object.freeze([
  'wss://relay.damus.io',
  'wss://nos.lol',
  'wss://relay.primal.net',
]);

export function topicHash(seed) {
  return bytesToHex(sha256(utf8(seed)));
}

export function keyCardTag(peerID) {
  return topicHash(`aftertalk.keycard.v2:${peerID}`);
}

/**
 * Relays only take signed events, but nothing relies on this signature: the content protects itself.
 *
 * @param {object} event
 * @param {string|null} [event.dTag] For stored kinds: events with the same `dTag` and key replace
 *   each other (NIP-01, addressable events).
 */
export function buildSignedNostrEvent({
  secretKey32, kind, topicTag, content, createdAt = Date.now() / 1000, dTag = null, auxRand32 = randomBytes(32),
}) {
  const pubkey = bytesToHex(schnorr.getPublicKey(secretKey32));
  const tags = [['t', topicTag]];
  if (kind >= 30000 && kind < 40000) tags.push(['d', dTag || bytesToHex(randomBytes(8))]);
  const created_at = Math.trunc(createdAt);
  const idBytes = sha256(utf8(JSON.stringify([0, pubkey, created_at, kind, tags, content])));
  const id = bytesToHex(idBytes);
  const event = {
    id, pubkey, created_at, kind, tags, content, sig: bytesToHex(schnorr.sign(idBytes, secretKey32, auxRand32)),
  };
  return { id, event, frame: JSON.stringify(['EVENT', event]) };
}

export function verifyNostrEvent(event) {
  if (!event || typeof event !== 'object') return false;
  const pubkey = hexToBytes(event.pubkey);
  const sig = hexToBytes(event.sig);
  if (pubkey?.length !== 32 || sig?.length !== 64) return false;
  const id = sha256(utf8(JSON.stringify([0, event.pubkey, event.created_at, event.kind, event.tags, event.content])));
  try {
    return bytesToHex(id) === event.id && schnorr.verify(sig, id, pubkey);
  } catch {
    return false;
  }
}
