// make-vectors.mjs
// Writes the vectors that the Swift tests check: node scripts/wasm/crypto/make-vectors.mjs
// `swift.json` next to them comes from the Swift side; see `VectorTests.swift`.

import { writeFileSync } from 'node:fs';
import {
  SecureChannel, SessionSecrets, bytesToHex, hybridSign, nodeKeysFromSeed, sealFrame, sealKeyCard, sha256, signMessage,
  utf8, xwing,
} from './hybrid.mjs';

const seed = (byte) => new Uint8Array(32).fill(byte);
const alice = nodeKeysFromSeed(seed(7));
const bob = nodeKeysFromSeed(seed(9));
const payload = utf8('{"kind":"trust_request","note":"Grüße"}');
const { frame, signedBytes } = await signMessage({
  payload, label: 'aftertalk.test', sender: alice, recipientID: bob.publicKeys.id, includesKeys: true, powDifficulty: 10,
});
const oneTime = xwing.keygen(seed(3));
const { cipherText, sharedSecret } = xwing.encapsulate(oneTime.publicKey);
const secrets = new SessionSecrets(sharedSecret, sha256(utf8('transcript')));
const records = [];
const channel = new SecureChannel({
  secrets, name: 'ddp', role: 'initiator', isStrict: false, send: (r) => records.push(bytesToHex(r)), receive: () => {},
});
for (const text of ['one', 'two', '']) await channel.send(utf8(text));

writeFileSync(new URL('../../../Tests/HybridCryptoTests/Vectors/browser.json', import.meta.url), `${JSON.stringify({
  aliceSeed: bytesToHex(seed(7)),
  bobSeed: bytesToHex(seed(9)),
  alicePublicKeysSHA256: bytesToHex(sha256(alice.publicKeys.bundle)),
  alicePeerID: alice.publicKeys.peerID,
  bobPeerID: bob.publicKeys.peerID,
  signature: bytesToHex(await hybridSign(utf8('message'), 'context', alice)),
  label: 'aftertalk.test',
  payload: bytesToHex(payload),
  signedBytes: bytesToHex(signedBytes),
  sealed: bytesToHex(await sealFrame(frame, 'aftertalk.test', bob.publicKeys)),
  keyCard: await sealKeyCard(alice.publicKeys),
  sessionSeed: bytesToHex(seed(3)),
  sessionCiphertext: bytesToHex(cipherText),
  records,
}, null, 2)}\n`);
