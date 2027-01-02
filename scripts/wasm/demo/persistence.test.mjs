// persistence.test.mjs
// Node unit tests for `DemoPersistenceStore` + `wasi-shim.js` VFS hydration,
// dirty-tracked debounced/explicit flush, `/tmp` exclusion, rename/delete sync,
// metadata (PRAM/Wisp/P2P), profile-scoped storage, and clean reset.
//
// Run with:
//   node --test scripts/wasm/demo/persistence.test.mjs

import test from 'node:test';
import assert from 'node:assert/strict';
import { createWasiShim } from '../gui/wasi-shim.js';
import { resolveProfileConfig } from './profile-lock.mjs';
import {
  DemoPersistenceStore,
  createMemoryPersistenceBackend,
  shouldPersistPath,
} from './persistence.mjs';

function createMockLocalStorage() {
  const map = new Map();
  return {
    get length() {
      return map.size;
    },
    key(i) {
      return Array.from(map.keys())[i] ?? null;
    },
    getItem(k) {
      return map.has(k) ? map.get(k) : null;
    },
    setItem(k, v) {
      map.set(k, String(v));
    },
    removeItem(k) {
      map.delete(k);
    },
    _keys() {
      return Array.from(map.keys()).sort();
    },
  };
}

test('shouldPersistPath excludes /tmp, /dev, and / while persisting all app state dirs', () => {
  assert.equal(shouldPersistPath('/'), false);
  assert.equal(shouldPersistPath('/tmp'), false);
  assert.equal(shouldPersistPath('/tmp/disk.dsk'), false);
  assert.equal(shouldPersistPath('/dev/stdout'), false);

  assert.equal(shouldPersistPath('/home/aftertalk/.config/aftertalk/p2p_identity_wasi.json'), true);
  assert.equal(shouldPersistPath('/home/aftertalk/.config/aftertalk/p2p_trust.json'), true);
  assert.equal(shouldPersistPath('/home/aftertalk/.config/aftertalk/user_defaults_wasi.plist'), true);
  assert.equal(shouldPersistPath('/home/aftertalk/Shared/Read Me First'), true);
  assert.equal(shouldPersistPath('/home/aftertalk/.local/share/AfterTalkGUI/servers.json'), true);
});

test('WASI VFS mutations persist across flush and hydrate cleanly into a fresh shim (excluding /tmp)', async () => {
  const backend = createMemoryPersistenceBackend();
  const storage = createMockLocalStorage();
  const profileConfig = resolveProfileConfig('');

  // Session 1: write persistent files & a transient /tmp file
  const store1 = new DemoPersistenceStore({ profileConfig, backend, storage, debounceMs: 5000 });
  const wasi1 = createWasiShim();
  await store1.hydrateVfs(wasi1);
  wasi1.setMutationObserver((ev) => store1.recordVfsMutation(ev));

  const enc = new TextEncoder();
  const dec = new TextDecoder();
  wasi1.writeFile('/home/aftertalk/.config/aftertalk/p2p_identity_wasi.json', enc.encode('{"peerID":"abcd1234"}'));
  wasi1.writeFile('/home/aftertalk/.local/share/AfterTalkGUI/servers.json', enc.encode('[{"name":"Quadra"}]'));
  wasi1.writeFile('/tmp/scratch.bin', new Uint8Array([1, 2, 3, 4]));

  let beforeFlushCalls = 0;
  store1.setBeforeFlush(() => {
    beforeFlushCalls++;
    wasi1.writeFile('/home/aftertalk/.config/aftertalk/user_defaults_wasi.plist', enc.encode('bplist00'));
  });

  await store1.flush();
  assert.equal(beforeFlushCalls, 1);
  assert.ok(store1.stats.putsCommitted >= 3);

  // Session 2: hydrate a brand-new WASI shim from the same backend
  const store2 = new DemoPersistenceStore({ profileConfig, backend, storage, debounceMs: 5000 });
  const wasi2 = createWasiShim();
  const hydratedCount = await store2.hydrateVfs(wasi2);
  assert.ok(hydratedCount >= 3);

  assert.equal(
    dec.decode(wasi2.readFile('/home/aftertalk/.config/aftertalk/p2p_identity_wasi.json')),
    '{"peerID":"abcd1234"}',
  );
  assert.equal(
    dec.decode(wasi2.readFile('/home/aftertalk/.local/share/AfterTalkGUI/servers.json')),
    '[{"name":"Quadra"}]',
  );
  assert.equal(
    dec.decode(wasi2.readFile('/home/aftertalk/.config/aftertalk/user_defaults_wasi.plist')),
    'bplist00',
  );
  // Transient /tmp file must NOT be persisted
  assert.equal(wasi2.readFile('/tmp/scratch.bin'), null);
});

