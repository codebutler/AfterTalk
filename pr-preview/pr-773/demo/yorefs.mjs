// yorefs.mjs
// Lightweight YoreFS virtual filesystem & mount table for the AfterTalk `/demo/` web app.
//
// Design inspired by Yore's `mount-table.ts` & `iso-mount.ts`:
// 1. Root & local persisted filesystem shares `wasi-shim.js` (backed by IndexedDB via
//    `persistence.mjs`), so files written in Terminal under `/home/aftertalk/...` persist
//    across reloads and are immediately visible to `AfterTalkGUI.wasm`.
// 2. Mount table (`/Volumes/<VolumeName>`) resolves longest-prefix mounted backends,
//    synthesizes parent directories (`/Volumes`), and dispatches unified POSIX-style
//    operations (`stat`, `readdir`, `readFile`, `writeFile`, `mkdir`, `rm`, `cp`, `mv`)
//    seamlessly across local persisted storage and live Classic Mac AFP mounts!
// 3. `createAFPMountBackend` talks live to AfterTalk's WASI AFP bridge (`callMCPTool`)
//    so any Classic Mac AFP volume (or `AfterTalk Shared`) can be mounted live.

const textEncoder = new TextEncoder();
const textDecoder = new TextDecoder();

// Where the local filesystem keeps the parts of a Classic Mac file beside its data fork, as
// `WASIVFSVolume.swift` and macOS do.
const FINDER_INFO_XATTR = 'com.apple.FinderInfo';
const RESOURCE_FORK_XATTR = 'com.apple.ResourceFork';

function makeFsError(code, message) {
  const err = new Error(message);
  err.code = code;
  return err;
}

/**
 * Normalizes a POSIX path, resolving `.`, `..`, duplicate slashes, and leading `~`.
 * White space stays: a Classic Mac name may start or end with it, as `Icon\\r` does.
 *
 * @param {string} rawPath
 * @param {string} [cwd='/']
 * @param {string} [home='/home/aftertalk']
 */
export function normalizePath(rawPath, cwd = '/', home = '/home/aftertalk') {
  let input = String(rawPath ?? '');
  if (!input) return normalizePath(cwd, '/', home);
  if (input === '~') {
    input = home;
  } else if (input.startsWith('~/')) {
    input = `${home}/${input.slice(2)}`;
  } else if (!input.startsWith('/')) {
    const base = cwd && cwd.startsWith('/') ? cwd : '/';
    input = base === '/' ? `/${input}` : `${base}/${input}`;
  }
  const parts = [];
  for (const seg of input.split('/')) {
    if (!seg || seg === '.') continue;
    if (seg === '..') {
      parts.pop();
    } else {
      parts.push(seg);
    }
  }
  return '/' + parts.join('/');
}

export function dirname(absPath) {
  const norm = normalizePath(absPath);
  const idx = norm.lastIndexOf('/');
  return idx <= 0 ? '/' : norm.slice(0, idx);
}

export function basename(absPath) {
  const norm = normalizePath(absPath);
  if (norm === '/') return '/';
  const idx = norm.lastIndexOf('/');
  return norm.slice(idx + 1);
}

export function joinPath(base, name) {
  const normBase = normalizePath(base);
  const cleanName = String(name || '').replace(/^\/+/, '');
  if (!cleanName) return normBase;
  return normBase === '/' ? `/${cleanName}` : `${normBase}/${cleanName}`;
}

/**
 * Whether `name` can be one item of a folder. Anything else, which only a faulty or hostile server lists,
 * would lead a copy out of the folder it goes to.
 */
export function isFileName(name) {
  return typeof name === 'string' && name !== '' && name !== '.' && name !== '..' && !/[/\0]/.test(name);
}

export function sanitizeMountName(rawName, fallback = 'Volume') {
  const cleaned = String(rawName || '')
    .replace(/[/\\\0]/g, '_')
    .trim()
    .slice(0, 64);
  if (!cleaned || cleaned === '.' || cleaned === '..') return fallback;
  return cleaned;
}

function bytesToBase64(bytes) {
  const u8 = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes);
  if (typeof Buffer !== 'undefined') {
    return Buffer.from(u8.buffer, u8.byteOffset, u8.byteLength).toString('base64');
  }
  let binary = '';
  const chunk = 0x8000;
  for (let i = 0; i < u8.length; i += chunk) {
    binary += String.fromCharCode(...u8.subarray(i, Math.min(u8.length, i + chunk)));
  }
  return btoa(binary);
}

function base64ToBytes(b64) {
  const str = String(b64 || '');
  if (!str) return new Uint8Array(0);
  if (typeof Buffer !== 'undefined') {
    const buf = Buffer.from(str, 'base64');
    return new Uint8Array(buf.buffer, buf.byteOffset, buf.byteLength);
  }
  const binary = atob(str);
  const out = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) {
    out[i] = binary.charCodeAt(i);
  }
  return out;
}

/**
 * Extracts and parses the JSON payload from a WASI MCP tool result envelope.
 * Throws a descriptive Error when `res.isError` is true.
 */
export function parseMCPResult(res, contextLabel = 'MCP tool') {
  if (!res) throw new Error(`${contextLabel} returned an empty response.`);
  const textBlock = (res.content || []).find((c) => c?.type === 'text' && typeof c.text === 'string');
  let parsed = null;
  if (textBlock?.text) {
    try {
      parsed = JSON.parse(textBlock.text);
    } catch {
      parsed = { raw: textBlock.text };
    }
  }
  if (res.isError) {
    const msg = parsed?.error || textBlock?.text || `${contextLabel} failed.`;
    throw new Error(String(msg));
  }
  return parsed ?? {};
}

/**
 * Wraps `wasi-shim.js`'s in-memory VFS as a YoreFS root backend so Terminal
 * operations share the exact persisted filesystem with `AfterTalkGUI.wasm`
 * and IndexedDB (`persistence.mjs`).
 *
 * @param {object} wasi - Instance returned by `createWasiShim()`
 */
