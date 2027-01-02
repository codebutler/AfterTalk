import test from 'node:test';
import assert from 'node:assert/strict';

import { createWasiShim } from '../gui/wasi-shim.js';
import {
  DemoPersistenceStore,
  createMemoryPersistenceBackend,
  shouldPersistPath,
} from './persistence.mjs';
import {
  YoreFS,
  createAFPMountBackend,
  createWasiVfsBackend,
  mountAFPVolume,
  normalizePath,
} from './yorefs.mjs';
import { createYoreFSAdapter } from './sync-vfs-bridge.mjs';
import { runAftCommand } from './aft-cli.mjs';

const enc = new TextEncoder();
const dec = new TextDecoder();

/**
 * In-memory mock WASI MCP AFP server backing `afp_connect`, `afp_disconnect`,
 * `afp_volumes`, `afp_ls`, `afp_stat`, `afp_read_file`, `afp_write_file`,
 * and `afp_manage_entry` with full binary base64 round-trip fidelity.
 */
function createMockAFPMCP(initialVolumes = {}) {
  let nextSid = 1;
  const sessions = new Map();
  const volumes = new Map();
  for (const [volName, tree] of Object.entries(initialVolumes)) {
    const map = new Map([['/', { type: 'dir', mtime: 1700000000 }]]);
    for (const [p, entry] of Object.entries(tree)) {
      const norm = normalizePath(p);
      if (entry.type === 'dir') {
        map.set(norm, { type: 'dir', finderInfo: entry.finderInfo || null, mtime: entry.mtime || 1700000000 });
      } else {
        const bytes = typeof entry.data === 'string'
          ? enc.encode(entry.data)
          : new Uint8Array(entry.data || []);
        map.set(norm, {
          type: 'file',
          data: bytes,
          fileType: entry.fileType || 'TEXT',
          creator: entry.creator || 'ttxt',
          finderInfo: entry.finderInfo || null,
          resourceFork: entry.resourceFork || null,
          mtime: entry.mtime || 1700000000,
        });
      }
    }
    volumes.set(volName, map);
  }

  const calls = [];
  // `failMoveTo`: a rename or move to a path that ends so fails, like a lost connection.
  const options = { failMoveTo: null };
  const wrapOK = (obj) => ({
    content: [{ type: 'text', text: JSON.stringify(obj) }],
    isError: false,
  });
  const wrapErr = (msg) => ({
    content: [{ type: 'text', text: JSON.stringify({ error: msg }) }],
    isError: true,
  });

  async function callMCPTool(name, args = {}) {
    calls.push({ name, args });

    if (name === 'afp_connect') {
      const sid = `afp-${nextSid++}`;
      const volList = Array.from(volumes.keys());
      const opened = args.volume || volList[0] || null;
      if (opened && !volumes.has(opened)) {
        return wrapErr(`Volume '${opened}' not found`);
      }
      sessions.set(sid, {
        serverName: args.server_name || args.server || 'AfterTalk',
        readOnly: Boolean(args.read_only),
        volume: opened,
      });
      return wrapOK({
        session_id: sid,
        server_name: args.server_name || args.server || 'AfterTalk',
        address: '65280.42.250',
        read_only: Boolean(args.read_only),
        volumes: volList.map((v) => ({ name: v, has_password: false })),
        opened_volume: opened,
      });
    }

    if (name === 'afp_disconnect') {
      sessions.delete(args.session_id);
      return wrapOK({ session_id: args.session_id, disconnected: true });
    }

    const sess = sessions.get(args.session_id);
    if (!sess) return wrapErr(`No active session '${args.session_id}'`);
    const volName = args.volume || sess.volume;
    const store = volumes.get(volName);
    if (!store) return wrapErr(`Unknown volume '${volName}'`);

    if (name === 'afp_volumes') {
      if (args.action === 'stats') {
        return wrapOK({
          session_id: args.session_id,
          volume: volName,
          total_bytes: 100 * 1024 * 1024,
          free_bytes: 64 * 1024 * 1024,
          block_size: 4096,
          read_only: sess.readOnly,
        });
      }
      if (args.action === 'open') {
        sess.volume = volName;
        return wrapOK({ session_id: args.session_id, volume: volName, opened: true });
      }
      return wrapOK({
        session_id: args.session_id,
        volumes: Array.from(volumes.keys()).map((v) => ({ name: v, has_password: false })),
      });
    }

    if (name === 'afp_ls') {
      const dir = normalizePath(args.path || '/');
      const dirNode = store.get(dir);
      if (!dirNode || dirNode.type !== 'dir') return wrapErr(`Directory not found: ${dir}`);
      const prefix = dir === '/' ? '/' : `${dir}/`;
      const entries = [];
      for (const [k, node] of store.entries()) {
        if (k === dir || !k.startsWith(prefix)) continue;
        const rest = k.slice(prefix.length);
        if (rest.includes('/')) continue;
        entries.push({
          name: rest,
          is_directory: node.type === 'dir',
          data_fork_length: node.type === 'file' ? node.data.byteLength : 0,
          resource_fork_length: node.resourceFork?.byteLength || 0,
          file_type: node.fileType || null,
          creator: node.creator || null,
          is_invisible: false,
          modified_timestamp: node.mtime,
        });
      }
      return wrapOK({ volume: volName, path: dir, entries });
    }

    if (name === 'afp_stat') {
      const p = normalizePath(args.path || '/');
      const node = store.get(p);
      if (!node) return wrapErr(`Object not found (-5018): ${p}`);
      return wrapOK({
        volume: volName,
        path: p,
        entry: {
          name: p === '/' ? volName : p.split('/').pop(),
          is_directory: node.type === 'dir',
          data_fork_length: node.type === 'file' ? node.data.byteLength : 0,
          resource_fork_length: node.resourceFork?.byteLength || 0,
          file_type: node.fileType || null,
          creator: node.creator || null,
          is_invisible: false,
          modified_timestamp: node.mtime,
        },
        finder_info: node.finderInfo ? Buffer.from(node.finderInfo).toString('base64') : null,
      });
    }

    if (name === 'afp_read_file') {
      const p = normalizePath(args.path);
      const node = store.get(p);
      if (!node || node.type !== 'file') return wrapErr(`Object not found (-5018): ${p}`);
      const bytes = args.fork === 'resource' ? (node.resourceFork || new Uint8Array(0)) : node.data;
      const offset = args.offset || 0;
      const length = Math.min(args.length ?? bytes.byteLength, 512 * 1024);
      const slice = bytes.subarray(offset, Math.min(bytes.byteLength, offset + length));
      if (args.encoding === 'base64') {
        return wrapOK({
          volume: volName,
          path: p,
          encoding: 'base64',
          total_bytes: bytes.byteLength,
          bytes_returned: slice.byteLength,
          content: Buffer.from(slice).toString('base64'),
        });
      }
      return wrapOK({
        volume: volName,
        path: p,
        encoding: 'utf8',
        total_bytes: bytes.byteLength,
        bytes_returned: slice.byteLength,
        content: dec.decode(slice),
      });
    }

    if (name === 'afp_write_file') {
      if (sess.readOnly) return wrapErr('Read-only session');
      const p = normalizePath(args.path);
      const data = args.encoding === 'base64'
        ? new Uint8Array(Buffer.from(args.content || '', 'base64'))
        : enc.encode(args.content || '');
      // As in the app: what the call does not name stays as it was, and an empty resource fork removes the old one.
      const old = store.get(p);
      const bytes = (text, kept) => (text === undefined ? kept || null : new Uint8Array(Buffer.from(text, 'base64')));
      const resourceFork = bytes(args.resource_fork, old?.resourceFork);
      store.set(p, {
        type: 'file',
        data,
        fileType: 'TEXT',
        creator: 'ttxt',
        finderInfo: bytes(args.finder_info, old?.finderInfo),
        resourceFork: resourceFork?.length ? resourceFork : null,
        mtime: 1700000100,
      });
      return wrapOK({ session_id: args.session_id, path: p, bytes_written: data.byteLength });
    }

    if (name === 'afp_manage_entry') {
      if (sess.readOnly) return wrapErr('Read-only session');
      const p = normalizePath(args.path);
      if (args.action === 'mkdir') {
        store.set(p, {
          type: 'dir',
          finderInfo: args.finder_info ? new Uint8Array(Buffer.from(args.finder_info, 'base64')) : null,
          mtime: 1700000100,
        });
        return wrapOK({ ok: true });
      }
      if (args.action === 'delete') {
        if (!store.has(p)) return wrapErr(`Object not found (-5018): ${p}`);
        store.delete(p);
        return wrapOK({ ok: true });
      }
      if (args.action === 'rename' || args.action === 'move') {
        const node = store.get(p);
        if (!node) return wrapErr(`Object not found (-5018): ${p}`);
        if (options.failMoveTo && args.destination.endsWith(options.failMoveTo)) return wrapErr('Connection lost');
        const parent = p.slice(0, p.lastIndexOf('/')) || '/';
        const next = args.action === 'move'
          ? normalizePath(args.destination)
          : normalizePath(`${parent}/${args.destination}`);
        // FPRename and FPMoveAndRename never replace an item.
        if (store.has(next)) return wrapErr(`Object exists (-5017): ${next}`);
        for (const [key, value] of [...store]) {
          if (key !== p && !key.startsWith(`${p}/`)) continue;
          store.delete(key);
          store.set(next + key.slice(p.length), value);
        }
        return wrapOK({ ok: true });
      }
    }

    return wrapErr(`Unsupported mock MCP tool '${name}'`);
  }

  return { callMCPTool, calls, options, sessions, volumes };
}