test('WASI path_rename and path_unlink_file sync deletes and renames to persistence', async () => {
  const backend = createMemoryPersistenceBackend();
  const profileConfig = resolveProfileConfig('');
  const store = new DemoPersistenceStore({ profileConfig, backend, storage: createMockLocalStorage(), debounceMs: 20 });

  // Provide minimal linear memory for WASI syscall calls
  const memory = new WebAssembly.Memory({ initial: 1 });
  const wasi = createWasiShim();
  wasi.setMemory(memory);
  await store.hydrateVfs(wasi);
  wasi.setMutationObserver((ev) => store.recordVfsMutation(ev));

  const enc = new TextEncoder();
  const writeStr = (off, str) => {
    const bytes = enc.encode(str);
    new Uint8Array(memory.buffer, off, bytes.length).set(bytes);
    return bytes.length;
  };

  wasi.writeFile('/home/aftertalk/old.txt', enc.encode('hello world'));
  wasi.writeFile('/home/aftertalk/remove-me.txt', enc.encode('bye'));

  // Rename old.txt -> new.txt via WASI path_rename
  const l1 = writeStr(128, 'home/aftertalk/old.txt');
  const l2 = writeStr(256, 'home/aftertalk/new.txt');
  assert.equal(wasi.imports.path_rename(3, 128, l1, 3, 256, l2), 0);

  // Unlink remove-me.txt via WASI path_unlink_file
  const l3 = writeStr(384, 'home/aftertalk/remove-me.txt');
  assert.equal(wasi.imports.path_unlink_file(3, 384, l3), 0);

  // Wait for debounced auto-flush to commit
  await new Promise((r) => setTimeout(r, 60));

  const wasiReloaded = createWasiShim();
  await store.hydrateVfs(wasiReloaded);
  assert.equal(wasiReloaded.readFile('/home/aftertalk/old.txt'), null);
  assert.equal(wasiReloaded.readFile('/home/aftertalk/remove-me.txt'), null);
  assert.equal(new TextDecoder().decode(wasiReloaded.readFile('/home/aftertalk/new.txt')), 'hello world');
});

test('profile-scoped storage, metadata (PRAM/Wisp), ephemeral mode, and reset isolation', async () => {
  const storage = createMockLocalStorage();
  const backendDefault = createMemoryPersistenceBackend();
  const backendPeerA = createMemoryPersistenceBackend();

  const defaultStore = new DemoPersistenceStore({
    profileConfig: resolveProfileConfig(''),
    backend: backendDefault,
    storage,
  });
  const peerAStore = new DemoPersistenceStore({
    profileConfig: resolveProfileConfig('?profile=peer-a'),
    backend: backendPeerA,
    storage,
  });

  defaultStore.setStorage('aftertalk.virtualMAC.v1', '02:af:7a:11:22:33');
  peerAStore.setStorage('aftertalk.virtualMAC.v1', '02:af:7a:aa:bb:cc');

  assert.equal(defaultStore.getStorage('aftertalk.virtualMAC.v1'), '02:af:7a:11:22:33');
  assert.equal(peerAStore.getStorage('aftertalk.virtualMAC.v1'), '02:af:7a:aa:bb:cc');

  // Metadata round-trip (PRAM binary + Wisp JSON)
  await defaultStore.setMeta('pram:mac-se30', new Uint8Array([0xa8, 0x01, 0x02, 0x03]));
  await defaultStore.setMeta('wisp', { url: 'mercury', wispVersion: 1 });
  const pram = await defaultStore.getMeta('pram:mac-se30');
  assert.deepEqual(Array.from(pram), [0xa8, 0x01, 0x02, 0x03]);
  assert.deepEqual(await defaultStore.getMeta('wisp'), { url: 'mercury', wispVersion: 1 });

  // Reset default profile: clears default keys & backend, preserves peer-a profile!
  await defaultStore.reset();
  assert.equal(defaultStore.getStorage('aftertalk.virtualMAC.v1'), null);
  assert.equal(await defaultStore.getMeta('wisp'), undefined);
  assert.equal(peerAStore.getStorage('aftertalk.virtualMAC.v1'), '02:af:7a:aa:bb:cc');

  // Ephemeral mode never touches shared localStorage
  const ephStore = new DemoPersistenceStore({
    profileConfig: resolveProfileConfig('?ephemeral=1'),
    storage,
  });
  ephStore.setStorage('aftertalk.virtualMAC.v1', '02:af:7a:ff:ee:dd');
  assert.equal(ephStore.getStorage('aftertalk.virtualMAC.v1'), '02:af:7a:ff:ee:dd');
  assert.equal(storage.getItem('aftertalk.virtualMAC.v1'), null);
});

