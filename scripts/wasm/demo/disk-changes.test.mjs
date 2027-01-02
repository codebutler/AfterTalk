// disk-changes.test.mjs
// Node unit tests for the programs that are added to the demo Macs' disks.
//
// Run with:
//   node --test scripts/wasm/demo/disk-changes.test.mjs

import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { gzipSync } from 'node:zlib';
import { applyDiskChanges, fetchDiskChanges } from './machines/disk-changes.mjs';

const plainDisk = () => Uint8Array.from({ length: 64 }, (_, i) => i);

function changesFor(disk) {
  const ranges = [[8, 4], [60, 4]];
  const before = createHash('sha256');
  for (const [offset, length] of ranges) before.update(disk.subarray(offset, offset + length));
  const header = JSON.stringify({ diskBytes: disk.byteLength, before: before.digest('hex'), ranges });
  return Buffer.concat([Buffer.from(`${header}\n`), Buffer.from([10, 10, 10, 10, 200, 201, 202, 203])]);
}

test('the changes of a downloaded file end up in the disk, and nowhere else', async (t) => {
  t.mock.method(globalThis, 'fetch', async () => new Response(gzipSync(changesFor(plainDisk()))));
  const disk = plainDisk();
  assert.equal(await applyDiskChanges(disk, await fetchDiskChanges('./disk-changes/x.gz')), true);
  const expected = plainDisk();
  expected.set([10, 10, 10, 10], 8);
  expected.set([200, 201, 202, 203], 60);
  assert.deepEqual(disk, expected);
});

test('another disk stays as it is', async (t) => {
  t.mock.method(console, 'warn', () => {});
  const changes = changesFor(plainDisk());
  const edited = plainDisk();
  edited[9] = 0;
  const longer = new Uint8Array(65);
  longer.set(plainDisk());
  for (const disk of [edited, longer]) {
    const copy = disk.slice();
    assert.equal(await applyDiskChanges(disk, changes), false);
    assert.deepEqual(disk, copy);
  }
  const disk = plainDisk();
  assert.equal(await applyDiskChanges(disk, changes.subarray(0, -1)), false);
  assert.deepEqual(disk, plainDisk());
});

test('a Mac starts with its plain disk when there is no file for it', async (t) => {
  t.mock.method(console, 'warn', () => {});
  t.mock.method(globalThis, 'fetch', async () => new Response('', { status: 404 }));
  assert.equal(await fetchDiskChanges(undefined), null);
  assert.equal(await fetchDiskChanges('./disk-changes/x.gz'), null);
  assert.equal(await applyDiskChanges(plainDisk(), null), false);
});