test('YoreFS shares persisted WASI VFS and excludes /Volumes from IndexedDB persistence', async () => {
  const wasi = createWasiShim();
  const backend = createMemoryPersistenceBackend();
  const persistence = new DemoPersistenceStore({
    profileConfig: { profileId: 'test', dbName: 'test', ephemeral: false, storagePrefix: '' },
    backend,
    storage: null,
    debounceMs: 5,
  });
  await persistence.open();
  wasi.setMutationObserver((ev) => persistence.recordVfsMutation(ev));

  const yorefs = new YoreFS({ rootBackend: createWasiVfsBackend(wasi) });

  await yorefs.mkdir('/home/aftertalk/notes', { recursive: true });
  await yorefs.writeFile('/home/aftertalk/notes/hello.txt', 'Classic Mac OS!\n');
  await persistence.flush();

  assert.equal(await yorefs.readText('/home/aftertalk/notes/hello.txt'), 'Classic Mac OS!\n');
  assert.equal(shouldPersistPath('/home/aftertalk/notes/hello.txt'), true);
  assert.equal(shouldPersistPath('/Volumes'), false);
  assert.equal(shouldPersistPath('/Volumes/AfterTalk Shared/ReadMe.txt'), false);

  // Hydrate into a fresh WASI shim and confirm persistence round-trip
  const wasi2 = createWasiShim();
  await persistence.hydrateVfs(wasi2);
  const yorefs2 = new YoreFS({ rootBackend: createWasiVfsBackend(wasi2) });
  assert.equal(await yorefs2.readText('/home/aftertalk/notes/hello.txt'), 'Classic Mac OS!\n');
});

