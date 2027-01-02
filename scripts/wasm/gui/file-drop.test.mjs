import test from 'node:test';
import assert from 'node:assert/strict';

import { describeSkippedFiles, readFiles } from './file-drop.js';
import { WasmMemoryFullError, createWasmWriter } from './wasm-memory.js';

const folder = { name: 'Games', arrayBuffer: async () => { throw new DOMException('', 'NotFoundError'); } };

test('a folder and a file that is too large are named, and the files beside them still arrive', async () => {
  const arrived = [];
  const skipped = await readFiles(
    [new File(['a'], 'one.txt'), folder, new File(['abcdef'], 'CD.iso'), new File(['bc'], 'two.txt')],
    (name, bytes) => {
      if (bytes.byteLength > 5) throw new WasmMemoryFullError(bytes.byteLength);
      arrived.push([name, bytes.byteLength]);
    },
  );
  assert.deepEqual(arrived, [['one.txt', 1], ['two.txt', 2]]);
  assert.deepEqual(skipped, [{ name: 'Games', isTooLarge: false }, { name: 'CD.iso', isTooLarge: true }]);

  const dropped = describeSkippedFiles(skipped, { wereDropped: true });
  assert.match(dropped.title, /^2 items/);
  assert.match(dropped.body, /Games.*folder.*memory of this page: CD\.iso/);
  assert.match(describeSkippedFiles(skipped.slice(0, 1), { wereDropped: true }).title, /Games/);
  assert.doesNotMatch(describeSkippedFiles(skipped.slice(0, 1), { wereDropped: false }).body, /folder/);
});

test('files that are read slowly still arrive together', async () => {
  const slow = (name, ms) => ({
    name, arrayBuffer: () => new Promise((resolve) => setTimeout(resolve, ms, new ArrayBuffer(1))),
  });
  let frame = 0;
  const frames = setInterval(() => frame++, 1);
  const arrivedIn = [];
  await readFiles([slow('a', 20), slow('b', 20), slow('c', 20)], () => arrivedIn.push(frame));
  clearInterval(frames);
  assert.equal(arrivedIn.length, 3);
  assert.equal(new Set(arrivedIn).size, 1);
});

/** The memory functions of the app, with room for `room` bytes at a time. */
function fakeApp(room) {
  const memory = new WebAssembly.Memory({ initial: 1 });
  const sizes = new Map();
  let next = 16;
  return {
    memory,
    sizes,
    wasi_gui_alloc(size) {
      if (Array.from(sizes.values()).reduce((a, b) => a + b, size) > room) return 0;
      const ptr = next;
      next += size;
      sizes.set(ptr, size);
      return ptr;
    },
    wasi_gui_free: (ptr) => sizes.delete(ptr),
  };
}

test('bytes that do not fit are never written, and nothing stays allocated', () => {
  const app = fakeApp(100);
  const { withWasmBytes, withWasmFile } = createWasmWriter(() => app);
  const read = (ptr, length) => Array.from(new Uint8Array(app.memory.buffer, ptr, length));
  assert.deepEqual(withWasmBytes(Uint8Array.of(1, 2, 3), read), [1, 2, 3]);
  assert.deepEqual(withWasmFile(Uint8Array.of(4, 5), read), [4, 5]);

  const mustNotRun = () => assert.fail('there is no room');
  assert.throws(() => withWasmBytes(new Uint8Array(101).fill(9), mustNotRun), WasmMemoryFullError);
  // It fits once, but not together with the app's own copy.
  assert.throws(() => withWasmFile(new Uint8Array(60), mustNotRun), WasmMemoryFullError);
  // As a 32-bit number, this size would be negative.
  assert.throws(() => withWasmBytes({ byteLength: 2 ** 31 }, mustNotRun), WasmMemoryFullError);
  assert.deepEqual(Array.from(new Uint8Array(app.memory.buffer, 0, 16)), new Array(16).fill(0));
  assert.equal(app.sizes.size, 0);
});
