// fs-access-bridge.test.mjs
// Unit tests for the Browser File System Access API directory bridge and
// RFC 1740 AppleDouble v2 (`._*`) resource fork + FinderInfo sidecar handling.
//
// Run with:
//   node --test scripts/wasm/demo/fs-access-bridge.test.mjs

import test from 'node:test';
import assert from 'node:assert/strict';
import {
  APPLEDOUBLE_MAGIC,
  APPLEDOUBLE_VERSION,
  FileSystemAccessBridge,
  FSAccessError,
  base64ToBytes,
  buildAppleDouble,
  createVirtualDirectoryHandle,
  isAppleDoubleName,
  isFileSystemAccessSupported,
  parseAppleDouble,
} from './fs-access-bridge.mjs';

const enc = new TextEncoder();
const dec = new TextDecoder();

function makeFinderInfo(fileType, creator, flags = 0) {
  const fi = new Uint8Array(32);
  fi.set(enc.encode(fileType).subarray(0, 4), 0);
  fi.set(enc.encode(creator).subarray(0, 4), 4);
  fi[8] = (flags >> 8) & 0xff;
  fi[9] = flags & 0xff;
  return fi;
}

test('feature detection reports showDirectoryPicker availability accurately', () => {
  assert.equal(isFileSystemAccessSupported(undefined), false);
  assert.equal(isFileSystemAccessSupported({}), false);
  assert.equal(isFileSystemAccessSupported({ showDirectoryPicker: () => {} }), true);

  const unsupportedBridge = new FileSystemAccessBridge({ windowObj: {} });
  assert.equal(unsupportedBridge.supported, false);

  const injectedBridge = new FileSystemAccessBridge({
    showDirectoryPicker: async () => createVirtualDirectoryHandle('Mock'),
    windowObj: {},
  });
  assert.equal(injectedBridge.supported, true);

  assert.equal(isAppleDoubleName('._Read Me.txt'), true);
  assert.equal(isAppleDoubleName('._'), false);
  assert.equal(isAppleDoubleName('Read Me.txt'), false);
});

test('AppleDouble v2 build & parse round-trips FinderInfo and resource fork', () => {
  const fi = makeFinderInfo('TEXT', 'ttxt', 0x0100);
  const rf = new Uint8Array([0x00, 0x00, 0x01, 0x00, 0xde, 0xad, 0xbe, 0xef]);

  const built = buildAppleDouble({ finderInfo: fi, resourceFork: rf });
  const dv = new DataView(built.buffer);
  assert.equal(dv.getUint32(0, false), APPLEDOUBLE_MAGIC);
  assert.equal(dv.getUint32(4, false), APPLEDOUBLE_VERSION);
  assert.equal(dv.getUint16(24, false), 2);
  // Ascending entry descriptor IDs: Resource Fork (2) before FinderInfo (9)
  assert.equal(dv.getUint32(26, false), 2);
  assert.equal(dv.getUint32(38, false), 9);

  const parsed = parseAppleDouble(built);
  assert.ok(parsed);
  assert.deepEqual(parsed.finderInfo, fi);
  assert.deepEqual(parsed.resourceFork, rf);

  // FinderInfo-only AppleDouble (1 entry)
  const fiOnly = buildAppleDouble({ finderInfo: fi, resourceFork: null });
  const parsedFIOnly = parseAppleDouble(fiOnly);
  assert.deepEqual(parsedFIOnly.finderInfo, fi);
  assert.equal(parsedFIOnly.resourceFork, null);

  // Reject invalid magic
  const bogus = new Uint8Array(64);
  assert.equal(parseAppleDouble(bogus), null);
});

test('pickSharedDirectory, listDir, and stat enumerate files and hide ._* sidecars', async () => {
  const fi = makeFinderInfo('TEXT', 'ttxt');
  const rsrc = enc.encode('RSRC-PAYLOAD-1234');
  const dirHandle = createVirtualDirectoryHandle('Mac Share', {
    'Read Me.txt': 'Hello from Chromium local folder!',
    '._Read Me.txt': buildAppleDouble({ finderInfo: fi, resourceFork: rsrc }),
    Photos: {
      'Quadra.pict': new Uint8Array([1, 2, 3, 4, 5]),
    },
  });

  let requestedMode = null;
  const bridge = new FileSystemAccessBridge({
    showDirectoryPicker: async (opts) => {
      requestedMode = opts?.mode;
      return dirHandle;
    },
    windowObj: {},
  });

  const picked = await bridge.pickSharedDirectory({ readOnly: false });
  assert.equal(requestedMode, 'readwrite');
  assert.equal(picked.name, 'Mac Share');
  assert.match(picked.handleId, /^fsa:\/\/1\/Mac Share$/);
  assert.equal(picked.readOnly, false);

  const rootEntries = await bridge.listDir(picked.handleId, '');
  assert.deepEqual(
    rootEntries.map((e) => e.name),
    ['Photos', 'Read Me.txt'],
    '._Read Me.txt sidecar must be hidden from directory listings',
  );

  const photos = rootEntries.find((e) => e.name === 'Photos');
  assert.equal(photos.isDirectory, true);
  assert.equal(photos.offspringCount, 1);

  const readMe = rootEntries.find((e) => e.name === 'Read Me.txt');
  assert.equal(readMe.isDirectory, false);
  assert.equal(readMe.size, 'Hello from Chromium local folder!'.length);
  assert.equal(readMe.resourceForkSize, rsrc.byteLength);
  assert.deepEqual(readMe.finderInfo, fi);

  const stRoot = await bridge.stat(picked.handleId, '');
  assert.equal(stRoot.isDirectory, true);
  assert.equal(stRoot.offspringCount, 2);

  const stNested = await bridge.stat(picked.handleId, 'Photos/Quadra.pict');
  assert.equal(stNested.isDirectory, false);
  assert.equal(stNested.size, 5);
  assert.equal(stNested.resourceForkSize, 0);
});