export function createWasiVfsBackend(wasi) {
  if (!wasi) throw new Error('createWasiVfsBackend requires a wasi-shim instance.');

  return {
    name: 'wasi-vfs',
    readOnly: false,
    async stat(subPath) {
      const norm = normalizePath(subPath);
      const st = wasi.stat(norm);
      if (!st) return null;
      return {
        name: basename(norm),
        type: st.type,
        size: st.size,
        mtimeMs: st.mtimeMs,
        readOnly: false,
      };
    },
    async list(subPath) {
      const norm = normalizePath(subPath);
      const entries = wasi.listDir(norm);
      if (!entries) throw makeFsError('ENOENT', `No such directory: ${norm}`);
      return entries.map((e) => ({
        name: e.name,
        type: e.type,
        size: e.size,
        mtimeMs: e.mtimeMs,
        readOnly: false,
      }));
    },
    async readFile(subPath) {
      const norm = normalizePath(subPath);
      const st = wasi.stat(norm);
      if (!st) throw makeFsError('ENOENT', `No such file: ${norm}`);
      if (st.type === 'dir') throw makeFsError('EISDIR', `Is a directory: ${norm}`);
      return wasi.readFile(norm) || new Uint8Array(0);
    },
    async writeFile(subPath, bytes, macMetadata = null, { isPartial = false } = {}) {
      const norm = normalizePath(subPath);
      wasi.writeFile(norm, bytes, { isPartial });
      if (!macMetadata) return;
      for (const [name, value] of [
        [FINDER_INFO_XATTR, macMetadata.finderInfo],
        [RESOURCE_FORK_XATTR, macMetadata.resourceFork],
      ]) {
        if (value?.byteLength > 0) {
          if (!wasi.setXattr(norm, name, value)) throw makeFsError('EIO', `Failed to set '${name}' on '${norm}'`);
        } else {
          wasi.removeXattr(norm, name);
        }
      }
    },
    /** Finder information and resource fork of a file, for a copy that keeps them. */
    async readMacMetadata(subPath) {
      const norm = normalizePath(subPath);
      return {
        finderInfo: wasi.getXattr(norm, FINDER_INFO_XATTR) || new Uint8Array(0),
        resourceFork: wasi.getXattr(norm, RESOURCE_FORK_XATTR) || new Uint8Array(0),
      };
    },
    async mkdir(subPath, opts = {}) {
      const norm = normalizePath(subPath);
      wasi.mkdir(norm, opts);
      if (opts.finderInfo?.byteLength > 0 && !wasi.setXattr(norm, FINDER_INFO_XATTR, opts.finderInfo)) {
        throw makeFsError('EIO', `Failed to set '${FINDER_INFO_XATTR}' on '${norm}'`);
      }
    },
    async remove(subPath, opts = {}) {
      const norm = normalizePath(subPath);
      const st = wasi.stat(norm);
      if (!st) throw makeFsError('ENOENT', `No such file or directory: ${norm}`);
      if (st.type === 'dir') {
        wasi.rmdir(norm, { recursive: Boolean(opts.recursive) });
      } else {
        wasi.unlink(norm);
      }
    },
    async rename(srcSub, dstSub) {
      wasi.rename(normalizePath(srcSub), normalizePath(dstSub));
      return true;
    },
    async setModifiedAt(subPath, ms) {
      const norm = normalizePath(subPath);
      if (!wasi.setModifiedAt(norm, ms)) throw makeFsError('ENOENT', `No such file or directory: ${norm}`);
    },
    async getXattr(subPath, name) {
      const norm = normalizePath(subPath);
      if (!wasi.stat(norm)) throw makeFsError('ENOENT', `No such file or directory: ${norm}`);
      return wasi.getXattr(norm, name);
    },
    async setXattr(subPath, name, bytes) {
      const norm = normalizePath(subPath);
      if (!wasi.stat(norm)) throw makeFsError('ENOENT', `No such file or directory: ${norm}`);
      const ok = wasi.setXattr(norm, name, bytes);
      if (!ok) throw makeFsError('EINVAL', `Failed to set xattr '${name}' on '${norm}'`);
    },
    async removeXattr(subPath, name) {
      const norm = normalizePath(subPath);
      if (!wasi.stat(norm)) throw makeFsError('ENOENT', `No such file or directory: ${norm}`);
      const ok = wasi.removeXattr(norm, name);
      if (!ok) throw makeFsError('ENOATTR', `No such xattr: ${name}`);
    },
    async listXattr(subPath) {
      const norm = normalizePath(subPath);
      const list = wasi.listXattr(norm);
      if (list === null) throw makeFsError('ENOENT', `No such file or directory: ${norm}`);
      return list;
    },
  };
}

/**
 * Creates a live AFP Volume Backend talking to AfterTalk's WASI AFP bridge
 * (`callMCPTool` -> `WASIMCPBridge.swift` -> live EtherTalk Phase 2 `AFPSession`).
 *
 * @param {object} opts
 * @param {(name: string, args: object, opts?: object) => Promise<object>} opts.callMCPTool
 * @param {string} opts.server - AppleTalk NBP name (`Quadra 650`, `AfterTalk`), `net.node`, or `net.node.sock`
 * @param {string} opts.volume - AFP volume name (`AfterTalk Shared`, `Macintosh HD`, etc.)
 * @param {string} [opts.username]
 * @param {string} [opts.password]
 * @param {string} [opts.volumePassword] the password of the volume itself
 * @param {boolean} [opts.isGuest]
 * @param {boolean} [opts.readOnly=false]
 */
