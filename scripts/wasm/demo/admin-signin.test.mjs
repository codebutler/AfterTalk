// admin-signin.test.mjs
// Unit tests for the browser side of the admin sign-in (`../admin/admin-*.mjs`).
//
// Run with:
//   node --test scripts/wasm/demo/admin-signin.test.mjs

import test from 'node:test';
import assert from 'node:assert/strict';
import {
  ClientHandshake,
  adminChannel,
  adminKeyInHash,
  adminTopicTag,
  challengeMessage,
  handshakeTranscriptHash,
  offerProof,
  loadOrCreateBrowserIdentity,
  makeAdminPairingKey,
  openAdminSignal,
  pairingProof,
  parseAdminPairingKey,
  readHandshakeAck,
  resolvePeerID,
  sealAdminSignal,
} from '../admin/admin-crypto.mjs';
import { cborDecode, cborEncode } from '../admin/admin-cbor.mjs';
import { BrowserAdminTransport, DEFAULT_NOSTR_RELAYS, configuredNostrRelays } from '../admin/admin-webrtc.mjs';
import { peerCodeFor } from '../crypto/bech32.mjs';
import {
  NodePublicKeys, SessionSecrets, bytesToHex, concatBytes, equalBytes, hybridSign, hybridVerify, nodeKeysFromSeed, xwing,
} from '../crypto/hybrid.mjs';

const filled = (length, value) => new Uint8Array(length).fill(value);
const daemonKeys = nodeKeysFromSeed(filled(32, 7));
const clientKeys = nodeKeysFromSeed(filled(32, 8));
const strangerKeys = nodeKeysFromSeed(filled(32, 9));
const client = { keys: clientKeys, peerID: clientKeys.publicKeys.peerID };
const secret = filled(32, 5);

/** A transport connected to a daemon in this process, which follows section 10.1. */
function connect({ signer = daemonKeys, changeChallenge = (frame) => frame, changeRecord = (record) => record } = {}) {
  const transport = new BrowserAdminTransport();
  const daemon = { received: [], records: [], failure: null, channel: null };
  const toClient = (bytes) => queueMicrotask(() => transport._handleBytes(bytes));
  daemon.start = async (hello) => {
    const { cipherText, sharedSecret } = xwing.encapsulate(cborDecode(hello).key_exchange);
    const frame = cborEncode({
      handshake_version: 3,
      daemon_keys: signer.publicKeys.bundle,
      key_exchange: cipherText,
      signature: await hybridSign(
        challengeMessage(hello, signer.publicKeys.id, cipherText), 'aftertalk.admin-daemon.v2', signer,
      ),
    });
    daemon.transcriptHash = handshakeTranscriptHash(hello, frame);
    daemon.channel = adminChannel(new SessionSecrets(sharedSecret, daemon.transcriptHash), 'responder', {
      send: (record) => { daemon.records.push(record); toClient(changeRecord(record)); },
      receive: (message) => daemon.received.push(message),
      fail: (error) => { daemon.failure = error; },
    });
    toClient(changeChallenge(frame));
  };
  daemon.sentBytes = [];
  const signIn = (options = {}) => transport._authenticate({
    sendBytes: (bytes) => {
      daemon.sentBytes.push(bytes);
      if (!daemon.channel) void daemon.start(bytes);
      else {
        void daemon.channel.handleRecord(bytes).then(() => {
          if (daemon.received.length === 1) void daemon.channel.send(cborEncode({ accepted: { hostName: 'Pi' } }));
        });
      }
    },
    identity: client,
    credential: { daemonPeerID: daemonKeys.publicKeys.peerID, oneTimeSecret: secret },
    clientLabel: 'Test',
    timeoutMs: 1000,
    ...options,
  });
  return { transport, daemon, signIn, toClient };
}

/** The part of IndexedDB that `admin-crypto.mjs` uses. Stores values by structured clone. */
function createFakeIndexedDB() {
  const stores = new Map();
  const request = (result) => {
    const req = { result };
    queueMicrotask(() => {
      if (isNew) req.onupgradeneeded?.();
      isNew = false;
      req.onsuccess?.();
    });
    return req;
  };
  let isNew = true;
  const db = {
    objectStoreNames: { contains: (name) => stores.has(name) },
    deleteObjectStore: (name) => stores.delete(name),
    close: () => {},
    createObjectStore: (name) => stores.set(name, new Map()),
    transaction: () => ({
      objectStore: (name) => ({
        get: (key) => request(stores.get(name).get(key)),
        put: (value, key) => request(void stores.get(name).set(key, structuredClone(value))),
      }),
    }),
  };
  return { open: () => request(db) };
}

test('a link cannot choose the relays used for the admin sign-in', () => {
  const location = { search: '?relays=wss://evil.example', hash: '#relays=wss://evil.example' };
  assert.deepEqual(configuredNostrRelays({ location }), DEFAULT_NOSTR_RELAYS);
  assert.deepEqual(configuredNostrRelays({ location, __AFTERTALK_NOSTR_RELAYS__: [] }), DEFAULT_NOSTR_RELAYS);
  assert.deepEqual(
    configuredNostrRelays({ location, __AFTERTALK_NOSTR_RELAYS__: ['ws://127.0.0.1:1'] }),
    ['ws://127.0.0.1:1'],
  );
});