test('WASI VFS xattrs support set/get/list/remove/rename/unlink and persist cleanly via IndexedDB', async () => {
  const backend = createMemoryPersistenceBackend();
  const storage = createMockLocalStorage();
  const profileConfig = resolveProfileConfig('');
  const enc = new TextEncoder();

  // Pre-seed a legacy VFS record without an `xattrs` field to verify backward compatibility.
  await backend.open();
  await backend.applyVfsBatch(
    [
      {
        path: '/home/aftertalk/legacy.txt',
        type: 'file',
        data: enc.encode('legacy-no-xattrs'),
        mtime: '1000',
      },
    ],
    [],
  );

  const store1 = new DemoPersistenceStore({ profileConfig, backend, storage, debounceMs: 5000 });
  const memory = new WebAssembly.Memory({ initial: 1 });
  const wasi1 = createWasiShim();
  wasi1.setMemory(memory);
  await store1.hydrateVfs(wasi1);
  wasi1.setMutationObserver((ev) => store1.recordVfsMutation(ev));

  // Legacy record hydrated cleanly with empty xattrs list
  assert.equal(new TextDecoder().decode(wasi1.readFile('/home/aftertalk/legacy.txt')), 'legacy-no-xattrs');
  assert.deepEqual(wasi1.listXattr('/home/aftertalk/legacy.txt'), []);

  // Missing paths return null/false cleanly
  assert.equal(wasi1.listXattr('/home/aftertalk/does-not-exist'), null);
  assert.equal(wasi1.getXattr('/home/aftertalk/does-not-exist', 'com.apple.FinderInfo'), null);
  assert.equal(wasi1.setXattr('/home/aftertalk/does-not-exist', 'com.apple.FinderInfo', new Uint8Array([1])), false);
  assert.equal(wasi1.removeXattr('/home/aftertalk/does-not-exist', 'com.apple.FinderInfo'), false);

  // Create file + directory with FinderInfo and ResourceFork xattrs
  wasi1.mkdir('/home/aftertalk/Shared/Folder', { recursive: true });
  const dirFinderInfo = new Uint8Array(32);
  dirFinderInfo[0] = 0x11;
  assert.equal(wasi1.setXattr('/home/aftertalk/Shared/Folder', 'com.apple.FinderInfo', dirFinderInfo), true);

  const filePath = '/home/aftertalk/Shared/Folder/Note.txt';
  wasi1.writeFile(filePath, enc.encode('initial body'));
  const finderInfo = new Uint8Array(32);
  finderInfo.set(enc.encode('TEXTttxt'), 0);
  const rsrcFork = new Uint8Array([0x00, 0x00, 0x01, 0x00, 0xde, 0xad, 0xbe, 0xef]);
  assert.equal(wasi1.setXattr(filePath, 'com.apple.FinderInfo', finderInfo), true);
  assert.equal(wasi1.setXattr(filePath, 'com.apple.ResourceFork', rsrcFork), true);
  assert.equal(wasi1.setXattr(filePath, 'user.empty', new Uint8Array(0)), true);

  assert.deepEqual(wasi1.listXattr(filePath), [
    'com.apple.FinderInfo',
    'com.apple.ResourceFork',
    'user.empty',
  ]);
  assert.deepEqual(Array.from(wasi1.getXattr(filePath, 'com.apple.FinderInfo')), Array.from(finderInfo));
  assert.deepEqual(Array.from(wasi1.getXattr(filePath, 'com.apple.ResourceFork')), Array.from(rsrcFork));
  assert.equal(wasi1.getXattr(filePath, 'user.empty').byteLength, 0);

  // Overwriting file data preserves existing xattrs
  wasi1.writeFile(filePath, enc.encode('updated body'));
  assert.deepEqual(Array.from(wasi1.getXattr(filePath, 'com.apple.FinderInfo')), Array.from(finderInfo));

  // Removing an xattr deletes it and marks node dirty
  assert.equal(wasi1.removeXattr(filePath, 'user.empty'), true);
  assert.equal(wasi1.removeXattr(filePath, 'user.empty'), false);
  assert.deepEqual(wasi1.listXattr(filePath), ['com.apple.FinderInfo', 'com.apple.ResourceFork']);

  // WASI path_rename on parent directory preserves xattrs on both dir and nested file
  const writeStr = (off, str) => {
    const bytes = enc.encode(str);
    new Uint8Array(memory.buffer, off, bytes.length).set(bytes);
    return bytes.length;
  };
  const lOld = writeStr(128, 'home/aftertalk/Shared/Folder');
  const lNew = writeStr(256, 'home/aftertalk/Shared/Renamed');
  assert.equal(wasi1.imports.path_rename(3, 128, lOld, 3, 256, lNew), 0);

  const movedFile = '/home/aftertalk/Shared/Renamed/Note.txt';
  assert.equal(wasi1.listXattr(filePath), null);
  assert.deepEqual(wasi1.listXattr('/home/aftertalk/Shared/Renamed'), ['com.apple.FinderInfo']);
  assert.deepEqual(wasi1.listXattr(movedFile), ['com.apple.FinderInfo', 'com.apple.ResourceFork']);

  // Create and unlink another file with xattrs
  wasi1.writeFile('/home/aftertalk/Shared/temp.bin', new Uint8Array([9, 8]));
  wasi1.setXattr('/home/aftertalk/Shared/temp.bin', 'com.apple.FinderInfo', finderInfo);
  const lDel = writeStr(384, 'home/aftertalk/Shared/temp.bin');
  assert.equal(wasi1.imports.path_unlink_file(3, 384, lDel), 0);
  assert.equal(wasi1.listXattr('/home/aftertalk/Shared/temp.bin'), null);

  // Flush to persistence and hydrate into a brand-new WASI shim
  await store1.flush();

  const store2 = new DemoPersistenceStore({ profileConfig, backend, storage, debounceMs: 5000 });
  const wasi2 = createWasiShim();
  await store2.hydrateVfs(wasi2);

  assert.equal(new TextDecoder().decode(wasi2.readFile(movedFile)), 'updated body');
  assert.deepEqual(wasi2.listXattr(movedFile), ['com.apple.FinderInfo', 'com.apple.ResourceFork']);
  assert.deepEqual(Array.from(wasi2.getXattr(movedFile, 'com.apple.FinderInfo')), Array.from(finderInfo));
  assert.deepEqual(Array.from(wasi2.getXattr(movedFile, 'com.apple.ResourceFork')), Array.from(rsrcFork));
  assert.deepEqual(Array.from(wasi2.getXattr('/home/aftertalk/Shared/Renamed', 'com.apple.FinderInfo')), Array.from(dirFinderInfo));
  assert.equal(wasi2.readFile('/home/aftertalk/Shared/temp.bin'), null);
  assert.equal(wasi2.listXattr('/home/aftertalk/Shared/temp.bin'), null);

  // Removing the last xattr persists the removal across reload
  wasi2.setMutationObserver((ev) => store2.recordVfsMutation(ev));
  assert.equal(wasi2.removeXattr('/home/aftertalk/Shared/Renamed', 'com.apple.FinderInfo'), true);
  await store2.flush();

  const store3 = new DemoPersistenceStore({ profileConfig, backend, storage, debounceMs: 5000 });
  const wasi3 = createWasiShim();
  await store3.hydrateVfs(wasi3);
  assert.deepEqual(wasi3.listXattr('/home/aftertalk/Shared/Renamed'), []);
});

