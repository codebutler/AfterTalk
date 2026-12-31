// admin-signin.test.mjs
// Unit tests for the browser side of the admin sign-in (`../admin/admin-*.mjs`).
//
// Run with:
//   node --test scripts/wasm/demo/admin-signin.test.mjs

import test from 'node:test';
import assert from 'node:assert/strict';
import { loadOrCreateBrowserIdentity, signEd25519 } from '../admin/admin-crypto.mjs';
import { DEFAULT_NOSTR_RELAYS, configuredNostrRelays } from '../admin/admin-webrtc.mjs';

/** The part of IndexedDB that `admin-crypto.mjs` uses. Stores values by structured clone. */
function createFakeIndexedDB() {
  const stores = new Map();
  const request = (result) => {
    const req = { result };
    queueMicrotask(() => { req.onupgradeneeded?.(); req.onsuccess?.(); });
    return req;
  };
  const db = {
    objectStoreNames: { contains: (name) => stores.has(name) },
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

test('the admin key cannot be exported and still signs after it was stored', async (t) => {
  t.after(() => { delete globalThis.indexedDB; });
  globalThis.indexedDB = createFakeIndexedDB();
  const created = await loadOrCreateBrowserIdentity();
  assert.equal(created.algorithm, 'Ed25519');
  const stored = await loadOrCreateBrowserIdentity();
  assert.equal(stored.peerID, created.peerID);
  for (const { privateKey } of [created, stored]) {
    assert.equal(privateKey.extractable, false);
    await assert.rejects(crypto.subtle.exportKey('pkcs8', privateKey));
  }
  const message = new TextEncoder().encode('challenge');
  const signature = await signEd25519(stored, message);
  const publicKey = await crypto.subtle.importKey('raw', stored.publicKeyBytes, 'Ed25519', true, ['verify']);
  assert.equal(await crypto.subtle.verify('Ed25519', publicKey, signature, message), true);
});