export async function createAFPMountBackend({
  callMCPTool,
  server,
  serverName = '',
  volume,
  username = '',
  password = '',
  volumePassword = '',
  isGuest = true,
  readOnly = false,
}) {
  if (typeof callMCPTool !== 'function') {
    throw new Error('createAFPMountBackend requires callMCPTool(name, args).');
  }
  if (!server) throw new Error('AFP server target is required.');

  const invoke = (tool, args) => callMCPTool(tool, args, { clientName: 'YoreFS' });
  const credentials = (!isGuest && username)
    ? { mode: 'registered', username, password: password || '' }
    : { mode: 'guest' };

  const connectArgs = {
    server,
    read_only: Boolean(readOnly),
    credentials,
  };
  if (serverName) connectArgs.server_name = serverName;
  if (volume) connectArgs.volume = volume;
  const volumeArgs = volumePassword ? { volume_password: String(volumePassword) } : {};
  Object.assign(connectArgs, volumeArgs);

  const connected = parseMCPResult(await invoke('afp_connect', connectArgs), 'afp_connect');
  const sessionId = connected.session_id;
  if (!sessionId) {
    throw new Error(`AFP connect to '${server}' did not return a session_id.`);
  }

  let resolvedVolume = connected.opened_volume || volume || connected.volumes?.[0]?.name || '';
  if (!resolvedVolume) {
    await invoke('afp_disconnect', { session_id: sessionId }).catch(() => {});
    throw new Error(`No AFP volumes available on '${connected.server_name || server}'.`);
  }

  // Ensure the volume is opened if not already opened during connect
  if (!connected.opened_volume) {
    try {
      parseMCPResult(
        await invoke('afp_volumes', { session_id: sessionId, action: 'open', volume: resolvedVolume, ...volumeArgs }),
        'afp_volumes(open)',
      );
    } catch (err) {
      await invoke('afp_disconnect', { session_id: sessionId }).catch(() => {});
      throw err;
    }
  }

  let totalBytes = 0;
  let freeBytes = 0;
  let volumeReadOnly = Boolean(readOnly || connected.read_only);
  try {
    const stats = parseMCPResult(
      await invoke('afp_volumes', { session_id: sessionId, action: 'stats', volume: resolvedVolume }),
      'afp_volumes(stats)',
    );
    totalBytes = Number(stats.total_bytes || 0);
    freeBytes = Number(stats.free_bytes || 0);
    if (stats.read_only) volumeReadOnly = true;
  } catch {
    // Non-fatal: some classic AFP servers omit optional volume stat fields.
  }

  let disposed = false;
  const assertOpen = () => {
    if (disposed) throw makeFsError('ENODEV', `AFP volume '${resolvedVolume}' has been unmounted.`);
  };
  const assertWritable = () => {
    assertOpen();
    if (volumeReadOnly) throw makeFsError('EROFS', `Read-only AFP volume: '${resolvedVolume}'`);
  };

  /** Reads a whole fork (`data` or `resource`) in parts of at most 512 KB. */
  async function readFork(norm, fork) {
    const chunks = [];
    let offset = 0;
    let total = null;
    while (true) {
      const res = parseMCPResult(
        await invoke('afp_read_file', {
          session_id: sessionId,
          volume: resolvedVolume,
          path: norm,
          fork,
          encoding: 'base64',
          offset,
          length: 512 * 1024,
        }),
        'afp_read_file',
      );
      const part = base64ToBytes(res.content || '');
      chunks.push(part);
      offset += part.byteLength;
      if (typeof res.total_bytes === 'number') total = res.total_bytes;
      if (part.byteLength === 0 || total === null || offset >= total) break;
    }
    if (total !== null && offset < total) {
      throw makeFsError('EIO', `Only ${offset} of ${total} bytes of '${norm}' could be read.`);
    }

    if (chunks.length === 1) return chunks[0];
    const combined = new Uint8Array(offset);
    let pos = 0;
    for (const c of chunks) {
      combined.set(c, pos);
      pos += c.byteLength;
    }
    return combined;
  }

  function mapEntry(raw) {
    return {
      nodeID: Number(raw?.node_id || 0),
      // A Mac name may contain "/", which a path here writes as ":" (`AFPPath.names(inTyped:)` in Swift).
      name: String(raw?.name || '').replaceAll('/', ':'),
      type: raw?.is_directory ? 'dir' : 'file',
      size: Number(raw?.data_fork_length || 0),
      resourceForkSize: Number(raw?.resource_fork_length || 0),
      fileType: raw?.file_type || null,
      creator: raw?.creator || null,
      isInvisible: Boolean(raw?.is_invisible),
      mtimeMs: typeof raw?.modified_timestamp === 'number'
        ? Math.round(raw.modified_timestamp * 1000)
        : 0,
      readOnly: volumeReadOnly,
    };
  }

  const backend = {
    name: `afp://${connected.server_name || server}/${resolvedVolume}`,
    kind: 'afp',
    sessionId,
    serverName: connected.server_name || server,
    address: connected.address || '',
    volumeName: resolvedVolume,
    readOnly: volumeReadOnly,
    totalBytes,
    freeBytes,

    async stat(subPath) {
      assertOpen();
      const norm = normalizePath(subPath);
      if (norm === '/') {
        return {
          name: resolvedVolume,
          type: 'dir',
          size: 0,
          mtimeMs: Date.now(),
          readOnly: volumeReadOnly,
          totalBytes,
          freeBytes,
        };
      }
      try {
        const res = parseMCPResult(
          await invoke('afp_stat', { session_id: sessionId, volume: resolvedVolume, path: norm }),
          'afp_stat',
        );
        return res.entry ? mapEntry(res.entry) : null;
      } catch (err) {
        const msg = String(err?.message || '').toLowerCase();
        if (msg.includes('not found') || msg.includes('objectnotfound') || msg.includes('-5018') || msg.includes('no such')) {
          return null;
        }
        throw err;
      }
    },

    async list(subPath, { includeHidden = false } = {}) {
      assertOpen();
      const norm = normalizePath(subPath);
      const res = parseMCPResult(
        await invoke('afp_ls', {
          session_id: sessionId,
          volume: resolvedVolume,
          path: norm,
          include_hidden: includeHidden,
        }),
        'afp_ls',
      );
      return (res.entries || []).map(mapEntry).filter((e) => isFileName(e.name)).sort((a, b) => a.name.localeCompare(b.name));
    },

    async readFile(subPath) {
      assertOpen();
      const norm = normalizePath(subPath);
      if (norm === '/') throw makeFsError('EISDIR', `Is a directory: ${norm}`);

      return readFork(norm, 'data');
    },

    /** Finder information and resource fork of a file, for a copy that keeps them. */
    async readMacMetadata(subPath) {
      assertOpen();
      const norm = normalizePath(subPath);
      const res = parseMCPResult(
        await invoke('afp_stat', { session_id: sessionId, volume: resolvedVolume, path: norm }),
        'afp_stat',
      );
      return {
        finderInfo: base64ToBytes(res.finder_info),
        resourceFork: Number(res.entry?.resource_fork_length || 0) > 0
          ? await readFork(norm, 'resource')
          : new Uint8Array(0),
      };
    },

    async writeFile(subPath, bytes, macMetadata = null) {
      assertWritable();
      const norm = normalizePath(subPath);
      if (norm === '/') throw makeFsError('EISDIR', `Is a directory: ${norm}`);
      const b64 = bytesToBase64(bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes));
      const args = {
        session_id: sessionId,
        volume: resolvedVolume,
        path: norm,
        content: b64,
        encoding: 'base64',
        overwrite: true,
      };
      if (macMetadata) {
        // Without these, a file that is replaced keeps its own. Empty text removes the resource fork.
        const { finderInfo, resourceFork } = macMetadata;
        args.finder_info = bytesToBase64(finderInfo?.byteLength > 0 ? finderInfo : new Uint8Array(32));
        args.resource_fork = resourceFork?.byteLength > 0 ? bytesToBase64(resourceFork) : '';
      }
      parseMCPResult(await invoke('afp_write_file', args), 'afp_write_file');
    },

    async mkdir(subPath, opts = {}) {
      assertWritable();
      const norm = normalizePath(subPath);
      parseMCPResult(
        await invoke('afp_manage_entry', {
          session_id: sessionId,
          volume: resolvedVolume,
          action: 'mkdir',
          path: norm,
          ...(opts.finderInfo?.byteLength > 0 ? { finder_info: bytesToBase64(opts.finderInfo) } : {}),
        }),
        'afp_manage_entry(mkdir)',
      );
    },

    async remove(subPath, opts = {}) {
      assertWritable();
      const norm = normalizePath(subPath);
      if (norm === '/') throw makeFsError('EBUSY', 'Cannot remove AFP volume root.');
      if (opts.recursive) {
        const st = await this.stat(norm);
        if (st?.type === 'dir') {
          // Invisible items too, else the server refuses to delete the folder.
          const children = await this.list(norm, { includeHidden: true });
          for (const child of children) {
            await this.remove(joinPath(norm, child.name), { recursive: true });
          }
        }
      }
      parseMCPResult(
        await invoke('afp_manage_entry', {
          session_id: sessionId,
          volume: resolvedVolume,
          action: 'delete',
          path: norm,
        }),
        'afp_manage_entry(delete)',
      );
    },

    /** AFP never replaces an existing item, see `YoreFS.rename()`. */
    renameReplaces: false,

    async rename(srcSub, dstSub) {
      assertWritable();
      const src = normalizePath(srcSub);
      const dst = normalizePath(dstSub);
      // Within a folder FPRename does it, between folders FPMoveAndRename (*Inside AppleTalk, 2nd Ed.*,
      // Ch. 13). Both leave the resource fork, Finder information and dates alone.
      const sameFolder = dirname(src) === dirname(dst);
      const action = sameFolder ? 'rename' : 'move';
      parseMCPResult(
        await invoke('afp_manage_entry', {
          session_id: sessionId,
          volume: resolvedVolume,
          action,
          path: src,
          destination: sameFolder ? basename(dst) : dst,
        }),
        `afp_manage_entry(${action})`,
      );
      return true;
    },

    async dispose() {
      if (disposed) return;
      disposed = true;
      await invoke('afp_disconnect', { session_id: sessionId }).catch(() => {});
    },
  };

  return backend;
}