test('changes that could not be saved are kept, tried again and do not overwrite newer ones', async () => {
  const backend = createMemoryPersistenceBackend();
  const apply = backend.applyVfsBatch.bind(backend);
  let failures = 1;
  let store = null;
  backend.applyVfsBatch = async (puts, deletes) => {
    if (failures-- > 0) {
      // Written while the transaction runs that is going to fail.
      store.recordVfsMutation(put('/home/aftertalk/b', 'newer'));
      throw new Error('QuotaExceededError');
    }
    return apply(puts, deletes);
  };
  const put = (path, text) => ({ op: 'put', path, node: { type: 'file', data: new TextEncoder().encode(text), mtime: 1n } });
  const errors = [];
  store = new DemoPersistenceStore({
    profileConfig: { profileId: 'test', dbName: 'test', ephemeral: false, storagePrefix: '' },
    backend, storage: null, debounceMs: 10, retryMs: 10, onError: (err) => errors.push(err),
  });
  await store.open();
  store.recordVfsMutation(put('/home/aftertalk/a', 'a'));
  store.recordVfsMutation(put('/home/aftertalk/b', 'older'));
  assert.equal(await store.flush(), false);
  assert.equal(errors.length, 1);

  await new Promise((resolve) => setTimeout(resolve, 100));
  const saved = new Map((await backend.getAllVfs()).map((e) => [e.path, new TextDecoder().decode(e.data)]));
  assert.equal(saved.get('/home/aftertalk/a'), 'a');
  assert.equal(saved.get('/home/aftertalk/b'), 'newer');
  assert.equal(await store.flush(), true);
  await store.close();
});