test('Hidden files are neither listed nor counted, and only .DS_Store goes with its folder', async () => {
  const bridge = new FileSystemAccessBridge({
    showDirectoryPicker: async () => createVirtualDirectoryHandle('Share', {
      '.env': 'x',
      '%2eNotes': 'a Mac calls this .Notes',
      Viewed: { '.DS_Store': 'x', '._gone': 'x' },
      Odd: { '.DS_Store': { 'notes.txt': 'x' } },
      Repo: { '.git': { HEAD: 'x' } },
    }),
    windowObj: {},
  });
  const { handleId } = await bridge.pickSharedDirectory({ readOnly: false });
  const entries = await bridge.listDir(handleId, '');
  assert.deepEqual(entries.map((e) => e.name).sort(), ['%2eNotes', 'Odd', 'Repo', 'Viewed']);
  assert.deepEqual(entries.filter((e) => e.isDirectory).map((e) => e.offspringCount), [0, 0, 0]);
  assert.equal((await bridge.stat(handleId, '')).offspringCount, 4);
  assert.equal((await bridge.stat(handleId, 'Repo')).offspringCount, 0);

  await bridge.deleteEntry(handleId, 'Viewed');
  for (const name of ['Repo', 'Odd']) {
    await assert.rejects(() => bridge.deleteEntry(handleId, name), (err) => err.code === 'DIR_NOT_EMPTY');
  }
});

test('pickSharedDirectory returns null cleanly on user AbortError', async () => {
  const bridge = new FileSystemAccessBridge({
    showDirectoryPicker: async () => {
      const err = new Error('The user aborted a request.');
      err.name = 'AbortError';
      throw err;
    },
    windowObj: {},
  });
  const res = await bridge.pickSharedDirectory({ readOnly: true });
  assert.equal(res, null);
});

test('readFile, writeFile, createFile, createDir, truncate, and gap zero-fill work end-to-end', async () => {
  const dirHandle = createVirtualDirectoryHandle('Work', {
    'notes.txt': 'Hello World',
  });
  const bridge = new FileSystemAccessBridge({ windowObj: {} });
  const { handleId } = bridge.registerDirectoryHandle(dirHandle);

  // Partial read + EOF read
  const chunk = await bridge.readFile(handleId, 'notes.txt', 6, 5);
  assert.equal(dec.decode(chunk.data), 'World');
  assert.equal(chunk.eof, true);

  const pastEof = await bridge.readFile(handleId, 'notes.txt', 100, 10);
  assert.equal(pastEof.data.byteLength, 0);
  assert.equal(pastEof.eof, true);

  // In-place overwrite without truncate
  const wr1 = await bridge.writeFile(handleId, 'notes.txt', 6, enc.encode('AFP!!'), false);
  assert.equal(wr1.newSize, 11);
  const full1 = await bridge.readFile(handleId, 'notes.txt', 0, 64);
  assert.equal(dec.decode(full1.data), 'Hello AFP!!');

  // Truncate shorter
  const wr2 = await bridge.writeFile(handleId, 'notes.txt', 5, new Uint8Array(0), true);
  assert.equal(wr2.newSize, 5);
  const full2 = await bridge.readFile(handleId, 'notes.txt', 0, 64);
  assert.equal(dec.decode(full2.data), 'Hello');

  // Create dir + nested file + sparse write past EOF
  await bridge.createDir(handleId, 'Docs');
  await bridge.createFile(handleId, 'Docs/report.bin');
  await bridge.writeFile(handleId, 'Docs/report.bin', 4, new Uint8Array([0xaa, 0xbb]), false);
  const sparse = await bridge.readFile(handleId, 'Docs/report.bin', 0, 16);
  assert.deepEqual(Array.from(sparse.data), [0, 0, 0, 0, 0xaa, 0xbb]);

  // Duplicate create rejected
  await assert.rejects(
    () => bridge.createFile(handleId, 'Docs/report.bin'),
    (err) => err instanceof FSAccessError && err.code === 'EXISTS',
  );
});