/**
 * Copies one file from one backend to another with its Finder information and resource fork. Fails
 * when the destination can't hold them, so that a move never deletes the only copy of a Classic Mac
 * application.
 *
 * @param {{ backend: object, subPath: string }} from
 * @param {{ backend: object, subPath: string, mount?: object }} to
 * @param {{ from: string, to: string }} names - Both paths as the user knows them, for messages
 * @returns {Promise<number>} Size of the data fork
 */
export async function copyMacFile(from, to, names) {
  if (to.mount?.meta?.readOnly || to.backend.readOnly) {
    throw makeFsError('EROFS', `Read-only filesystem: ${names.to}`);
  }
  const metadata = await from.backend.readMacMetadata?.(from.subPath) ?? null;
  const hasMetadata = metadata?.resourceFork?.byteLength > 0
    || Boolean(metadata?.finderInfo?.some((byte) => byte !== 0));
  if (hasMetadata && typeof to.backend.readMacMetadata !== 'function') {
    throw makeFsError('ENOTSUP', `'${names.to}' can't hold the resource fork and file type of '${names.from}'.`);
  }
  const data = await from.backend.readFile(from.subPath);
  if (typeof to.backend.writeFile !== 'function') throw makeFsError('EROFS', `Backend is read-only: ${names.to}`);
  await to.backend.writeFile(to.subPath, data, metadata);
  return data.byteLength;
}

/**
 * Lightweight virtual filesystem & mount table unifying AfterTalk's persisted
 * WASI VFS (`/`, `/home/aftertalk`, `/tmp`) with live mounted AFP volumes
 * (`/Volumes/<VolumeName>`).
 */
export class YoreFS {
  /**
   * @param {object} opts
   * @param {object} opts.rootBackend - Root filesystem backend (e.g. `createWasiVfsBackend(wasi)`)
   * @param {string} [opts.home='/home/aftertalk']
   * @param {(mounts: Array<object>) => void} [opts.onMountChange]
   */
  constructor({ rootBackend, home = '/home/aftertalk', onMountChange = null } = {}) {
    if (!rootBackend) throw new Error('YoreFS requires a rootBackend.');
    this.rootBackend = rootBackend;
    this.home = normalizePath(home);
    this._mounts = new Map(); // normalized mountPath -> MountRecord
    this._mountCredentials = new Map(); // normalized mountPath -> { username, password, isGuest } (never serialized)
    this._listeners = new Set();
    this._beforeUnmount = new Set();
    if (typeof onMountChange === 'function') {
      this._listeners.add(onMountChange);
    }
  }

  onMountChange(fn) {
    if (typeof fn !== 'function') return () => {};
    this._listeners.add(fn);
    return () => this._listeners.delete(fn);
  }

  /**
   * Calls `fn(mountPath)` before a volume is unmounted. When it fails, the volume stays mounted.
   * Returns a function that stops this.
   */
  onBeforeUnmount(fn) {
    this._beforeUnmount.add(fn);
    return () => this._beforeUnmount.delete(fn);
  }

  _notifyMounts() {
    const snapshot = this.listMounts();
    for (const fn of this._listeners) {
      try { fn(snapshot); } catch {}
    }
  }