/** A store on a disk with room for `quota` bytes, like a browser that is almost full. */
async function storeWithLittleRoom(quota) {
  const backend = createMemoryPersistenceBackend();
  const apply = backend.applyVfsBatch.bind(backend);
  backend.applyVfsBatch = async (puts, deletes) => {
    const sizes = new Map((await backend.getAllVfs()).map((rec) => [rec.path, rec.data?.length ?? 0]));
    for (const path of deletes) sizes.delete(path);
    for (const rec of puts) sizes.set(rec.path, rec.data?.length ?? 0);
    if (Array.from(sizes.values()).reduce((a, b) => a + b, 0) > quota) {
      throw new DOMException('no room', 'QuotaExceededError');
    }
    return apply(puts, deletes);
  };
  const unsaved = [];
  const store = new DemoPersistenceStore({
    profileConfig: resolveProfileConfig(''), backend, storage: null, debounceMs: 60_000, retryMs: 60_000,
    onError: () => {}, onUnsaved: (paths) => unsaved.push(paths),
  });
  const wasi = createWasiShim();
  await store.hydrateVfs(wasi);
  wasi.setMutationObserver((ev) => store.recordVfsMutation(ev));
  const names = async () => (await backend.getAllVfs()).filter((rec) => rec.type === 'file')
    .map((rec) => rec.path.slice(rec.path.lastIndexOf('/') + 1)).sort();
  return { store, wasi, unsaved, names };
}

test('a file that does not fit keeps nothing else from being saved, and is named until it is', async () => {
  const { store, wasi, unsaved, names } = await storeWithLittleRoom(1000);
  const home = '/home/aftertalk/Shared';
  wasi.writeFile(`${home}/Big.sit`, new Uint8Array(5000));
  for (let i = 0; i < 5; i++) wasi.writeFile(`${home}/Letter ${i}`, new Uint8Array(20));
  assert.equal(await store.flush(), false);
  assert.deepEqual(await names(), ['Letter 0', 'Letter 1', 'Letter 2', 'Letter 3', 'Letter 4']);
  assert.deepEqual(unsaved, [[`${home}/Big.sit`]]);

  wasi.unlink(`${home}/Big.sit`);
  assert.equal(await store.flush(), true);
  assert.deepEqual(unsaved.at(-1), []);
  await store.close();
});