test('AppleDouble ._* resource fork and FinderInfo preserve each other across writes, renames, and deletes', async () => {
  const dirHandle = createVirtualDirectoryHandle('Classic', {});
  const bridge = new FileSystemAccessBridge({ windowObj: {} });
  const { handleId } = bridge.registerDirectoryHandle(dirHandle);

  await bridge.createFile(handleId, 'Scrapbook');
  await bridge.writeFile(handleId, 'Scrapbook', 0, enc.encode('data-fork'), true);

  // Set FinderInfo first, then write resource fork -> FinderInfo must be preserved!
  const fi = makeFinderInfo('APPL', 'AFTK', 0x4000);
  await bridge.setFinderInfo(handleId, 'Scrapbook', fi);
  await bridge.writeResourceFork(handleId, 'Scrapbook', 0, enc.encode('SND-RESOURCE'), true);

  // Update FinderInfo -> resource fork must be preserved!
  const fi2 = makeFinderInfo('sfil', 'movr', 0x0000);
  await bridge.setFinderInfo(handleId, 'Scrapbook', fi2);

  const st = await bridge.stat(handleId, 'Scrapbook');
  assert.deepEqual(st.finderInfo, fi2);
  assert.equal(st.resourceForkSize, 'SND-RESOURCE'.length);

  const rfRead = await bridge.readResourceFork(handleId, 'Scrapbook', 4, 8);
  assert.equal(dec.decode(rfRead.data), 'RESOURCE');
  assert.equal(rfRead.eof, true);

  // Verify the actual underlying AppleDouble file `._Scrapbook` exists on disk
  const rawSidecar = await (await dirHandle.getFileHandle('._Scrapbook')).getFile();
  const parsedSidecar = parseAppleDouble(new Uint8Array(await rawSidecar.arrayBuffer()));
  assert.deepEqual(parsedSidecar.finderInfo, fi2);
  assert.equal(dec.decode(parsedSidecar.resourceFork), 'SND-RESOURCE');

  // Rename file across directories -> AppleDouble sidecar must travel with it!
  await bridge.createDir(handleId, 'Archive');
  await bridge.renameEntry(handleId, 'Scrapbook', 'Archive/Chime');

  const rootAfterMove = await bridge.listDir(handleId, '');
  assert.deepEqual(rootAfterMove.map((e) => e.name), ['Archive']);
  // Old sidecar must be removed
  await assert.rejects(() => dirHandle.getFileHandle('._Scrapbook'));

  const movedStat = await bridge.stat(handleId, 'Archive/Chime');
  assert.deepEqual(movedStat.finderInfo, fi2);
  assert.equal(movedStat.resourceForkSize, 'SND-RESOURCE'.length);
  const movedData = await bridge.readFile(handleId, 'Archive/Chime', 0, 64);
  assert.equal(dec.decode(movedData.data), 'data-fork');

  // Non-empty directory delete must fail with DIR_NOT_EMPTY
  await assert.rejects(
    () => bridge.deleteEntry(handleId, 'Archive'),
    (err) => err instanceof FSAccessError && err.code === 'DIR_NOT_EMPTY',
  );

  // Delete moved file -> also cleans up `._Chime`, allowing directory delete to succeed!
  await bridge.deleteEntry(handleId, 'Archive/Chime');
  const archiveDir = await dirHandle.getDirectoryHandle('Archive');
  await assert.rejects(() => archiveDir.getFileHandle('._Chime'));
  await bridge.deleteEntry(handleId, 'Archive');
  assert.deepEqual(await bridge.listDir(handleId, ''), []);
});

test('a case-only rename keeps the file and its resource fork, also when writing the new name fails', async () => {
  const dirHandle = createVirtualDirectoryHandle('Case', { Readme: 'precious' });
  const bridge = new FileSystemAccessBridge({ windowObj: {} });
  const { handleId } = bridge.registerDirectoryHandle(dirHandle);
  await bridge.writeResourceFork(handleId, 'Readme', 0, enc.encode('RSRC'), true);

  await bridge.renameEntry(handleId, 'Readme', 'README');
  assert.deepEqual((await bridge.listDir(handleId, '')).map((e) => e.name), ['README']);
  assert.equal((await bridge.stat(handleId, 'README')).resourceForkSize, 4);

  // The disk fills up (or the permission is revoked) before the new name exists.
  const getFileHandle = dirHandle.getFileHandle.bind(dirHandle);
  dirHandle.getFileHandle = async (name, options) => {
    if (name === 'ReadMe' && options?.create) throw new DOMException('full', 'QuotaExceededError');
    return getFileHandle(name, options);
  };
  await assert.rejects(() => bridge.renameEntry(handleId, 'README', 'ReadMe'));
  const contents = [];
  for await (const [name, handle] of dirHandle.entries()) {
    if (!name.startsWith('._')) contents.push(await (await handle.getFile()).text());
  }
  assert.ok(contents.includes('precious'), 'the data must still be on disk');
});