test('YoreFS mount, unmount, synthetic /Volumes listing, and live AFP backend round-trip', async () => {
  const wasi = createWasiShim();
  const mountEvents = [];
  const yorefs = new YoreFS({
    rootBackend: createWasiVfsBackend(wasi),
    onMountChange: (m) => mountEvents.push(m.length),
  });

  const mock = createMockAFPMCP({
    'AfterTalk Shared': {
      '/ReadMe.txt': { type: 'file', data: 'Welcome to AfterTalk Shared!\n', fileType: 'TEXT', creator: 'ttxt' },
      '/Docs': { type: 'dir' },
      '/Docs/Guide.txt': { type: 'file', data: 'AppleTalk Phase 2 Guide\n' },
    },
  });

  const mountRec = await mountAFPVolume(yorefs, {
    callMCPTool: mock.callMCPTool,
    server: 'AfterTalk',
    volume: 'AfterTalk Shared',
  });
  assert.equal(mountRec.path, '/Volumes/AfterTalk Shared');
  assert.equal(mountRec.server, 'AfterTalk');
  assert.equal(mountRec.volume, 'AfterTalk Shared');
  assert.equal(mountEvents[mountEvents.length - 1], 1);

  // `/Volumes` lists the mounted AFP volume
  const volEntries = await yorefs.readdir('/Volumes');
  assert.equal(volEntries.length, 1);
  assert.equal(volEntries[0].name, 'AfterTalk Shared');
  assert.equal(volEntries[0].isMount, true);

  // Listing & reading files inside the AFP mount
  const rootEntries = await yorefs.readdir('/Volumes/AfterTalk Shared');
  assert.deepEqual(rootEntries.map((e) => e.name), ['Docs', 'ReadMe.txt']);
  assert.equal(
    await yorefs.readText('/Volumes/AfterTalk Shared/ReadMe.txt'),
    'Welcome to AfterTalk Shared!\n',
  );

  // Cross-mount copy: AFP -> local persisted VFS
  await yorefs.cp('/Volumes/AfterTalk Shared/ReadMe.txt', '/home/aftertalk/readme-copy.txt');
  assert.equal(await yorefs.readText('/home/aftertalk/readme-copy.txt'), 'Welcome to AfterTalk Shared!\n');

  // Cross-mount copy: local VFS -> AFP mount + write + stat + rename + delete
  await yorefs.writeFile('/home/aftertalk/upload.txt', 'From Ghostty Terminal\n');
  await yorefs.cp('/home/aftertalk/upload.txt', '/Volumes/AfterTalk Shared/Docs');
  assert.equal(
    await yorefs.readText('/Volumes/AfterTalk Shared/Docs/upload.txt'),
    'From Ghostty Terminal\n',
  );

  // Same-directory rename uses native AFP FPRename
  await yorefs.mv(
    '/Volumes/AfterTalk Shared/Docs/upload.txt',
    '/Volumes/AfterTalk Shared/Docs/renamed.txt',
  );
  assert.equal(await yorefs.stat('/Volumes/AfterTalk Shared/Docs/upload.txt'), null);
  assert.equal(
    await yorefs.readText('/Volumes/AfterTalk Shared/Docs/renamed.txt'),
    'From Ghostty Terminal\n',
  );

  // Refuses rm directly on active mount point
  await assert.rejects(() => yorefs.rm('/Volumes/AfterTalk Shared', { recursive: true }), /umount/i);

  // Recursive rm on subdirectory inside AFP mount
  await yorefs.rm('/Volumes/AfterTalk Shared/Docs', { recursive: true });
  assert.equal(await yorefs.stat('/Volumes/AfterTalk Shared/Docs'), null);

  // Unmount disconnects AFP session cleanly
  const unmounted = await yorefs.unmount('/Volumes/AfterTalk Shared');
  assert.equal(unmounted, true);
  assert.equal(yorefs.listMounts().length, 0);
  assert.equal(mock.sessions.size, 0);
  assert.equal(mountEvents[mountEvents.length - 1], 0);
});