test('the first part of a file that is too big does not take the room of others', async () => {
  const { store, wasi, names } = await storeWithLittleRoom(1000);
  const home = '/home/aftertalk/Shared';
  const guest = openGuestFile(wasi, `${home}/Big.sit`);
  guest.write(990, 1);
  await store.flush();
  assert.deepEqual(await names(), ['Big.sit']);
  guest.write(990, 1);
  wasi.writeFile(`${home}/Letter`, new Uint8Array(20));
  assert.equal(await store.flush(), false);
  assert.deepEqual(await names(), ['Letter']);
  await store.close();
});

test('a new version that does not fit leaves the saved one alone', async () => {
  const { store, wasi, names } = await storeWithLittleRoom(1000);
  const home = '/home/aftertalk/Shared';
  wasi.writeFile(`${home}/Letter`, new Uint8Array(500));
  await store.flush();
  wasi.writeFile(`${home}/Letter`, new Uint8Array(1100));
  wasi.writeFile(`${home}/Movie`, new Uint8Array(5000));
  assert.equal(await store.flush(), false);
  assert.deepEqual(await names(), ['Letter']);
  await store.close();
});

test('a complete saved file stays when its next version comes soon and does not fit', async () => {
  const home = '/home/aftertalk/Shared';
  const replace = {
    'all at once': (wasi) => wasi.writeFile(`${home}/Novel`, new Uint8Array(1100)),
    'from the start, in pieces': (wasi) => {
      const program = openGuestFile(wasi, `${home}/Novel`);
      program.resize(0);
      program.write(600, 2);
      program.write(500, 2);
    },
    'by a renamed copy': (wasi) => {
      wasi.writeFile(`${home}/Novel.new`, new Uint8Array(1100));
      wasi.rename(`${home}/Novel.new`, `${home}/Novel`);
    },
  };
  for (const [how, save] of Object.entries(replace)) {
    const { store, wasi, unsaved, names } = await storeWithLittleRoom(1000);
    // Neither a new name nor Finder information makes it an unfinished file.
    wasi.writeFile(`${home}/Draft`, new Uint8Array(600));
    wasi.rename(`${home}/Draft`, `${home}/Novel`);
    wasi.setXattr(`${home}/Novel`, 'com.apple.FinderInfo', new Uint8Array(32));
    await store.flush();
    save(wasi);
    wasi.writeFile(`${home}/Note`, new Uint8Array(450));
    assert.equal(await store.flush(), false);
    assert.deepEqual(await names(), ['Novel'], how);
    assert.ok(unsaved.at(-1).includes(`${home}/Novel`), how);
    await store.close();
  }
});

test('a file that the Terminal still stores piece by piece gives way to one that fits', async () => {
  const home = '/home/aftertalk/Shared';
  const { store, wasi, unsaved, names } = await storeWithLittleRoom(1000);
  wasi.writeFile(`${home}/Copy`, new Uint8Array(900), { isPartial: true });
  await store.flush();
  wasi.writeFile(`${home}/Copy`, new Uint8Array(1100));
  wasi.writeFile(`${home}/Note`, new Uint8Array(200));
  assert.equal(await store.flush(), false);
  assert.deepEqual(await names(), ['Note']);
  assert.ok(unsaved.at(-1).includes(`${home}/Copy`));
  await store.close();
});

test('a bigger file that fits over its old copy is saved after one that does not fit', async () => {
  const { store, wasi, unsaved, names } = await storeWithLittleRoom(1000);
  const home = '/home/aftertalk/Shared';
  wasi.writeFile(`${home}/Report`, new Uint8Array(900));
  await store.flush();
  wasi.writeFile(`${home}/Report`, new Uint8Array(950));
  wasi.writeFile(`${home}/Photo`, new Uint8Array(200));
  assert.equal(await store.flush(), false);
  assert.deepEqual(unsaved.at(-1), [`${home}/Photo`]);
  assert.deepEqual(await names(), ['Report']);
  await store.close();
});