  /**
   * Mounts `backend` at `mountPath` (typically `/Volumes/<VolumeName>`).
   */
  mount(mountPath, backend, meta = {}) {
    const norm = normalizePath(mountPath);
    if (norm === '/') {
      throw makeFsError('EINVAL', "Cannot mount over root '/'.");
    }
    if (!backend || typeof backend.list !== 'function' || typeof backend.stat !== 'function') {
      throw makeFsError('EINVAL', 'Mount backend must implement list() and stat().');
    }
    if (this._mounts.has(norm)) {
      throw makeFsError('EEXIST', `A volume is already mounted at '${norm}'.`);
    }

    const { credentials, ...publicMeta } = meta || {};
    const hasRegisteredCredentials = Boolean(
      credentials && ((!credentials.isGuest && credentials.username) || credentials.volumePassword),
    );
    const record = {
      path: norm,
      backend,
      mountedAt: Date.now(),
      meta: {
        kind: publicMeta.kind || backend.kind || 'custom',
        server: publicMeta.server || backend.serverName || '',
        address: publicMeta.address || backend.address || '',
        volume: publicMeta.volume || backend.volumeName || basename(norm),
        sourceURL: publicMeta.sourceURL || backend.name || norm,
        readOnly: Boolean(publicMeta.readOnly ?? backend.readOnly),
        totalBytes: Number(publicMeta.totalBytes ?? backend.totalBytes ?? 0),
        freeBytes: Number(publicMeta.freeBytes ?? backend.freeBytes ?? 0),
        hasRegisteredCredentials,
        ...publicMeta,
      },
    };
    this._mounts.set(norm, record);
    if (credentials) {
      this._mountCredentials.set(norm, {
        username: String(credentials.username || ''),
        password: String(credentials.password || ''),
        volumePassword: String(credentials.volumePassword || ''),
        isGuest: credentials.isGuest !== false,
      });
    }
    this._notifyMounts();
    return this._publicMountRecord(record);
  }

  /**
   * Returns non-serialized credentials captured when mounting `mountPath` (for
   * opening the same mounted AFP share in AfterTalk's Platinum Finder window).
   */
  getMountCredentials(mountPath) {
    const norm = normalizePath(mountPath);
    const creds = this._mountCredentials.get(norm);
    return creds ? { ...creds } : { username: '', password: '', volumePassword: '', isGuest: true };
  }

  /**
   * Unmounts the backend at `mountPath`, invoking `backend.dispose?.()`. Fails when something that was written
   * to it can't be stored, unless `force`.
   */
  async unmount(mountPath, { force = false } = {}) {
    const norm = normalizePath(mountPath);
    const rec = this._mounts.get(norm);
    if (!rec) return false;
    if (!force) {
      for (const fn of this._beforeUnmount) await fn(norm);
      if (this._mounts.get(norm) !== rec) return false;
    }
    this._mounts.delete(norm);
    this._mountCredentials.delete(norm);
    try {
      await rec.backend.dispose?.();
    } catch {}
    this._notifyMounts();
    return true;
  }

  async unmountAll() {
    for (const path of Array.from(this._mounts.keys())) {
      await this.unmount(path, { force: true });
    }
  }

  _publicMountRecord(rec) {
    return {
      path: rec.path,
      kind: rec.meta.kind,
      server: rec.meta.server,
      address: rec.meta.address,
      volume: rec.meta.volume,
      sourceURL: rec.meta.sourceURL,
      readOnly: Boolean(rec.meta.readOnly),
      totalBytes: Number(rec.meta.totalBytes || 0),
      freeBytes: Number(rec.meta.freeBytes || 0),
      mountedAt: rec.mountedAt,
      meta: { ...rec.meta },
    };
  }

  listMounts() {
    return Array.from(this._mounts.values())
      .sort((a, b) => a.path.localeCompare(b.path))
      .map((r) => this._publicMountRecord(r));
  }

  /**
   * Finds an unused mount path under `base` (default `/Volumes`), appending
   * ` 2`, ` 3`, etc. if a volume with the same name is already mounted.
   */
  freeMountPath(volumeName, base = '/Volumes') {
    const clean = sanitizeMountName(volumeName, 'Volume');
    const normBase = normalizePath(base);
    let candidate = joinPath(normBase, clean);
    let n = 2;
    while (this._mounts.has(candidate)) {
      candidate = joinPath(normBase, `${clean} ${n++}`);
    }
    return candidate;
  }

  /**
   * Longest-prefix mount table lookup.
   */
  resolveMount(absPath) {
    const norm = normalizePath(absPath);
    let best = null;
    for (const rec of this._mounts.values()) {
      if (norm === rec.path || norm.startsWith(rec.path + '/')) {
        if (!best || rec.path.length > best.path.length) {
          best = rec;
        }
      }
    }
    if (best) {
      const sub = norm === best.path ? '/' : norm.slice(best.path.length);
      return { mount: best, backend: best.backend, mountPath: best.path, subPath: sub || '/' };
    }
    return { mount: null, backend: this.rootBackend, mountPath: '/', subPath: norm };
  }

  _childMountsOf(dirPath) {
    const norm = normalizePath(dirPath);
    const prefix = norm === '/' ? '/' : norm + '/';
    const direct = new Map();
    for (const rec of this._mounts.values()) {
      if (!rec.path.startsWith(prefix)) continue;
      const rest = rec.path.slice(prefix.length);
      const slash = rest.indexOf('/');
      if (slash === -1) {
        direct.set(rest, {
          name: rest,
          type: 'dir',
          size: 0,
          mtimeMs: rec.mountedAt,
          readOnly: Boolean(rec.meta.readOnly),
          isMount: true,
          mountPath: rec.path,
          mountMeta: { ...rec.meta },
        });
      } else {
        const topSeg = rest.slice(0, slash);
        if (!direct.has(topSeg)) {
          direct.set(topSeg, {
            name: topSeg,
            type: 'dir',
            size: 0,
            mtimeMs: rec.mountedAt,
            readOnly: false,
            isMount: false,
            isSyntheticMountParent: true,
          });
        }
      }
    }
    return direct;
  }

  _hasDescendantMount(dirPath) {
    const norm = normalizePath(dirPath);
    const prefix = norm === '/' ? '/' : norm + '/';
    for (const mountPath of this._mounts.keys()) {
      if (mountPath.startsWith(prefix)) return true;
    }
    return false;
  }

  async stat(rawPath, cwd = '/') {
    const norm = normalizePath(rawPath, cwd, this.home);
    const { mount, backend, mountPath, subPath } = this.resolveMount(norm);
    const st = await backend.stat(subPath);
    if (st) {
      return {
        ...st,
        name: norm === '/' ? '/' : basename(norm),
        path: norm,
        mountPath,
        isMount: Boolean(mount && subPath === '/'),
        readOnly: Boolean(st.readOnly || mount?.meta?.readOnly),
        mountMeta: mount ? { ...mount.meta } : null,
      };
    }
    if (!mount && this._hasDescendantMount(norm)) {
      return {
        name: norm === '/' ? '/' : basename(norm),
        path: norm,
        type: 'dir',
        size: 0,
        mtimeMs: Date.now(),
        mountPath: '/',
        isMount: false,
        readOnly: false,
        mountMeta: null,
      };
    }
    return null;
  }