test('YoreFS AFP backend enforces read-only mounts and supports multi-chunk binary reads', async () => {
  const bigPayload = new Uint8Array(600 * 1024);
  for (let i = 0; i < bigPayload.length; i++) bigPayload[i] = i & 0xff;

  const mock = createMockAFPMCP({
    'Macintosh HD': {
      '/Big.bin': { type: 'file', data: bigPayload, fileType: 'BINA', creator: 'hdx ' },
    },
  });

  const wasi = createWasiShim();
  const yorefs = new YoreFS({ rootBackend: createWasiVfsBackend(wasi) });
  const backend = await createAFPMountBackend({
    callMCPTool: mock.callMCPTool,
    server: 'Quadra 650',
    volume: 'Macintosh HD',
    readOnly: true,
  });
  yorefs.mount('/Volumes/Macintosh HD', backend);

  const readBack = await yorefs.readFile('/Volumes/Macintosh HD/Big.bin');
  assert.equal(readBack.byteLength, bigPayload.byteLength);
  assert.equal(readBack[0], 0);
  assert.equal(readBack[512 * 1024], 0);
  assert.equal(readBack[bigPayload.length - 1], (bigPayload.length - 1) & 0xff);

  await assert.rejects(
    () => yorefs.writeFile('/Volumes/Macintosh HD/test.txt', 'nope'),
    /Read-only/i,
  );
  await yorefs.unmount('/Volumes/Macintosh HD');
});

