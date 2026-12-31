// hybrid-crypto.test.mjs
// Unit tests for the cryptography shared by the demo and the admin page (`../crypto/hybrid.mjs`),
// also against vectors made by the Swift side.
//
// Run with:
//   node --test scripts/wasm/demo/hybrid-crypto.test.mjs

import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import {
  NodePublicKeys, SecureChannel, SessionSecrets, base64ToBytes, bytesToBase64, bytesToHex, concatBytes, hexToBytes, hkdf, hybridSign, hybridVerify,
  nodeKeysFromSeed, openKeyCard, openSealedFrame, parseSignedMessage, sealFrame, sealKeyCard, sha256, signMessage, utf8,
  verifyMessage, xwing,
} from './crypto/hybrid.mjs';

const alice = nodeKeysFromSeed(new Uint8Array(32).fill(7));
const bob = nodeKeysFromSeed(new Uint8Array(32).fill(9));
const LABEL = 'aftertalk.test';
const text = (bytes) => new TextDecoder().decode(bytes);

test('messages, key cards and records made by the native build are accepted', async () => {
  const vectors = JSON.parse(readFileSync(new URL('../../../Tests/HybridCryptoTests/Vectors/swift.json', import.meta.url)));
  const frame = await openSealedFrame(hexToBytes(vectors.sealed), LABEL, alice);
  const message = verifyMessage(frame, { label: LABEL, recipientID: alice.publicKeys.id, minPowDifficulty: 10 });
  assert.equal(message.senderKeys.peerID, bob.publicKeys.peerID);
  assert.equal(text(message.payload), 'Grüße');
  assert.equal(bytesToHex(message.signedBytes), vectors.signedBytes);
  assert.equal((await openKeyCard(vectors.keyCard, bob.publicKeys.peerID)).peerID, bob.publicKeys.peerID);

  const secret = xwing.decapsulate(hexToBytes(vectors.sessionCiphertext), xwing.keygen(new Uint8Array(32).fill(3)).secretKey);
  const received = [];
  await new SecureChannel({
    secrets: new SessionSecrets(secret, sha256(utf8('transcript'))), name: 'ctrl', role: 'initiator', isStrict: true,
    send: () => {}, receive: (m) => received.push(text(m)),
  }).handleRecord(hexToBytes(vectors.controlRecord));
  assert.deepEqual(received, ['from Swift']);
});

test('a signature is good for its message, context and key only', async () => {
  const signature = await hybridSign(utf8('m'), 'a', alice);
  const key = alice.publicKeys.signingKey;
  assert.ok(hybridVerify(signature, utf8('m'), 'a', key));
  assert.ok(!hybridVerify(signature, utf8('n'), 'a', key));
  assert.ok(!hybridVerify(signature, utf8('m'), 'b', key));
  assert.ok(!hybridVerify(signature, utf8('m'), 'a', bob.publicKeys.signingKey));
  assert.ok(!hybridVerify(signature.subarray(1), utf8('m'), 'a', key));
  for (const index of [0, 3308, 3309, 3372]) {
    const damaged = signature.slice();
    damaged[index] ^= 1;
    assert.ok(!hybridVerify(damaged, utf8('m'), 'a', key), `byte ${index}`);
  }
});

test('a signed message is bound to recipient, sender and proof of work', async () => {
  const options = { payload: utf8('hello'), label: LABEL, sender: alice, recipientID: bob.publicKeys.id };
  const { frame } = await signMessage(options);
  const check = (f, changes = {}) => verifyMessage(f, {
    label: LABEL, recipientID: bob.publicKeys.id, senderKeys: alice.publicKeys, ...changes,
  });
  assert.equal(text(check(frame).payload), 'hello');
  assert.equal(check(frame, { label: 'other' }), null);
  assert.equal(check(frame, { recipientID: alice.publicKeys.id }), null);
  assert.equal(check(frame, { senderKeys: bob.publicKeys }), null);
  assert.equal(check(frame, { senderKeys: null }), null);
  assert.equal(check(frame, { minPowDifficulty: 20 }), null);
  assert.equal(parseSignedMessage(frame.subarray(0, 100)), null);

  const withKeys = (await signMessage({ ...options, includesKeys: true, powDifficulty: 8 })).frame;
  assert.equal(check(withKeys, { senderKeys: null, minPowDifficulty: 8 }).senderKeys.peerID, alice.publicKeys.peerID);
  assert.equal(check(withKeys, { senderKeys: bob.publicKeys }), null);
  for (let index = 0; index < withKeys.length; index += 211) {
    const damaged = withKeys.slice();
    damaged[index] ^= 1;
    assert.equal(check(damaged, { senderKeys: null }), null, `byte ${index}`);
  }
});