  async readdir(rawPath, cwd = '/', options = {}) {
    const norm = normalizePath(rawPath, cwd, this.home);
    const { mount, backend, subPath } = this.resolveMount(norm);
    const merged = new Map();

    let listed = false;
    try {
      const entries = await backend.list(subPath, options);
      listed = true;
      for (const entry of entries || []) {
        if (!isFileName(entry?.name)) continue;
        merged.set(entry.name, {
          ...entry,
          path: joinPath(norm, entry.name),
          isMount: false,
        });
      }
    } catch (err) {
      if (mount || !this._hasDescendantMount(norm)) {
        throw err;
      }
    }

    const childMounts = this._childMountsOf(norm);
    for (const [name, mountEntry] of childMounts.entries()) {
      if (mountEntry.isMount || !merged.has(name)) {
        merged.set(name, {
          ...mountEntry,
          path: joinPath(norm, name),
        });
      }
    }

    if (!listed && childMounts.size === 0) {
      throw makeFsError('ENOENT', `No such directory: ${norm}`);
    }

    return Array.from(merged.values()).sort((a, b) => a.name.localeCompare(b.name));
  }

  async readFile(rawPath, cwd = '/') {
    const norm = normalizePath(rawPath, cwd, this.home);
    const { backend, subPath } = this.resolveMount(norm);
    if (typeof backend.readFile !== 'function') {
      throw makeFsError('ENOSYS', `Backend does not support readFile: ${norm}`);
    }
    return backend.readFile(subPath);
  }

  async readText(rawPath, cwd = '/') {
    const bytes = await this.readFile(rawPath, cwd);
    return textDecoder.decode(bytes);
  }

  /** `isPartial` tells that a program still writes the file, and that the rest will follow. */
  async writeFile(rawPath, data, cwd = '/', { isPartial = false } = {}) {
    const norm = normalizePath(rawPath, cwd, this.home);
    const { mount, backend, subPath } = this.resolveMount(norm);
    if (mount?.meta?.readOnly || backend.readOnly) {
      throw makeFsError('EROFS', `Read-only filesystem: ${norm}`);
    }
    if (typeof backend.writeFile !== 'function') {
      throw makeFsError('EROFS', `Backend is read-only: ${norm}`);
    }
    const bytes = typeof data === 'string'
      ? textEncoder.encode(data)
      : (data instanceof Uint8Array ? data : new Uint8Array(data));
    await backend.writeFile(subPath, bytes, null, { isPartial });
  }

  async appendFile(rawPath, data, cwd = '/') {
    const norm = normalizePath(rawPath, cwd, this.home);
    const addBytes = typeof data === 'string'
      ? textEncoder.encode(data)
      : (data instanceof Uint8Array ? data : new Uint8Array(data));
    let existing = new Uint8Array(0);
    const st = await this.stat(norm);
    if (st) {
      if (st.type === 'dir') throw makeFsError('EISDIR', `Is a directory: ${norm}`);
      existing = await this.readFile(norm);
    }
    const combined = new Uint8Array(existing.byteLength + addBytes.byteLength);
    combined.set(existing, 0);
    combined.set(addBytes, existing.byteLength);
    await this.writeFile(norm, combined);
  }

  async mkdir(rawPath, { recursive = false } = {}, cwd = '/') {
    const norm = normalizePath(rawPath, cwd, this.home);
    const { mount, backend, subPath } = this.resolveMount(norm);
    if (mount?.meta?.readOnly || backend.readOnly) {
      throw makeFsError('EROFS', `Read-only filesystem: ${norm}`);
    }
    if (typeof backend.mkdir !== 'function') {
      throw makeFsError('EROFS', `Backend does not support mkdir: ${norm}`);
    }
    if (recursive && mount) {
      // Create intermediate directories step-by-step on remote mounts (AFP)
      const parts = subPath.split('/').filter(Boolean);
      let accum = '';
      for (const seg of parts) {
        accum += `/${seg}`;
        const st = await backend.stat(accum);
        if (!st) {
          await backend.mkdir(accum, { recursive: false });
        } else if (st.type !== 'dir') {
          throw makeFsError('EEXIST', `File exists and is not a directory: ${joinPath(mount.path, accum)}`);
        }
      }
      return;
    }
    await backend.mkdir(subPath, { recursive });
  }

  async rm(rawPath, { recursive = false } = {}, cwd = '/') {
    const norm = normalizePath(rawPath, cwd, this.home);
    if (norm === '/') throw makeFsError('EBUSY', "Cannot remove '/'.");
    if (this._mounts.has(norm)) {
      throw makeFsError('EBUSY', `'${norm}' is a mounted volume. Use 'umount ${norm}' instead.`);
    }
    if (this._hasDescendantMount(norm)) {
      throw makeFsError('EBUSY', `'${norm}' contains active mount points. Unmount them first.`);
    }
    const { mount, backend, subPath } = this.resolveMount(norm);
    if (mount?.meta?.readOnly || backend.readOnly) {
      throw makeFsError('EROFS', `Read-only filesystem: ${norm}`);
    }
    if (typeof backend.remove !== 'function') {
      throw makeFsError('EROFS', `Backend does not support remove: ${norm}`);
    }
    await backend.remove(subPath, { recursive });
  }

  /**
   * Copies a file or directory across any combination of local VFS and mounted AFP volumes.
   */
  async cp(rawSrc, rawDst, { recursive = false } = {}, cwd = '/') {
    const src = normalizePath(rawSrc, cwd, this.home);
    let dst = normalizePath(rawDst, cwd, this.home);

    const srcStat = await this.stat(src);
    if (!srcStat) throw makeFsError('ENOENT', `No such file or directory: ${src}`);

    const dstStat = await this.stat(dst);
    if (dstStat?.type === 'dir') {
      dst = joinPath(dst, basename(src));
    }

    if (srcStat.type === 'dir') {
      if (!recursive) {
        throw makeFsError('EISDIR', `cp: '${src}' is a directory (not copied; pass -r)`);
      }
      if (dst === src || dst.startsWith(src + '/')) {
        throw makeFsError('EINVAL', `cp: cannot copy directory '${src}' into itself ('${dst}')`);
      }
      await this._copyTree(src, dst, srcStat);
      return dst;
    }

    if (dst === src) throw makeFsError('EINVAL', `cp: '${src}' and '${dst}' are the same file`);
    await this._copyFile(src, dst);
    return dst;
  }

  /** Copies one file with its Finder information and resource fork, see `copyMacFile()`. */
  async _copyFile(src, dst) {
    await copyMacFile(this.resolveMount(src), this.resolveMount(dst), { from: src, to: dst });
  }