test('YoreFS stores registered mount credentials separately from listMounts() and clears them on unmount', async () => {
  const mock = createMockAFPMCP({
    'Private Share': {
      '/Secret.txt': { type: 'file', data: 'top secret' },
    },
  });
  const wasi = createWasiShim();
  const yorefs = new YoreFS({ rootBackend: createWasiVfsBackend(wasi) });

  const rec = await mountAFPVolume(yorefs, {
    callMCPTool: mock.callMCPTool,
    server: 'Quadra 650',
    volume: 'Private Share',
    username: 'alice',
    password: 'hunter2-secret-password',
    volumePassword: 'sesame',
    isGuest: false,
  });
  assert.equal(mock.calls.find((call) => call.name === 'afp_connect').args.volume_password, 'sesame');

  // Public mount records must never serialize passwords
  const serialized = JSON.stringify(yorefs.listMounts());
  assert.equal(serialized.includes('hunter2-secret-password'), false);
  assert.equal(serialized.includes('sesame'), false);
  assert.equal(rec.meta.hasRegisteredCredentials, true);

  // Internal credential lookup returns exact credentials for opening in AfterTalk Finder
  assert.deepEqual(yorefs.getMountCredentials('/Volumes/Private Share'), {
    username: 'alice',
    password: 'hunter2-secret-password',
    volumePassword: 'sesame',
    isGuest: false,
  });

  await yorefs.unmount('/Volumes/Private Share');
  assert.deepEqual(yorefs.getMountCredentials('/Volumes/Private Share'), {
    username: '',
    password: '',
    volumePassword: '',
    isGuest: true,
  });
});

/** A classic application: code in the resource fork, type, creator and bundle bit in the Finder info. */
function classicApp() {
  const finderInfo = new Uint8Array(32);
  finderInfo.set(enc.encode('APPLMSWD'), 0);
  finderInfo[8] = 0x20;
  return { type: 'file', data: 'data', finderInfo, resourceFork: new Uint8Array([1, 2, 3, 4, 5]) };
}

async function mountedMock(volumes) {
  const mock = createMockAFPMCP(volumes);
  const wasi = createWasiShim();
  const yorefs = new YoreFS({ rootBackend: createWasiVfsBackend(wasi) });
  for (const volume of Object.keys(volumes)) {
    await mountAFPVolume(yorefs, { callMCPTool: mock.callMCPTool, server: 'Quadra 650', volume });
  }
  return { mock, wasi, yorefs };
}

test('mv between folders of an AFP volume lets the server move the file', async () => {
  const app = classicApp();
  const { mock, yorefs } = await mountedMock({ V: { '/A': { type: 'dir' }, '/A/App': app, '/B': { type: 'dir' } } });
  await yorefs.mv('/Volumes/V/A/App', '/Volumes/V/B/');
  const store = mock.volumes.get('V');
  assert.equal(store.has('/A/App'), false);
  assert.deepEqual(store.get('/B/App').resourceFork, app.resourceFork);
  assert.deepEqual(store.get('/B/App').finderInfo, app.finderInfo);
  assert.equal(mock.calls.some((c) => c.name === 'afp_write_file'), false);
});