test('a renamed file that does not fit stays saved under its old name', async () => {
  const { store, wasi, names } = await storeWithLittleRoom(1000);
  const home = '/home/aftertalk/Shared';
  wasi.writeFile(`${home}/Old`, new Uint8Array(500));
  await store.flush();
  wasi.rename(`${home}/Old`, `${home}/Between`);
  wasi.rename(`${home}/Between`, `${home}/New`);
  wasi.writeFile(`${home}/New`, new Uint8Array(2000));
  wasi.writeFile(`${home}/Letter`, new Uint8Array(20));
  assert.equal(await store.flush(), false);
  assert.deepEqual(await names(), ['Letter', 'Old']);

  wasi.writeFile(`${home}/New`, new Uint8Array(600));
  assert.equal(await store.flush(), true);
  assert.deepEqual(await names(), ['Letter', 'New']);
  await store.close();
});

test('a file written in many small pieces is copied only when it is stored', async () => {
  const backend = createMemoryPersistenceBackend();
  const stored = [];
  const { applyVfsBatch } = backend;
  backend.applyVfsBatch = async (puts, deletes) => {
    stored.push(...puts.filter((put) => put.type === 'file').map((put) => put.data.byteLength));
    await applyVfsBatch(puts, deletes);
  };
  const store = new DemoPersistenceStore({ profileConfig: resolveProfileConfig(''), backend, storage: null, debounceMs: 60_000 });
  const wasi = createWasiShim();
  await store.hydrateVfs(wasi);
  wasi.setMutationObserver((ev) => store.recordVfsMutation(ev));

  const path = '/home/aftertalk/Shared/Big';
  const guest = openGuestFile(wasi, path);
  const started = performance.now();
  for (let i = 0; i < 4500; i++) guest.write(4624, i & 0xff);
  assert.ok(performance.now() - started < 5000, '20 MB took over half a minute when every piece copied the file');
  await store.flush();
  assert.deepEqual(stored, [4500 * 4624]);
  const { data } = (await backend.getAllVfs()).find((rec) => rec.path === path);
  assert.ok(data.every((byte, i) => byte === (Math.floor(i / 4624) & 0xff)));

  // Cut off, then longer again: the gap must be zeros, not what was there before.
  guest.resize(10);
  guest.resize(5000);
  const after = wasi.readFile(path);
  assert.equal(after.byteLength, 5000);
  assert.ok(after.every((byte) => byte === 0));
  await store.close();
});

test('the peer data of a profile stays in it, and an ephemeral visit leaves nothing behind', async () => {
  const storage = createMockLocalStorage();
  const open = (query) => new DemoPersistenceStore({
    profileConfig: resolveProfileConfig(query), backend: createMemoryPersistenceBackend(), storage,
  });
  const ephemeral = open('?ephemeral=1').scopedStorage();
  ephemeral.setItem('aftertalk.p2p.peer-keys.x', '[]');
  assert.equal(ephemeral.getItem('aftertalk.p2p.peer-keys.x'), '[]');
  assert.deepEqual(storage._keys(), []);

  const named = open('?profile=a');
  named.scopedStorage().setItem('aftertalk.p2p.peer-keys.x', '[1]');
  const normal = open('');
  normal.scopedStorage().setItem('aftertalk.p2p.peer-keys.x', '[2]');
  await normal.reset();
  assert.equal(normal.scopedStorage().getItem('aftertalk.p2p.peer-keys.x'), null);
  assert.equal(named.scopedStorage().getItem('aftertalk.p2p.peer-keys.x'), '[1]');
  await named.reset();
  assert.deepEqual(storage._keys(), []);
});

/** Opens a file the way the WebAssembly program does. */
function openGuestFile(wasi, path) {
  const memory = new WebAssembly.Memory({ initial: 4 });
  const view = new DataView(memory.buffer);
  const bytes = new Uint8Array(memory.buffer);
  const name = new TextEncoder().encode(path);
  bytes.set(name, 64);
  wasi.setMemory(memory);
  assert.equal(wasi.imports.path_open(3, 0, 64, name.length, 1, 0n, 0n, 0, 0), 0);
  const fd = view.getUint32(0, true);
  return {
    write(length, value) {
      bytes.fill(value, 4096, 4096 + length);
      view.setUint32(8, 4096, true);
      view.setUint32(12, length, true);
      assert.equal(wasi.imports.fd_write(fd, 8, 1, 0), 0);
    },
    resize(length) {
      assert.equal(wasi.imports.fd_filestat_set_size(fd, BigInt(length)), 0);
    },
  };
}