  /**
   * Gives the copy `dst` of `src`, which has the same data, its Finder information and resource fork.
   * Fails when it can't hold them.
   */
  async copyMacMetadata(src, dst, { isFolder = false } = {}) {
    if (!await this.stat(src) || !await this.stat(dst)) return; // It could not be copied.
    const metadataOf = async (path) => {
      const { backend, subPath } = this.resolveMount(path);
      return await backend.readMacMetadata?.(subPath) ?? {};
    };
    const { finderInfo, resourceFork } = await metadataOf(src);
    const hasFinderInfo = Boolean(finderInfo?.some((byte) => byte !== 0));
    if (isFolder) {
      if (hasFinderInfo) await this.setXattr(dst, FINDER_INFO_XATTR, finderInfo);
      return;
    }
    // The data is stored again with them, so not when there is nothing to keep or to replace.
    if (hasFinderInfo || resourceFork?.byteLength > 0 || (await metadataOf(dst)).resourceFork?.byteLength > 0) {
      await this._copyFile(src, dst);
    }
  }

  /**
   * Moves/renames a file or directory. Uses native backend rename when possible
   * on the same mount; otherwise transparently performs cross-mount copy + remove.
   */
  async mv(rawSrc, rawDst, cwd = '/') {
    const src = normalizePath(rawSrc, cwd, this.home);
    let dst = normalizePath(rawDst, cwd, this.home);
    if (this._mounts.has(src)) {
      throw makeFsError('EBUSY', `Cannot move active mount point '${src}'.`);
    }

    const srcStat = await this.stat(src);
    if (!srcStat) throw makeFsError('ENOENT', `No such file or directory: ${src}`);

    const dstStat = await this.stat(dst);
    if (dstStat?.type === 'dir') {
      dst = joinPath(dst, basename(src));
    }
    await this.rename(src, dst);
    return dst;
  }

  /**
   * Gives `rawSrc` exactly the path `rawDst` (POSIX `rename`), replacing a file or an empty folder
   * there. The replaced item is deleted only once the move has worked.
   */
  async rename(rawSrc, rawDst) {
    const src = normalizePath(rawSrc, '/', this.home);
    const dst = normalizePath(rawDst, '/', this.home);
    if (src === dst) return;
    if (dst.startsWith(src + '/')) {
      throw makeFsError('EINVAL', `Cannot move '${src}' into itself ('${dst}')`);
    }
    if (this._mounts.has(src) || this._mounts.has(dst)) {
      throw makeFsError('EBUSY', `Cannot move or replace an active mount point ('${src}', '${dst}').`);
    }
    if (this._hasDescendantMount(src)) {
      throw makeFsError('EBUSY', `'${src}' contains active mount points. Unmount them first.`);
    }
    const srcStat = await this.stat(src);
    if (!srcStat) throw makeFsError('ENOENT', `No such file or directory: ${src}`);

    const { mountPath, backend, subPath } = this.resolveMount(src);
    const target = this.resolveMount(dst);
    const existing = await this.stat(dst);
    // AFP names ignore case, so "Notes" to "notes" finds the item itself.
    const isItself = Boolean(existing?.nodeID) && mountPath === target.mountPath
      && existing.nodeID === srcStat.nodeID && existing.type === srcStat.type;
    const replaces = Boolean(existing) && !isItself;
    if (replaces && existing.type !== srcStat.type) {
      throw makeFsError(existing.type === 'dir' ? 'EISDIR' : 'ENOTDIR', `Cannot replace '${dst}' with '${src}'`);
    }
    if (replaces && existing.type === 'dir'
      && (await this.readdir(dst, '/', { includeHidden: true })).length > 0) {
      throw makeFsError('ENOTEMPTY', `Directory not empty: ${dst}`);
    }

    if (mountPath !== target.mountPath || typeof backend.rename !== 'function') {
      await this._copyTree(src, dst, srcStat);
      await this.rm(src, { recursive: srcStat.type === 'dir' });
      return;
    }
    if (!replaces || backend.renameReplaces !== false) {
      await backend.rename(subPath, target.subPath);
      return;
    }
    // Under the 31 characters of an AFP long name.
    const token = Math.random().toString(16).slice(2, 10).padEnd(8, '0');
    const aside = joinPath(dirname(target.subPath), `AfterTalk old ${token}`);
    await backend.rename(target.subPath, aside);
    try {
      await backend.rename(subPath, target.subPath);
    } catch (err) {
      await backend.rename(aside, target.subPath).catch(() => {});
      throw err;
    }
    await backend.remove(aside, { recursive: false });
  }

  /** Copies `src` to exactly `dst`, folders with their contents, label and visibility. */
  async _copyTree(src, dst, srcStat) {
    if (srcStat.type !== 'dir') return this._copyFile(src, dst);
    const to = this.resolveMount(dst);
    if (await this.stat(dst) || to.mount?.path === dst) {
      await this.mkdir(dst, { recursive: true }); // Merge into it, as `cp -r` does.
    } else {
      const from = this.resolveMount(src);
      const { finderInfo } = await from.backend.readMacMetadata?.(from.subPath) ?? {};
      const hasFinderInfo = Boolean(finderInfo?.some((byte) => byte !== 0));
      if (hasFinderInfo && typeof to.backend.readMacMetadata !== 'function') {
        throw makeFsError('ENOTSUP', `'${dst}' can't hold the Finder information of '${src}'.`);
      }
      if (!await this.stat(dirname(dst))) await this.mkdir(dirname(dst), { recursive: true });
      if (to.mount?.meta?.readOnly || to.backend.readOnly) throw makeFsError('EROFS', `Read-only filesystem: ${dst}`);
      await to.backend.mkdir(to.subPath, hasFinderInfo ? { finderInfo } : {});
    }
    for (const child of await this.readdir(src, '/', { includeHidden: true })) {
      await this._copyTree(joinPath(src, child.name), joinPath(dst, child.name), child);
    }
  }

  async listXattr(rawPath, cwd = '/') {
    const norm = normalizePath(rawPath, cwd, this.home);
    const { backend, subPath } = this.resolveMount(norm);
    const st = await this.stat(norm);
    if (!st) throw makeFsError('ENOENT', `No such file or directory: ${norm}`);
    if (typeof backend.listXattr !== 'function') {
      throw makeFsError('ENOTSUP', `Extended attributes are not supported on '${norm}'`);
    }
    return backend.listXattr(subPath);
  }