test('cp and mv between volumes and the local disk keep the resource fork and Finder info', async () => {
  const app = classicApp();
  const { mock, wasi, yorefs } = await mountedMock({ V: { '/App': app }, W: { '/Folder': { type: 'dir' } } });
  await yorefs.cp('/Volumes/V/App', '/home/aftertalk/App');
  assert.deepEqual(wasi.getXattr('/home/aftertalk/App', 'com.apple.ResourceFork'), app.resourceFork);
  assert.deepEqual(wasi.getXattr('/home/aftertalk/App', 'com.apple.FinderInfo'), app.finderInfo);

  await yorefs.mv('/home/aftertalk/App', '/Volumes/W/Folder');
  const moved = mock.volumes.get('W').get('/Folder/App');
  assert.deepEqual(moved.resourceFork, app.resourceFork);
  assert.deepEqual(moved.finderInfo, app.finderInfo);
  assert.equal(await yorefs.stat('/home/aftertalk/App'), null);
});

test('mv keeps the source when the destination cannot hold its resource fork', async () => {
  const { mock, yorefs } = await mountedMock({ V: { '/App': classicApp() } });
  yorefs.mount('/Volumes/Plain', {
    async stat(p) { return p === '/' ? { type: 'dir', size: 0 } : null; },
    async list() { return []; },
    async writeFile() { assert.fail('must not write a damaged copy'); },
  });
  await assert.rejects(() => yorefs.mv('/Volumes/V/App', '/Volumes/Plain/'), /resource fork/);
  assert.equal(mock.volumes.get('V').has('/App'), true);
});

test('a plain file copied over a Mac file leaves nothing of the old one', async () => {
  const { mock, wasi, yorefs } = await mountedMock({ V: { '/App': classicApp() } });
  wasi.writeFile('/home/aftertalk/notes', enc.encode('plain'));
  await yorefs.cp('/home/aftertalk/notes', '/Volumes/V/App');
  const file = mock.volumes.get('V').get('/App');
  assert.equal(dec.decode(file.data), 'plain');
  assert.equal(file.resourceFork, null);
  assert.ok(!file.finderInfo?.some((byte) => byte !== 0));
});

test('aft afp get and put carry the resource fork and the Finder information', async () => {
  const { mock, wasi, yorefs } = await mountedMock({ V: { '/App': classicApp() } });
  const context = { yorefs, cwd: '/home/aftertalk', callMCPTool: mock.callMCPTool };
  const aft = async (...args) => {
    const result = await runAftCommand(['afp', ...args], context);
    assert.equal(result.exitCode, 0, JSON.stringify(result));
  };
  await aft('get', 'Quadra', 'V', '/App', 'App');
  assert.deepEqual([...wasi.getXattr('/home/aftertalk/App', 'com.apple.ResourceFork')], [1, 2, 3, 4, 5]);
  await aft('put', 'App', 'Quadra', 'V', '/Copy');
  const { finderInfo, resourceFork } = classicApp();
  const copy = mock.volumes.get('V').get('/Copy');
  assert.deepEqual([...copy.resourceFork], [...resourceFork]);
  assert.deepEqual([...copy.finderInfo], [...finderInfo]);
});

test('a move over an existing AFP file replaces it, and keeps it when the move fails', async () => {
  const { mock, yorefs } = await mountedMock({
    V: { '/new.txt': { type: 'file', data: 'new' }, '/D': { type: 'dir' }, '/D/old.txt': { type: 'file', data: 'old' } },
  });
  const vfs = createYoreFSAdapter(yorefs);
  const store = mock.volumes.get('V');

  mock.options.failMoveTo = '/D/old.txt';
  await assert.rejects(() => vfs.move('/Volumes/V/new.txt', '/Volumes/V/D/old.txt'));
  assert.equal(dec.decode(store.get('/D/old.txt').data), 'old');
  assert.equal(dec.decode(store.get('/new.txt').data), 'new');

  mock.options.failMoveTo = null;
  await vfs.move('/Volumes/V/new.txt', '/Volumes/V/D/old.txt');
  assert.equal(dec.decode(store.get('/D/old.txt').data), 'new');
  assert.deepEqual([...store.keys()].sort(), ['/', '/D', '/D/old.txt']);
});

