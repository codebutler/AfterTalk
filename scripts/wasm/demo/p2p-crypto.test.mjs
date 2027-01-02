// p2p-crypto.test.mjs
// Unit tests for deterministic browser P2P display name derivation and
// cross-language parity with `Sources/AppleTalkP2P/P2PIdentity.swift`.
//
// Run with:
//   node --test scripts/wasm/demo/p2p-crypto.test.mjs

import test from 'node:test';
import assert from 'node:assert/strict';
import {
  createDirectoryCard,
  defaultBrowserDisplayName,
  deriveNodeIdentity,
  openDirectoryCard,
} from './p2p-crypto.mjs';
import { BrowserP2PBridge } from './p2p-bridge.mjs';
import { L2EthernetSwitch } from './l2-switch.mjs';

const HANDLE_PATTERN = /^AfterTalk-[0-9A-F]{4}$/;

test('defaultBrowserDisplayName matches Swift golden vectors byte-for-byte', () => {
  // Exact vectors verified simultaneously in `Tests/AppleTalkP2PTests/AppleTalkP2PTests.swift`.
  assert.equal(defaultBrowserDisplayName('A7F2-91C4'), 'AfterTalk-A7F2');
  assert.equal(defaultBrowserDisplayName('a7f2-91c4'), 'AfterTalk-A7F2');
  assert.equal(defaultBrowserDisplayName('a7f291c4'), 'AfterTalk-A7F2');
  assert.equal(defaultBrowserDisplayName('0000-0000'), 'AfterTalk-0000');
  assert.equal(defaultBrowserDisplayName('FFFF-FFFF'), 'AfterTalk-FFFF');
  assert.equal(defaultBrowserDisplayName('1234-5678'), 'AfterTalk-1234');

  // Short, empty, nullish, and non-hex inputs strip non-hex chars and right-pad with '0'.
  assert.equal(defaultBrowserDisplayName(''), 'AfterTalk-0000');
  assert.equal(defaultBrowserDisplayName(null), 'AfterTalk-0000');
  assert.equal(defaultBrowserDisplayName(undefined), 'AfterTalk-0000');
  assert.equal(defaultBrowserDisplayName('ab'), 'AfterTalk-AB00');
  assert.equal(defaultBrowserDisplayName('---z!g1c'), 'AfterTalk-1C00');
  assert.equal(defaultBrowserDisplayName('xyz'), 'AfterTalk-0000');

  // Golden NodeIdentity seed (0x07 * 32 -> fingerprint "BBE8-1F10")
  const golden = deriveNodeIdentity(new Uint8Array(32).fill(0x07));
  assert.equal(golden.fingerprint, 'BBE8-1F10');
  assert.equal(defaultBrowserDisplayName(golden.fingerprint), 'AfterTalk-BBE8');
});

test('generated AfterTalk-<4HEX> handles satisfy format, length, and ASCII bounds', () => {
  const encoder = new TextEncoder();
  const samples = ['0000-0000', '000F-1234', 'A7F2-91C4', 'DEAD-BEEF', 'FFFF-FFFF'];
  for (const fp of samples) {
    const name = defaultBrowserDisplayName(fp);
    assert.match(name, HANDLE_PATTERN, `Must match AfterTalk-<4HEX>: ${name}`);
    assert.ok(!name.includes('(') && !name.includes(')'), `Must not contain parentheses: ${name}`);
    const byteLen = encoder.encode(name).byteLength;
    assert.equal(byteLen, 14, `Display name "${name}" must be exactly 14 ASCII bytes`);
    assert.ok(byteLen <= 31, `Display name "${name}" exceeds 31 ASCII bytes (${byteLen})`);
  }
});

test('distinct identities produce distinct deterministic handles and BrowserP2PBridge defaults to them', () => {
  const names = new Set();
  for (let i = 1; i <= 16; i++) {
    const id = deriveNodeIdentity(new Uint8Array(32).fill(i));
    const name = defaultBrowserDisplayName(id.fingerprint);
    assert.match(name, HANDLE_PATTERN);
    assert.equal(name.length, 14);
    assert.ok(!name.includes('(') && !name.includes(')'));
    assert.notEqual(name, 'AfterTalk Browser');
    names.add(name);
  }
  assert.equal(names.size, 16, '16 distinct identities should produce 16 distinct default display names');

  // BrowserP2PBridge without explicit displayName uses the deterministic identity handle.
  const id = deriveNodeIdentity(new Uint8Array(32).fill(0x07));
  const bridge = new BrowserP2PBridge({
    ethSwitch: new L2EthernetSwitch(),
    identity: id,
    BroadcastChannelImpl: null,
    nostrDisabled: true,
  });
  assert.equal(bridge.displayName, defaultBrowserDisplayName(id.fingerprint));
  assert.equal(bridge.displayName, 'AfterTalk-BBE8');
});

test('a card with an impossible version is refused, and long texts are cut', async () => {
  const identity = deriveNodeIdentity(new Uint8Array(32).fill(9));
  const card = async (fields) => openDirectoryCard(await createDirectoryCard({ identity, displayName: 'x', powDifficulty: 0, ...fields }));
  for (const version of [65536, 2 ** 31, 2 ** 40]) assert.equal(await card({ version }), null);
  assert.equal((await card({ version: 65535 })).card.version, 65535);
  const long = (await card({ displayName: 'n'.repeat(5000), zoneName: 'z'.repeat(5000), note: 'o'.repeat(5000) })).card;
  assert.deepEqual([long.displayName.length, long.zoneName.length, long.note.length], [48, 32, 96]);
});

test('synchronous Lobby keys interoperate with the existing hybrid message implementation', async () => {
  const { deriveNodeSecret, lobbyCrypto, nodeKeysFromSeed, openSealedFrame, sealFrame, hybridVerify } =
    await import('./crypto/hybrid.mjs');
  const seed = new Uint8Array(32).fill(31);
  const lobby = lobbyCrypto(seed);
  const native = nodeKeysFromSeed(deriveNodeSecret(seed, 'lobby'));
  const bytes = new TextEncoder().encode('Hello');
  assert.deepEqual(lobby(0), native.publicKeys.bundle);
  assert.deepEqual(lobby(2, null, lobby(0)), native.publicKeys.id);
  const signature = lobby(3, bytes);
  assert.ok(hybridVerify(signature, bytes, 'aftertalk.lobby.v1', native.publicKeys.signingKey));
  assert.equal(lobby(4, bytes, lobby(0), signature)[0], 1);
  const label = 'aftertalk.lobby-sealed.v1';
  const sealed = await sealFrame(bytes, label, native.publicKeys);
  assert.deepEqual(lobby(6, sealed), bytes);
  assert.deepEqual(await openSealedFrame(lobby(5, bytes, lobby(0)), label, native), bytes);
  sealed[sealed.length - 1] ^= 1;
  assert.throws(() => lobby(6, sealed));
});