  async getXattr(rawPath, name, cwd = '/') {
    const norm = normalizePath(rawPath, cwd, this.home);
    const { backend, subPath } = this.resolveMount(norm);
    const st = await this.stat(norm);
    if (!st) throw makeFsError('ENOENT', `No such file or directory: ${norm}`);
    if (typeof backend.getXattr !== 'function') {
      throw makeFsError('ENOTSUP', `Extended attributes are not supported on '${norm}'`);
    }
    return backend.getXattr(subPath, name);
  }

  /** Sets the modification date of an item, in milliseconds since 1970. Mounted AFP volumes can't. */
  async setModifiedAt(rawPath, ms, cwd = '/') {
    const norm = normalizePath(rawPath, cwd, this.home);
    const { mount, backend, subPath } = this.resolveMount(norm);
    if (mount?.meta?.readOnly || backend.readOnly) {
      throw makeFsError('EROFS', `Read-only filesystem: ${norm}`);
    }
    if (typeof backend.setModifiedAt !== 'function') {
      throw makeFsError('ENOTSUP', `The date of '${norm}' can't be changed`);
    }
    await backend.setModifiedAt(subPath, ms);
  }

  async setXattr(rawPath, name, data, cwd = '/') {
    const norm = normalizePath(rawPath, cwd, this.home);
    const { mount, backend, subPath } = this.resolveMount(norm);
    if (mount?.meta?.readOnly || backend.readOnly) {
      throw makeFsError('EROFS', `Read-only filesystem: ${norm}`);
    }
    const st = await this.stat(norm);
    if (!st) throw makeFsError('ENOENT', `No such file or directory: ${norm}`);
    if (typeof backend.setXattr !== 'function') {
      throw makeFsError('ENOTSUP', `Extended attributes are not supported on '${norm}'`);
    }
    const bytes = typeof data === 'string'
      ? textEncoder.encode(data)
      : (data instanceof Uint8Array ? data : new Uint8Array(data || 0));
    await backend.setXattr(subPath, name, bytes);
  }

  async removeXattr(rawPath, name, cwd = '/') {
    const norm = normalizePath(rawPath, cwd, this.home);
    const { mount, backend, subPath } = this.resolveMount(norm);
    if (mount?.meta?.readOnly || backend.readOnly) {
      throw makeFsError('EROFS', `Read-only filesystem: ${norm}`);
    }
    const st = await this.stat(norm);
    if (!st) throw makeFsError('ENOENT', `No such file or directory: ${norm}`);
    if (typeof backend.removeXattr !== 'function') {
      throw makeFsError('ENOTSUP', `Extended attributes are not supported on '${norm}'`);
    }
    await backend.removeXattr(subPath, name);
  }
}

/**
 * Convenience helper to connect an AFP volume via AfterTalk's WASI bridge and
 * mount it live into `yorefs` (defaulting to `/Volumes/<volume>`).
 */
export async function mountAFPVolume(
  yorefs,
  {
    callMCPTool,
    server,
    serverName = '',
    volume,
    mountPath = null,
    username = '',
    password = '',
    volumePassword = '',
    isGuest = true,
    readOnly = false,
  },
) {
  const backend = await createAFPMountBackend({
    callMCPTool,
    server,
    serverName,
    volume,
    username,
    password,
    volumePassword,
    isGuest,
    readOnly,
  });
  const targetPath = mountPath
    ? normalizePath(mountPath)
    : yorefs.freeMountPath(backend.volumeName, '/Volumes');

  try {
    return yorefs.mount(targetPath, backend, {
      kind: 'afp',
      server: backend.serverName,
      address: backend.address,
      volume: backend.volumeName,
      sourceURL: backend.name,
      readOnly: backend.readOnly,
      totalBytes: backend.totalBytes,
      freeBytes: backend.freeBytes,
      credentials: {
        username: String(username || ''),
        password: String(password || ''),
        volumePassword: String(volumePassword || ''),
        isGuest: isGuest !== false && !username,
      },
    });
  } catch (err) {
    await backend.dispose?.().catch(() => {});
    throw err;
  }
}

/** The functions that AfterTalk's WebAssembly module calls to mount, eject and show volumes. */
export function createYoreFSImports({ onYoreFSMount, onYoreFSUnmount, onYoreFSReveal, getExports, readUTF8, withWasmBytes }) {
  return {
    aftertalk_yorefs_mount(reqId, jsonPtr, jsonLen) {
      const id = reqId >>> 0;
      const jsonStr = readUTF8(jsonPtr, jsonLen);
      let req = {};
      try {
        req = jsonStr ? JSON.parse(jsonStr) : {};
      } catch {
        req = {};
      }
      if (!onYoreFSMount) {
        queueMicrotask(() => {
          const msgBytes = new TextEncoder().encode('Volumes cannot be mounted here.');
          withWasmBytes(msgBytes, (mPtr, mLen) => {
            getExports()?.aftertalk_yorefs_mount_complete?.(id, 0, mPtr, mLen);
          });
        });
        return;
      }
      queueMicrotask(() => {
        Promise.resolve()
          .then(() => onYoreFSMount(id, req))
          .catch((err) => {
            const msgBytes = new TextEncoder().encode(String(err?.message || err));
            withWasmBytes(msgBytes, (mPtr, mLen) => {
              getExports()?.aftertalk_yorefs_mount_complete?.(id, 0, mPtr, mLen);
            });
          });
      });
    },
    aftertalk_yorefs_unmount(pathPtr, pathLen) {
      const mountPath = readUTF8(pathPtr, pathLen);
      if (!mountPath || !onYoreFSUnmount) return;
      queueMicrotask(() => {
        Promise.resolve(onYoreFSUnmount(mountPath)).catch((err) => {
          console.warn('[AfterTalk YoreFS] Unmount error:', err);
          // 0 is no mount request: the message is about this eject.
          withWasmBytes(new TextEncoder().encode(String(err?.message || err)), (mPtr, mLen) => {
            getExports()?.aftertalk_yorefs_mount_complete?.(0, 0, mPtr, mLen);
          });
        });
      });
    },
    aftertalk_yorefs_reveal(pathPtr, pathLen) {
      const mountPath = readUTF8(pathPtr, pathLen);
      if (!mountPath || !onYoreFSReveal) return;
      queueMicrotask(() => {
        Promise.resolve(onYoreFSReveal(mountPath)).catch((err) => {
          console.warn('[AfterTalk YoreFS] Reveal error:', err);
        });
      });
    },
  };
}