test('a folder moved between volumes keeps its label and stays invisible', async () => {
  const finderInfo = new Uint8Array(32);
  finderInfo.set([0x40, 0x06], 8); // isInvisible and a label
  const { mock, wasi, yorefs } = await mountedMock({
    A: { '/Tree': { type: 'dir' }, '/Tree/Icon folder': { type: 'dir', finderInfo } },
  });
  const store = mock.volumes.get('A');
  await yorefs.mv('/Volumes/A/Tree', '/home/aftertalk/Tree');
  assert.deepEqual(wasi.getXattr('/home/aftertalk/Tree/Icon folder', 'com.apple.FinderInfo'), finderInfo);
  assert.equal(store.has('/Tree'), false);
  await yorefs.mv('/home/aftertalk/Tree', '/Volumes/A/Back');
  assert.deepEqual(store.get('/Back/Icon folder').finderInfo, finderInfo);
});

test('an eject that fails is reported to AfterTalk\'s window', async () => {
  const { createYoreFSImports } = await import('./yorefs.mjs');
  const calls = [];
  let sent = '';
  const imports = createYoreFSImports({
    onYoreFSUnmount: async () => { throw new Error('Changes could not be saved.'); },
    getExports: () => ({ aftertalk_yorefs_mount_complete: (id, ok) => calls.push([id, ok, sent]) }),
    readUTF8: () => '/Volumes/Work',
    withWasmBytes: (bytes, body) => { sent = new TextDecoder().decode(bytes); body(1, bytes.length); },
  });
  imports.aftertalk_yorefs_unmount(0, 0);
  await new Promise((resolve) => setTimeout(resolve, 5));
  assert.deepEqual(calls, [[0, 0, 'Changes could not be saved.']]);
});

test('a server can only list names that are names', async () => {
  const hostile = ['ok.txt', '..', '.', '', 'a\0b', '../.config/settings', 'Mac/Name'];
  const backend = await createAFPMountBackend({
    server: 'S',
    volume: 'V',
    callMCPTool: async (name) => ({
      isError: false,
      content: [{
        type: 'text',
        text: JSON.stringify(name === 'afp_ls'
          ? { entries: hostile.map((entry) => ({ name: entry, is_directory: false })) }
          : { session_id: 'afp-1', volumes: [{ name: 'V' }] }),
      }],
    }),
  });
  const names = ['..:.config:settings', 'Mac:Name', 'ok.txt'];
  assert.deepEqual((await backend.list('/')).map((e) => e.name).sort(), names);

  // The same holds for any other kind of volume.
  const yorefs = new YoreFS({ rootBackend: createWasiVfsBackend(createWasiShim()) });
  yorefs.mount('/Volumes/V', { list: async () => hostile.map((name) => ({ name, type: 'file' })), stat: async () => null });
  assert.deepEqual((await yorefs.readdir('/Volumes/V')).map((e) => e.name), ['ok.txt']);
});

test('aft shows names from servers without control characters', async () => {
  const name = 'Evil\x1b[2J\x9b31m';
  const answer = (value, isError = false) => ({ isError, content: [{ type: 'text', text: JSON.stringify(value) }] });
  const show = async (args, results) => {
    const callMCPTool = async (tool) => results[tool];
    const { stdout, stderr } = await runAftCommand(args, { callMCPTool });
    return stdout + stderr;
  };
  assert.match(
    await show(['talk', 'discover'], { talk_discover: answer({ entities: [{ object: name, type: 'AFPServer', address: '1.2.3' }] }) }),
    /^Evil\?\[2J\?31m /m,
  );
  assert.equal(
    await show(['talk', 'discover'], { talk_discover: answer({ error: `No ${name}` }, true) }),
    'aft: No Evil?[2J?31m\n',
  );
  // A file's own contents stay as they are.
  assert.equal(
    await show(['afp', 'cat', 'Mac', 'HD', '/a'], {
      afp_connect: answer({ session_id: 's' }),
      afp_read_file: answer({ content: `${name}\n`, encoding: 'utf8', bytes_returned: 9, total_bytes: 9 }),
    }),
    `${name}\n`,
  );
});