test('the identity is kept, and its Ed25519 key cannot be exported', async (t) => {
  t.after(() => { delete globalThis.indexedDB; });
  globalThis.indexedDB = createFakeIndexedDB();
  const created = await loadOrCreateBrowserIdentity();
  const stored = await loadOrCreateBrowserIdentity();
  assert.equal(stored.peerID, created.peerID);
  assert.equal(created.peerID, new NodePublicKeys(created.keys.publicKeys.bundle).peerID);
  assert.equal(resolvePeerID(created.peerCode), created.peerID);
  const db = globalThis.indexedDB.open().result;
  const record = db.transaction('identity').objectStore('identity').get('hybrid-v2').result;
  assert.equal(record.ed25519PrivateKey.extractable, false);
  assert.equal('ed25519Seed' in record, false);

  const message = new TextEncoder().encode('challenge');
  const signature = await hybridSign(message, 'test', stored.keys);
  assert.equal(hybridVerify(signature, message, 'test', created.keys.publicKeys.signingKey), true);
});

test('admin keys and peer codes name a daemon by its ID', () => {
  const { id, peerID } = daemonKeys.publicKeys;
  const key = makeAdminPairingKey(id, secret);
  for (const text of [key, `aftertalk://admin/${key}?name=Pi`, `https://example.org/admin/#key=${key}`]) {
    const parsed = parseAdminPairingKey(text);
    assert.equal(parsed.daemonPeerID, peerID);
    assert.deepEqual(parsed.oneTimeSecret, secret);
  }
  assert.throws(() => parseAdminPairingKey(key.slice(0, -1) + (key.endsWith('q') ? 'p' : 'q')));
  assert.equal(resolvePeerID(peerCodeFor(peerID)), peerID);
  assert.equal(resolvePeerID(peerID.toUpperCase()), peerID);
  assert.equal(resolvePeerID('aft1qqqq'), null);
  assert.equal(resolvePeerID(''), null);
});

test('the handshake hashes the same bytes as the native build', () => {
  // `AdminHandshakeVectorTests` in `Tests/AfterTalkDaemonTests` has the same values.
  const transcriptHash = handshakeTranscriptHash(filled(3, 1), filled(4, 2));
  assert.equal(bytesToHex(transcriptHash), '828ed49193e64e895d9a7f3c242fd420d3e105ea56602e061c693edd643fe6e6');
  assert.equal(bytesToHex(pairingProof(secret, filled(32, 3), filled(32, 4), transcriptHash)), '89fe002406ae54fe0c7a5944eeb6996524bfb729e6e71de8b98a3781674c233a');
  assert.equal(bytesToHex(offerProof(secret, filled(32, 3), filled(32, 4), 'v=0')), '97f2147d5f4d8f5ba7074e0a487effc2ad10834fd6d3e7c65b394869934b3ce8');
  assert.equal(adminTopicTag('ab'.repeat(32)), 'c6fbfef32a221bd138dca757f7b8686ea5c27b66bacdfd8085dabbfd3a0e57fc');
});

test('sign-in proves both sides and encrypts everything after it', async () => {
  const { transport, daemon, signIn, toClient } = connect();
  assert.deepEqual(await signIn(), { hostName: 'Pi' });

  const proof = cborDecode(daemon.received[0]);
  assert.deepEqual(proof.client_keys, clientKeys.publicKeys.bundle);
  assert.deepEqual(proof.pairing_proof, pairingProof(
    secret, clientKeys.publicKeys.id, daemonKeys.publicKeys.id, daemon.transcriptHash,
  ));
  assert.equal(hybridVerify(
    proof.signature, concatBytes(daemon.transcriptHash, proof.pairing_proof),
    'aftertalk.admin-client.v2', clientKeys.publicKeys.signingKey,
  ), true);

  // The hello does not say who signs in, and the proof is not readable.
  const hello = cborDecode(daemon.sentBytes[0]);
  assert.deepEqual(Object.keys(hello).sort(), ['handshake_version', 'key_exchange']);
  assert.equal(equalBytes(daemon.sentBytes[1].slice(8, 40), daemon.received[0].slice(0, 32)), false);

  // A repeated record ends the connection.
  let closed = null;
  transport.adminChannel = { readyState: 'open', close: () => { closed = true; } };
  toClient(daemon.records[0]);
  await new Promise((resolve) => setTimeout(resolve, 20));
  assert.equal(closed, true);
  assert.throws(() => transport.sendFrame(filled(3, 1)));
});

test('nothing is sent to a host that is not the expected one', async () => {
  const cases = {
    'another host': { signer: strangerKeys },
    'a changed signature': { changeChallenge: (frame) => {
      const challenge = cborDecode(frame);
      challenge.signature[100] ^= 1;
      return cborEncode(challenge);
    } },
    'another key exchange': { changeChallenge: (frame) => {
      const challenge = cborDecode(frame);
      challenge.key_exchange[0] ^= 1;
      return cborEncode(challenge);
    } },
    'an older version': { changeChallenge: () => cborEncode({ handshake_version: 2 }) },
    'not CBOR': { changeChallenge: () => filled(9, 0xff) },
  };
  for (const [name, options] of Object.entries(cases)) {
    const { daemon, signIn } = connect(options);
    await assert.rejects(signIn(), /not match|does not support/, name);
    assert.equal(daemon.sentBytes.length, 1, name);
  }
});