test('a case-only rename never replaces another file or folder that has the new name', async () => {
  const bridge = new FileSystemAccessBridge({ windowObj: {} });
  const { handleId } = bridge.registerDirectoryHandle(createVirtualDirectoryHandle('CaseSensitive', {
    README: 'upper', readme: 'lower', Docs: { a: '1' }, docs: { b: '2' },
  }));
  for (const [from, to] of [['README', 'readme'], ['Docs', 'docs']]) {
    await assert.rejects(() => bridge.renameEntry(handleId, from, to), (err) => err.code === 'EXISTS');
  }
  assert.deepEqual((await bridge.listDir(handleId, '')).map((e) => e.name).sort(), ['Docs', 'README', 'docs', 'readme']);
});

test('read-only directory handle blocks all mutations while permitting reads', async () => {
  const dirHandle = createVirtualDirectoryHandle('ReadOnly', {
    'Info.txt': 'immutable',
  });
  const bridge = new FileSystemAccessBridge({ windowObj: {} });
  const { handleId } = bridge.registerDirectoryHandle(dirHandle, { readOnly: true });

  const read = await bridge.readFile(handleId, 'Info.txt', 0, 32);
  assert.equal(dec.decode(read.data), 'immutable');

  for (const fn of [
    () => bridge.writeFile(handleId, 'Info.txt', 0, enc.encode('x'), false),
    () => bridge.createFile(handleId, 'New.txt'),
    () => bridge.createDir(handleId, 'Sub'),
    () => bridge.deleteEntry(handleId, 'Info.txt'),
    () => bridge.renameEntry(handleId, 'Info.txt', 'Other.txt'),
    () => bridge.setFinderInfo(handleId, 'Info.txt', makeFinderInfo('TEXT', 'ttxt')),
    () => bridge.writeResourceFork(handleId, 'Info.txt', 0, enc.encode('rf'), true),
  ]) {
    await assert.rejects(fn, (err) => err instanceof FSAccessError && err.code === 'READ_ONLY');
  }
});

test('dispatchWasmRequest routes all operations cleanly with binary payloads', async () => {
  const dirHandle = createVirtualDirectoryHandle('RPC', {
    'hello.txt': 'abc',
  });
  const bridge = new FileSystemAccessBridge({
    showDirectoryPicker: async () => dirHandle,
    windowObj: {},
  });

  const picked = await bridge.dispatchWasmRequest('pickDirectory', { readOnly: false });
  assert.equal(picked.json.cancelled, false);
  const handleId = picked.json.handleId;

  const fi = makeFinderInfo('TEXT', 'ttxt');
  await bridge.dispatchWasmRequest('setFinderInfo', { handleId, relPath: 'hello.txt' }, fi);
  await bridge.dispatchWasmRequest(
    'writeResourceFork',
    { handleId, relPath: 'hello.txt', offset: 0, truncate: true },
    enc.encode('RSRC'),
  );

  const listRes = await bridge.dispatchWasmRequest('listDir', { handleId, relPath: '' });
  assert.equal(listRes.json.entries.length, 1);
  assert.deepEqual(base64ToBytes(listRes.json.entries[0].finderInfo), fi);
  assert.equal(listRes.json.entries[0].resourceForkSize, 4);

  const readRes = await bridge.dispatchWasmRequest('readFile', { handleId, relPath: 'hello.txt', offset: 0, length: 16 });
  assert.equal(dec.decode(readRes.payload), 'abc');
});

test('one file that is gone or locked does not hide the rest of its folder', async () => {
  const dirHandle = createVirtualDirectoryHandle('Share', { gone: 'a', locked: 'bb', fine: 'ccc' });
  const fail = { gone: 'NotFoundError', locked: 'NotReadableError' };
  const entries = dirHandle.entries.bind(dirHandle);
  dirHandle.entries = async function* () {
    for await (const [name, handle] of entries()) {
      if (fail[name]) handle.getFile = async () => { throw new DOMException('no', fail[name]); };
      yield [name, handle];
    }
  };
  const bridge = new FileSystemAccessBridge({ windowObj: {} });
  const { handleId } = bridge.registerDirectoryHandle(dirHandle);
  assert.deepEqual((await bridge.listDir(handleId)).map((e) => [e.name, e.size]), [['fine', 3], ['locked', 0]]);
});