test('only the recipient opens a sealed message, and a key card only matches its peer ID', async () => {
  const sealed = await sealFrame(utf8('secret'), LABEL, bob.publicKeys);
  assert.equal(text(await openSealedFrame(sealed, LABEL, bob)), 'secret');
  assert.equal(await openSealedFrame(sealed, 'other', bob), null);
  assert.equal(await openSealedFrame(sealed, LABEL, alice), null);
  sealed[500] ^= 1;
  assert.equal(await openSealedFrame(sealed, LABEL, bob), null);

  const card = await sealKeyCard(alice.publicKeys);
  assert.equal((await openKeyCard(card, alice.publicKeys.peerID)).peerID, alice.publicKeys.peerID);
  assert.equal(await openKeyCard(card, bob.publicKeys.peerID), null);
  assert.ok(base64ToBytes(card).length > 3200);
  // Whoever knows Alice's ID can encrypt other keys under it.
  const key = await crypto.subtle.importKey(
    'raw', hkdf(sha256, alice.publicKeys.id, utf8('aftertalk.key-card.v2'), utf8('content'), 32), 'AES-GCM', false, ['encrypt'],
  );
  const forge = async (keys) => {
    const iv = new Uint8Array(12);
    const sealed = new Uint8Array(await crypto.subtle.encrypt({ name: 'AES-GCM', iv }, key, keys.bundle));
    return openKeyCard(bytesToBase64(concatBytes(iv, sealed)), alice.publicKeys.peerID);
  };
  assert.equal((await forge(alice.publicKeys)).peerID, alice.publicKeys.peerID);
  assert.equal(await forge(bob.publicKeys), null);
  assert.throws(() => new NodePublicKeys(new Uint8Array(10)));
});

function channelPair(isStrict) {
  const secrets = new SessionSecrets(new Uint8Array(32), new Uint8Array([1]));
  const records = [];
  const received = [];
  const errors = [];
  const sender = new SecureChannel({
    secrets, name: 'c', role: 'initiator', isStrict, send: (r) => records.push(r), receive: () => {},
  });
  const receiver = new SecureChannel({
    secrets, name: 'c', role: 'responder', isStrict, send: () => {}, receive: (m) => received.push(text(m)),
    fail: (e) => errors.push(e),
  });
  return { sender, receiver, records, received, errors };
}

test('a reliable channel keeps the order of calls and fails for good on a repeated record', async () => {
  const { sender, receiver, records, received, errors } = channelPair(true);
  await Promise.all(Array.from({ length: 20 }, (_, i) => sender.send(utf8(String(i)))));
  await Promise.all(records.slice(0, 10).map((r) => receiver.handleRecord(r)));
  assert.deepEqual(received, Array.from({ length: 10 }, (_, i) => String(i)));
  await receiver.handleRecord(records[3]);
  await receiver.handleRecord(records[10]);
  assert.equal(received.length, 10);
  assert.equal(errors.length, 1);
});

test('a reliable channel fails when a record is missing', async () => {
  const { sender, receiver, records, received, errors } = channelPair(true);
  for (const message of ['0', '1', '2']) await sender.send(utf8(message));
  await receiver.handleRecord(records[0]);
  await receiver.handleRecord(records[2]);
  assert.deepEqual(received, ['0']);
  assert.equal(errors.length, 1);
});

test('a datagram channel accepts records in any order, but none twice', async () => {
  const { sender, receiver, records, received, errors } = channelPair(false);
  for (let i = 0; i < 1100; i++) await sender.send(utf8(String(i)));
  for (const i of [5, 3, 3, 5, 1026, 1, 2, 3, 4, 4, 1030, 1026, 1027]) await receiver.handleRecord(records[i]);
  assert.deepEqual(received, ['5', '3', '1026', '4', '1030', '1027']);
  const damaged = records[1028].slice();
  damaged[20] ^= 1;
  await receiver.handleRecord(damaged);
  await receiver.handleRecord(records[1028].subarray(0, 10));
  await receiver.handleRecord(records[1028]);
  assert.equal(received.at(-1), '1028');
  assert.equal(errors.length, 0);
});
