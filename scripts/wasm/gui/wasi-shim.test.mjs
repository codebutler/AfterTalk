// Unit tests for the browser's WASI file system. Run with: node --test scripts/wasm/gui/wasi-shim.test.mjs

import test from 'node:test';
import assert from 'node:assert/strict';
import { createWasiShim } from './wasi-shim.js';

const HEADER = 24; // __wasi_dirent_t: d_next, d_ino, d_namlen, d_type

/** Reads a folder like `readdir()` of wasi-libc (cloudlibc/src/libc/dirent/readdir.c). */
function readFolder(wasi, path, firstSize = 4096) {
  const memory = new WebAssembly.Memory({ initial: 64 });
  // What an earlier use of the memory left behind must not show up as an entry.
  new Uint8Array(memory.buffer).fill(0x61);
  wasi.setMemory(memory);
  const name = new TextEncoder().encode(path);
  new Uint8Array(memory.buffer).set(name, 64);
  const view = new DataView(memory.buffer);
  assert.equal(wasi.imports.path_open(3, 0, 64, name.length, 2, 0n, 0n, 0, 0), 0);
  const fd = view.getUint32(0, true);

  const buffer = 4096;
  let size = firstSize;
  let cookie = 0n;
  let used = size;
  let done = size;
  const names = [];
  const refill = () => {
    assert.equal(wasi.imports.fd_readdir(fd, buffer, size, cookie, 8), 0);
    used = view.getUint32(8, true);
    done = 0;
  };
  for (;;) {
    const left = used - done;
    if (left < HEADER) {
      if (used < size) return names;
      refill();
      continue;
    }
    const length = view.getUint32(buffer + done + 16, true);
    assert.ok(length < 1024, `a name of ${length} bytes`);
    if (left < HEADER + length) {
      while (size < HEADER + length) size *= 2;
      refill();
      continue;
    }
    names.push(new TextDecoder().decode(new Uint8Array(memory.buffer, buffer + done + HEADER, length)));
    cookie = view.getBigUint64(buffer + done, true);
    done += HEADER + length;
  }
}

test('a folder with many files is listed completely, wherever the buffer ends', () => {
  const wasi = createWasiShim();
  const expected = [];
  for (let i = 0; i < 400; i++) {
    const name = `File ${i} ${'x'.repeat((i * 7) % 20)}é`;
    expected.push(name);
    wasi.writeFile(`/home/aftertalk/Shared/${name}`, new Uint8Array(0));
  }
  for (const size of [32, 100, 1000, 4096, 4097, 4111]) {
    assert.deepEqual(readFolder(wasi, '/home/aftertalk/Shared', size), expected, `buffer of ${size} bytes`);
  }
});
