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

test('a rename never destroys or merges a folder with something in it', () => {
  const wasi = createWasiShim();
  const memory = new WebAssembly.Memory({ initial: 1 });
  wasi.setMemory(memory);
  /** Renames like the app and like the Terminal. Both must refuse the same. */
  const rename = (from, to) => {
    const names = [from, to].map((path) => new TextEncoder().encode(path));
    new Uint8Array(memory.buffer).set(names[0], 64);
    new Uint8Array(memory.buffer).set(names[1], 512);
    const errno = wasi.imports.path_rename(3, 64, names[0].length, 3, 512, names[1].length);
    if (errno !== 0) assert.throws(() => wasi.rename(from, to));
    return errno;
  };
  const text = (path) => new TextDecoder().decode(wasi.readFile(path));
  wasi.mkdir('/home/full');
  wasi.mkdir('/home/other');
  wasi.mkdir('/home/empty');
  wasi.writeFile('/home/full/note', new TextEncoder().encode('full'));
  wasi.writeFile('/home/other/note', new TextEncoder().encode('other'));
  wasi.writeFile('/home/file', new TextEncoder().encode('file'));
  wasi.writeFile('/home/file2', new TextEncoder().encode('file2'));

  const [EINVAL, EISDIR, ENOTDIR, ENOTEMPTY] = [28, 31, 54, 55];
  assert.equal(rename('/home/file', '/home/full'), EISDIR);
  assert.equal(rename('/home/other', '/home/full'), ENOTEMPTY);
  assert.equal(rename('/home/full', '/home/file'), ENOTDIR);
  assert.equal(rename('/home/full', '/home/full/inside'), EINVAL);
  assert.deepEqual([text('/home/full/note'), text('/home/other/note'), text('/home/file')], ['full', 'other', 'file']);

  assert.equal(rename('/home/file2', '/home/file'), 0);
  assert.equal(text('/home/file'), 'file2');
  assert.equal(rename('/home/full', '/home/empty'), 0);
  assert.equal(text('/home/empty/note'), 'full');
});