test('a changed reply of the daemon fails the sign-in', async () => {
  const { signIn } = connect({ changeRecord: (record) => {
    const changed = record.slice();
    changed[changed.length - 1] ^= 1;
    return changed;
  } });
  await assert.rejects(signIn(), /tampered/);
  assert.throws(() => readHandshakeAck(cborEncode({ rejected: { _0: 'No access' } })), /No access/);
});

test('offers and answers open only for their recipient, from the right sender, in time', async () => {
  const offer = await sealAdminSignal({ kind: 'admin_offer', sdp: 'offer' }, clientKeys, daemonKeys.publicKeys);
  const opened = await openAdminSignal(offer.content, daemonKeys);
  assert.equal(opened.sdp, 'offer');
  assert.equal(opened.sender.peerID, client.peerID);
  assert.deepEqual(opened.hash, offer.hash);
  assert.equal(opened.inviteProof, null);
  assert.equal(await openAdminSignal(offer.content, strangerKeys), null);
  const pairing = await sealAdminSignal(
    { kind: 'admin_offer', sdp: 'offer', oneTimeSecret: secret }, clientKeys, daemonKeys.publicKeys,
  );
  assert.deepEqual(
    (await openAdminSignal(pairing.content, daemonKeys)).inviteProof,
    offerProof(secret, clientKeys.publicKeys.id, daemonKeys.publicKeys.id, 'offer'),
  );

  const answer = { kind: 'admin_answer', sdp: 'answer', offerHash: offer.hash };
  const genuine = await sealAdminSignal(answer, daemonKeys, clientKeys.publicKeys);
  assert.deepEqual((await openAdminSignal(genuine.content, clientKeys, daemonKeys.publicKeys)).offerHash, offer.hash);
  const forged = await sealAdminSignal(answer, strangerKeys, clientKeys.publicKeys);
  assert.equal(await openAdminSignal(forged.content, clientKeys, daemonKeys.publicKeys), null);
  const old = await sealAdminSignal({ ...answer, nowSeconds: Date.now() / 1000 - 400 }, daemonKeys, clientKeys.publicKeys);
  assert.equal(await openAdminSignal(old.content, clientKeys, daemonKeys.publicKeys), null);
});

test('everything that waits for the host ends with the connection', async () => {
  let closes = 0;
  const signedIn = async () => {
    const connection = connect();
    await connection.signIn();
    connection.transport.onClose = () => { closes++; };
    connection.transport.adminChannel = { readyState: 'open', close: () => {} };
    return connection;
  };
  const { transport } = await signedIn();
  const listing = transport.browseHostPath('/srv');
  const failed = assert.rejects(listing, /closed/);
  transport.close();
  transport.close();
  await failed;
  assert.equal(closes, 1);
  assert.equal(transport.isClosed, true);

  // A host that never answers does not keep the page waiting for ever.
  const silent = await signedIn();
  await assert.rejects(silent.transport.callControl({ getStatus: {} }, 20), /did not answer/);

  // The wait for the sign-in ends too.
  const { transport: waiting } = connect();
  const reply = assert.rejects(waiting._exchange(() => {}, 5000), /closed/);
  waiting.close();
  await reply;
});

test('the service buttons ask the daemon by name, and pass on its refusal', async () => {
  const transport = new BrowserAdminTransport();
  const requests = [];
  transport.callControl = async (request) => {
    requests.push(request);
    return request.stopService ? { error: { code: 'x', message: 'No such service.' } } : { value: { _0: {} } };
  };
  await transport.serviceAction('files', 'start');
  await transport.serviceAction('files', 'restart');
  await assert.rejects(transport.serviceAction('files', 'stop'), /No such service/);
  await assert.rejects(transport.serviceAction('files', 'erase'), /Unknown action/);
  assert.deepEqual(requests, [
    { startConfiguredService: { serviceID: 'files' } },
    { restartService: { serviceID: 'files' } },
    { stopService: { serviceID: 'files' } },
  ]);
});

test('the address of the page can hold an admin key or link, also a damaged one', () => {
  const key = makeAdminPairingKey(filled(32, 1), secret);
  const link = `aftertalk://admin/${key}?name=R%26D%20Pi`;
  assert.equal(adminKeyInHash(''), '');
  assert.equal(adminKeyInHash(`#key=${key}`), key);
  assert.equal(adminKeyInHash(`#key=${encodeURIComponent(link)}`), link);
  assert.equal(parseAdminPairingKey(adminKeyInHash(`#${link}`)).hostNameHint, 'R&D Pi');
  assert.throws(() => parseAdminPairingKey(adminKeyInHash('#aftertalk://admin/aftadmin1abc%zz')), /Invalid admin key/);
});
