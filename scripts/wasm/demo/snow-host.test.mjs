// snow-host.test.mjs
// Unit tests for the Snow (System 6.0.8) host's inbound Ethernet handling.
//
// Run with:
//   node --test scripts/wasm/demo/snow-host.test.mjs

import test from 'node:test';
import assert from 'node:assert/strict';
import { widenZoneMulticast } from './snow-host.mjs';

function makeFrame(dst) {
  const f = Uint8Array.from({ length: 60 }, (_, i) => i);
  f.set(dst, 0);
  return f;
}

test('zone multicasts are widened to the cable-wide AppleTalk broadcast', () => {
  for (const hash of [0x00, 0x42, 0xfc]) {
    const frame = makeFrame([0x09, 0x00, 0x07, 0x00, 0x00, hash]);
    const original = frame.slice();
    const out = widenZoneMulticast(frame);
    assert.deepEqual([...out.subarray(0, 6)], [0x09, 0x00, 0x07, 0xff, 0xff, 0xff]);
    assert.deepEqual(out.subarray(6), original.subarray(6));
    assert.deepEqual(frame, original, 'input frame must not be modified');
  }
});

test('all other frames pass through untouched', () => {
  for (const dst of [
    [0x09, 0x00, 0x07, 0xff, 0xff, 0xff], // cable-wide AppleTalk broadcast
    [0x09, 0x00, 0x07, 0x00, 0x00, 0xfd], // outside the zone multicast range
    [0xff, 0xff, 0xff, 0xff, 0xff, 0xff], // Ethernet broadcast
    [0x01, 0x00, 0x5e, 0x00, 0x00, 0xfb], // IP multicast
    [0x00, 0x80, 0x19, 0x2c, 0x00, 0x44], // unicast to the DaynaPORT
  ]) {
    const frame = makeFrame(dst);
    assert.equal(widenZoneMulticast(frame), frame);
  }
  const runt = new Uint8Array([0x09, 0x00, 0x07, 0x00, 0x00, 0x42]);
  assert.equal(widenZoneMulticast(runt), runt);
});
