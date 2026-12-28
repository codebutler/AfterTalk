// p2p-crypto.test.mjs
// Unit tests for deterministic browser P2P display name derivation and
// cross-language parity with `Sources/AppleTalkP2P/P2PIdentity.swift`.
//
// Run with:
//   node --test scripts/wasm/demo/p2p-crypto.test.mjs

import test from 'node:test';
import assert from 'node:assert/strict';
import {
  BROWSER_DISPLAY_ADJECTIVES,
  BROWSER_DISPLAY_NOUNS,
  defaultBrowserDisplayName,
  deriveNodeIdentity,
} from './p2p-crypto.mjs';
import { BrowserP2PBridge } from './p2p-bridge.mjs';
import { L2EthernetSwitch } from './l2-switch.mjs';

const HANDLE_PATTERN = /^[A-Za-z0-9]+ [A-Za-z0-9]+ [0-9A-F]{4}$/;

test('defaultBrowserDisplayName matches Swift golden vectors byte-for-byte', () => {
  // Exact vectors verified simultaneously in `Tests/AppleTalkP2PTests/AppleTalkP2PTests.swift`.
  assert.equal(defaultBrowserDisplayName('A7F2-91C4'), 'Ruby PowerMac A7F2');
  assert.equal(defaultBrowserDisplayName('a7f2-91c4'), 'Ruby PowerMac A7F2');
  assert.equal(defaultBrowserDisplayName('a7f291c4'), 'Ruby PowerMac A7F2');
  assert.equal(defaultBrowserDisplayName('0000-0000'), 'Amber Quadra 0000');
  assert.equal(defaultBrowserDisplayName('FFFF-FFFF'), 'Violet Timbuktu FFFF');
  assert.equal(defaultBrowserDisplayName('1234-5678'), 'Sage Clarus 1234');

  // Golden NodeIdentity seed (0x07 * 32 -> fingerprint "FE81-2C12")
  const golden = deriveNodeIdentity(new Uint8Array(32).fill(0x07));
  assert.equal(golden.fingerprint, 'FE81-2C12');
  assert.equal(defaultBrowserDisplayName(golden.fingerprint), 'Aqua MacTV FE81');
});

test('all 64x64 combinations satisfy format, no parentheses, uniqueness, and <= 31 ASCII bytes', () => {
  assert.equal(BROWSER_DISPLAY_ADJECTIVES.length, 64);
  assert.equal(BROWSER_DISPLAY_NOUNS.length, 64);
  assert.equal(new Set(BROWSER_DISPLAY_ADJECTIVES).size, 64);
  assert.equal(new Set(BROWSER_DISPLAY_NOUNS).size, 64);

  const encoder = new TextEncoder();
  let maxBytes = 0;

  for (let a = 0; a < 64; a++) {
    for (let n = 0; n < 64; n++) {
      // Encode exact (a, n) indices into upper and lower 16 bits of the fingerprint.
      const hiHex = a.toString(16).toUpperCase().padStart(4, '0');
      const loHex = n.toString(16).toUpperCase().padStart(4, '0');
      const name = defaultBrowserDisplayName(`${hiHex}-${loHex}`);

      assert.equal(name, `${BROWSER_DISPLAY_ADJECTIVES[a]} ${BROWSER_DISPLAY_NOUNS[n]} ${hiHex}`);
      assert.ok(!name.includes('(') && !name.includes(')'), `Must not contain parentheses: ${name}`);
      assert.match(name, HANDLE_PATTERN, `Must match strict ASCII handle format: ${name}`);

      const byteLen = encoder.encode(name).byteLength;
      assert.ok(byteLen <= 31, `Display name "${name}" exceeds 31 ASCII bytes (${byteLen})`);
      if (byteLen > maxBytes) maxBytes = byteLen;
    }
  }

  assert.ok(maxBytes <= 31, `Maximum generated handle length (${maxBytes}) must be <= 31`);
});

test('distinct identities produce distinct deterministic handles and BrowserP2PBridge defaults to them', () => {
  const names = new Set();
  for (let i = 1; i <= 16; i++) {
    const id = deriveNodeIdentity(new Uint8Array(32).fill(i));
    const name = defaultBrowserDisplayName(id.fingerprint);
    assert.match(name, HANDLE_PATTERN);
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
  assert.equal(bridge.displayName, 'Aqua MacTV FE81');
});
