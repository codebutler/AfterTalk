// wasi-shim.js
// Minimal, spec-compliant `wasi_snapshot_preview1` browser implementation with an
// in-memory virtual filesystem (`/` and `/tmp`) so Swift Foundation (`FileManager`,
// `UserDefaults`, `Clock`, `Random`, and dropped `.dsk`/`.img` disk images) runs
// seamlessly inside Chrome, Safari, and Firefox.

const ERRNO_SUCCESS = 0;
const ERRNO_BADF = 8;
const ERRNO_EXIST = 20;
const ERRNO_INVAL = 28;
const ERRNO_ISDIR = 31;
const ERRNO_NOENT = 44;
const ERRNO_NOSYS = 52;
const ERRNO_NOTDIR = 54;
const ERRNO_NOTEMPTY = 55;

const FILETYPE_CHARACTER_DEVICE = 2;
const FILETYPE_DIRECTORY = 3;
const FILETYPE_REGULAR_FILE = 4;

const OFLAGS_CREAT = 1 << 0;
const OFLAGS_DIRECTORY = 1 << 1;
const OFLAGS_EXCL = 1 << 2;
const OFLAGS_TRUNC = 1 << 3;

const FDFLAGS_APPEND = 1 << 0;

const RIGHTS_ALL = 0x1fffffffn;

const encoder = new TextEncoder();
const decoder = new TextDecoder();

export function createWasiShim(options = {}) {
  const onStdout = options.onStdout || ((line) => console.log('[AfterTalk stdout]', line));
  const onStderr = options.onStderr || ((line) => console.warn('[AfterTalk stderr]', line));
  let onMutate = typeof options.onMutate === 'function' ? options.onMutate : null;
  const envEntries = Object.entries(options.env || {
    HOME: '/home/aftertalk',
    XDG_CONFIG_HOME: '/home/aftertalk/.config',
    XDG_DATA_HOME: '/home/aftertalk/.local/share',
    TMPDIR: '/tmp',
    LANG: 'en_US.UTF-8',
  }).map(([k, v]) => `${k}=${v}`);
  const args = options.args || ['AfterTalkGUI'];

  let memory = null;
  let stdoutBuf = '';
  let stderrBuf = '';

  // Simple in-memory VFS: maps normalized absolute path -> { type: 'dir' | 'file', data?: Uint8Array, mtime: bigint, xattrs?: Map<string, Uint8Array> }
  const nowNs = () => BigInt(Date.now()) * 1_000_000n;
  const vfs = new Map();
  const serializeXattrs = (xattrs) => {
    if (!xattrs || xattrs.size === 0) return undefined;
    const out = {};
    for (const [k, v] of xattrs.entries()) {
      out[k] = v instanceof Uint8Array ? v.slice() : new Uint8Array(v || 0);
    }
    return out;
  };
  const deserializeXattrs = (raw) => {
    if (!raw || typeof raw !== 'object') return undefined;
    const entries = raw instanceof Map ? Array.from(raw.entries()) : Object.entries(raw);
    if (entries.length === 0) return undefined;
    const map = new Map();
    for (const [k, v] of entries) {
      if (!k || v === undefined || v === null) continue;
      map.set(String(k), v instanceof Uint8Array ? v.slice() : new Uint8Array(v));
    }
    return map.size > 0 ? map : undefined;
  };
  /**
   * `from` is the old path of a renamed entry. `node.isComplete` is true for a file whose content came in one go, and
   * false for one that a program writes piece by piece, because nothing tells when that one is finished.
   */
  const emitPut = (path, node, from) => {
    if (onMutate) onMutate({ op: 'put', path, node, from });
  };
  const emitDelete = (path) => {
    if (onMutate) onMutate({ op: 'delete', path });
  };
  const ensureDir = (p, emit = true) => {
    const norm = normalizePath(p);
    if (vfs.has(norm)) return;
    if (norm !== '/') {
      ensureDir(parentDir(norm), emit);
    }
    const node = { type: 'dir', mtime: nowNs() };
    vfs.set(norm, node);
    if (emit) emitPut(norm, node);
  };
  ensureDir('/', false);
  ensureDir('/tmp', false);
  ensureDir('/Volumes', false);
  ensureDir('/home', false);
  ensureDir('/home/aftertalk', false);
  ensureDir('/home/aftertalk/.config', false);
  ensureDir('/home/aftertalk/.local/share', false);

  // Open file descriptors: 0 stdin, 1 stdout, 2 stderr, 3 preopened "/"
  let nextFd = 4;
  const fds = new Map([
    [0, { kind: 'stdio', path: '/dev/stdin' }],
    [1, { kind: 'stdio', path: '/dev/stdout' }],
    [2, { kind: 'stdio', path: '/dev/stderr' }],
    [3, { kind: 'preopen', path: '/', offset: 0, flags: 0 }],
  ]);

  function normalizePath(p) {
    const parts = [];
    for (const seg of String(p || '/').split('/')) {
      if (!seg || seg === '.') continue;
      if (seg === '..') {
        parts.pop();
      } else {
        parts.push(seg);
      }
    }
    return '/' + parts.join('/');
  }

  function resolveFromDirFd(dirFd, relPath) {
    const base = fds.get(dirFd);
    if (!base) return null;
    if (relPath.startsWith('/')) return normalizePath(relPath);
    const prefix = base.path === '/' ? '' : base.path;
    return normalizePath(`${prefix}/${relPath}`);
  }

  function parentDir(normPath) {
    const idx = normPath.lastIndexOf('/');
    return idx <= 0 ? '/' : normPath.slice(0, idx);
  }

  function listChildren(dirPath) {
    const prefix = dirPath === '/' ? '/' : dirPath + '/';
    const out = [];
    for (const [k, node] of vfs.entries()) {
      if (k === dirPath || !k.startsWith(prefix)) continue;
      const rest = k.slice(prefix.length);
      if (rest.includes('/')) continue;
      out.push({ name: rest, node });
    }
    return out;
  }

  /** Why `src` can't take the place of what is at `dst`, by the rules of POSIX `rename()`, or `null`. */
  function renameProblem(src, dst) {
    const isFolder = vfs.get(src).type === 'dir';
    if (isFolder && dst.startsWith(src + '/')) {
      return { errno: ERRNO_INVAL, code: 'EINVAL', text: 'a directory cannot move into itself' };
    }
    const target = vfs.get(dst);
    if (!target) return null;
    if (target.type !== 'dir') {
      return isFolder ? { errno: ERRNO_NOTDIR, code: 'ENOTDIR', text: 'not a directory' } : null;
    }
    if (!isFolder) return { errno: ERRNO_ISDIR, code: 'EISDIR', text: 'is a directory' };
    return listChildren(dst).length > 0
      ? { errno: ERRNO_NOTEMPTY, code: 'ENOTEMPTY', text: 'directory not empty' } : null;
  }

  /**
   * Gives a file another length, filled with zeros. Growing leaves room behind the end for the next writes:
   * `node.data` shows the used part of a larger buffer, which is zero after that part.
   */
  function resizeData(node, size) {
    const old = node.data || new Uint8Array(0);
    if (size > old.length && size <= old.buffer.byteLength) {
      node.data = new Uint8Array(old.buffer, 0, size);
      return;
    }
    const spare = size > old.length ? Math.min(old.length, 16 * 1024 * 1024) : 0;
    const data = new Uint8Array(new ArrayBuffer(size + spare), 0, size);
    data.set(old.subarray(0, size));
    node.data = data;
  }

  function view() {
    return new DataView(memory.buffer);
  }

  function u8() {
    return new Uint8Array(memory.buffer);
  }

  function readStr(ptr, len) {
    return decoder.decode(new Uint8Array(memory.buffer, ptr, len));
  }

  function writeFilestat(ptr, node, path) {
    const dv = view();
    const isDir = node.type === 'dir';
    let ino = 1n;
    for (let i = 0; i < path.length; i++) ino = (ino * 31n + BigInt(path.charCodeAt(i))) & 0xffffffffffffffffn;
    dv.setBigUint64(ptr + 0, 1n, true); // dev
    dv.setBigUint64(ptr + 8, ino, true); // ino
    dv.setUint8(ptr + 16, isDir ? FILETYPE_DIRECTORY : FILETYPE_REGULAR_FILE);
    dv.setBigUint64(ptr + 24, 1n, true); // nlink
    dv.setBigUint64(ptr + 32, BigInt(isDir ? 0 : (node.data ? node.data.byteLength : 0)), true); // size
    const t = node.mtime || nowNs();
    dv.setBigUint64(ptr + 40, t, true); // atim
    dv.setBigUint64(ptr + 48, t, true); // mtim
    dv.setBigUint64(ptr + 56, t, true); // ctim
  }

  function flushLines(isErr, chunk) {
    if (isErr) {
      stderrBuf += chunk;
      const lines = stderrBuf.split('\n');
      stderrBuf = lines.pop();
      for (const l of lines) if (l) onStderr(l);
    } else {
      stdoutBuf += chunk;
      const lines = stdoutBuf.split('\n');
      stdoutBuf = lines.pop();
      for (const l of lines) if (l) onStdout(l);
    }
  }

  const imports = {
    args_sizes_get(argcPtr, argvBufSizePtr) {
      const dv = view();
      let total = 0;
      for (const a of args) total += encoder.encode(a).length + 1;
      dv.setUint32(argcPtr, args.length, true);
      dv.setUint32(argvBufSizePtr, total, true);
      return ERRNO_SUCCESS;
    },

    args_get(argvPtr, argvBufPtr) {
      const dv = view();
      const mem = u8();
      let bufOff = argvBufPtr;
      for (let i = 0; i < args.length; i++) {
        dv.setUint32(argvPtr + i * 4, bufOff, true);
        const bytes = encoder.encode(args[i]);
        mem.set(bytes, bufOff);
        mem[bufOff + bytes.length] = 0;
        bufOff += bytes.length + 1;
      }
      return ERRNO_SUCCESS;
    },

    environ_sizes_get(countPtr, bufSizePtr) {
      const dv = view();
      let total = 0;
      for (const e of envEntries) total += encoder.encode(e).length + 1;
      dv.setUint32(countPtr, envEntries.length, true);
      dv.setUint32(bufSizePtr, total, true);
      return ERRNO_SUCCESS;
    },

    environ_get(environPtr, environBufPtr) {
      const dv = view();
      const mem = u8();
      let bufOff = environBufPtr;
      for (let i = 0; i < envEntries.length; i++) {
        dv.setUint32(environPtr + i * 4, bufOff, true);
        const bytes = encoder.encode(envEntries[i]);
        mem.set(bytes, bufOff);
        mem[bufOff + bytes.length] = 0;
        bufOff += bytes.length + 1;
      }
      return ERRNO_SUCCESS;
    },

    clock_res_get(_clockId, resPtr) {
      view().setBigUint64(resPtr, 1_000n, true);
      return ERRNO_SUCCESS;
    },

    clock_time_get(clockId, _precision, timePtr) {
      let ns;
      if (clockId === 0) {
        // CLOCK_REALTIME
        ns = BigInt(Date.now()) * 1_000_000n;
      } else {
        // CLOCK_MONOTONIC / PROCESS_CPUTIME / THREAD_CPUTIME
        ns = BigInt(Math.round(performance.now() * 1_000_000));
      }
      view().setBigUint64(timePtr, ns, true);
      return ERRNO_SUCCESS;
    },

    random_get(bufPtr, bufLen) {
      const target = new Uint8Array(memory.buffer, bufPtr, bufLen);
      // crypto.getRandomValues caps at 65536 bytes per call
      for (let off = 0; off < bufLen; off += 65536) {
        crypto.getRandomValues(target.subarray(off, Math.min(bufLen, off + 65536)));
      }
      return ERRNO_SUCCESS;
    },

    fd_prestat_get(fd, bufPtr) {
      const entry = fds.get(fd);
      if (!entry || entry.kind !== 'preopen') return ERRNO_BADF;
      const dv = view();
      dv.setUint8(bufPtr, 0); // __WASI_PREOPENTYPE_DIR
      dv.setUint32(bufPtr + 4, encoder.encode(entry.path).length, true);
      return ERRNO_SUCCESS;
    },

    fd_prestat_dir_name(fd, pathPtr, pathLen) {
      const entry = fds.get(fd);
      if (!entry || entry.kind !== 'preopen') return ERRNO_BADF;
      const bytes = encoder.encode(entry.path);
      u8().set(bytes.subarray(0, pathLen), pathPtr);
      return ERRNO_SUCCESS;
    },

    fd_fdstat_get(fd, statPtr) {
      const entry = fds.get(fd);
      if (!entry) return ERRNO_BADF;
      const dv = view();
      let filetype = FILETYPE_REGULAR_FILE;
      if (entry.kind === 'stdio') filetype = FILETYPE_CHARACTER_DEVICE;
      else if (entry.kind === 'preopen' || vfs.get(entry.path)?.type === 'dir') filetype = FILETYPE_DIRECTORY;
      dv.setUint8(statPtr + 0, filetype);
      dv.setUint16(statPtr + 2, entry.flags || 0, true);
      dv.setBigUint64(statPtr + 8, RIGHTS_ALL, true);
      dv.setBigUint64(statPtr + 16, RIGHTS_ALL, true);
      return ERRNO_SUCCESS;
    },

    fd_fdstat_set_flags(fd, flags) {
      const entry = fds.get(fd);
      if (!entry) return ERRNO_BADF;
      entry.flags = flags;
      return ERRNO_SUCCESS;
    },

    fd_filestat_get(fd, bufPtr) {
      const entry = fds.get(fd);
      if (!entry) return ERRNO_BADF;
      if (entry.kind === 'stdio') {
        writeFilestat(bufPtr, { type: 'file', data: new Uint8Array(0), mtime: nowNs() }, entry.path);
        return ERRNO_SUCCESS;
      }
      const node = vfs.get(entry.path);
      if (!node) return ERRNO_NOENT;
      writeFilestat(bufPtr, node, entry.path);
      return ERRNO_SUCCESS;
    },

    fd_filestat_set_size(fd, size) {
      const entry = fds.get(fd);
      if (!entry) return ERRNO_BADF;
      const node = vfs.get(entry.path);
      if (!node || node.type !== 'file') return ERRNO_INVAL;
      resizeData(node, Number(size));
      node.isComplete = false;
      node.mtime = nowNs();
      emitPut(entry.path, node);
      return ERRNO_SUCCESS;
    },

    fd_filestat_set_times(fd, _atim, mtim, fstFlags) {
      const entry = fds.get(fd);
      if (!entry) return ERRNO_BADF;
      const node = vfs.get(entry.path);
      if (!node) return ERRNO_NOENT;
      if (fstFlags & 4) node.mtime = mtim;
      else if (fstFlags & 8) node.mtime = nowNs();
      emitPut(entry.path, node);
      return ERRNO_SUCCESS;
    },

    fd_close(fd) {
      if (fd <= 3) return ERRNO_SUCCESS;
      if (!fds.has(fd)) return ERRNO_BADF;
      fds.delete(fd);
      return ERRNO_SUCCESS;
    },

    fd_seek(fd, offset, whence, newOffsetPtr) {
      const entry = fds.get(fd);
      if (!entry) return ERRNO_BADF;
      const node = vfs.get(entry.path);
      const len = node?.data ? node.data.length : 0;
      const off = Number(offset);
      let next = entry.offset || 0;
      if (whence === 0) next = off;
      else if (whence === 1) next += off;
      else if (whence === 2) next = len + off;
      if (next < 0) return ERRNO_INVAL;
      entry.offset = next;
      view().setBigUint64(newOffsetPtr, BigInt(next), true);
      return ERRNO_SUCCESS;
    },

    fd_tell(fd, offsetPtr) {
      const entry = fds.get(fd);
      if (!entry) return ERRNO_BADF;
      view().setBigUint64(offsetPtr, BigInt(entry.offset || 0), true);
      return ERRNO_SUCCESS;
    },

    fd_read(fd, iovsPtr, iovsLen, nreadPtr) {
      const entry = fds.get(fd);
      if (!entry) return ERRNO_BADF;
      const dv = view();
      if (entry.kind === 'stdio') {
        dv.setUint32(nreadPtr, 0, true);
        return ERRNO_SUCCESS;
      }
      const node = vfs.get(entry.path);
      if (!node || node.type !== 'file') return ERRNO_BADF;
      const src = node.data || new Uint8Array(0);
      const mem = u8();
      let total = 0;
      for (let i = 0; i < iovsLen; i++) {
        const ptr = dv.getUint32(iovsPtr + i * 8, true);
        const len = dv.getUint32(iovsPtr + i * 8 + 4, true);
        const avail = Math.max(0, src.length - entry.offset);
        const n = Math.min(len, avail);
        if (n > 0) {
          mem.set(src.subarray(entry.offset, entry.offset + n), ptr);
          entry.offset += n;
          total += n;
        }
      }
      dv.setUint32(nreadPtr, total, true);
      return ERRNO_SUCCESS;
    },

    fd_pread(fd, iovsPtr, iovsLen, offset, nreadPtr) {
      const entry = fds.get(fd);
      if (!entry) return ERRNO_BADF;
      const node = vfs.get(entry.path);
      if (!node || node.type !== 'file') return ERRNO_BADF;
      const dv = view();
      const src = node.data || new Uint8Array(0);
      const mem = u8();
      let cur = Number(offset);
      let total = 0;
      for (let i = 0; i < iovsLen; i++) {
        const ptr = dv.getUint32(iovsPtr + i * 8, true);
        const len = dv.getUint32(iovsPtr + i * 8 + 4, true);
        const avail = Math.max(0, src.length - cur);
        const n = Math.min(len, avail);
        if (n > 0) {
          mem.set(src.subarray(cur, cur + n), ptr);
          cur += n;
          total += n;
        }
      }
      dv.setUint32(nreadPtr, total, true);
      return ERRNO_SUCCESS;
    },

    fd_write(fd, iovsPtr, iovsLen, nwrittenPtr) {
      const entry = fds.get(fd);
      if (!entry) return ERRNO_BADF;
      const dv = view();
      const mem = u8();
      let total = 0;

      if (fd === 1 || fd === 2) {
        for (let i = 0; i < iovsLen; i++) {
          const ptr = dv.getUint32(iovsPtr + i * 8, true);
          const len = dv.getUint32(iovsPtr + i * 8 + 4, true);
          const text = decoder.decode(mem.subarray(ptr, ptr + len));
          flushLines(fd === 2, text);
          total += len;
        }
        dv.setUint32(nwrittenPtr, total, true);
        return ERRNO_SUCCESS;
      }

      const node = vfs.get(entry.path);
      if (!node || node.type !== 'file') return ERRNO_BADF;
      if (entry.flags & FDFLAGS_APPEND) {
        entry.offset = node.data ? node.data.length : 0;
      }
      for (let i = 0; i < iovsLen; i++) {
        const ptr = dv.getUint32(iovsPtr + i * 8, true);
        const len = dv.getUint32(iovsPtr + i * 8 + 4, true);
        const slice = mem.subarray(ptr, ptr + len);
        const end = entry.offset + len;
        if (!node.data || end > node.data.length) resizeData(node, end);
        node.data.set(slice, entry.offset);
        entry.offset = end;
        total += len;
      }
      node.isComplete = false;
      node.mtime = nowNs();
      emitPut(entry.path, node);
      dv.setUint32(nwrittenPtr, total, true);
      return ERRNO_SUCCESS;
    },

    fd_readdir(fd, bufPtr, bufLen, cookie, bufUsedPtr) {
      const entry = fds.get(fd);
      if (!entry) return ERRNO_BADF;
      const node = vfs.get(entry.path);
      if (!node || node.type !== 'dir') return ERRNO_NOTDIR;
      // One listing serves the whole walk, else deleting entries during it would skip others.
      if (Number(cookie) === 0 || !entry.listing) entry.listing = listChildren(entry.path);
      const children = entry.listing;
      const dv = view();
      const mem = u8();
      let pos = 0;
      const startIdx = Number(cookie);
      for (let i = startIdx; i < children.length; i++) {
        const nameBytes = encoder.encode(children[i].name);
        const record = new Uint8Array(24 + nameBytes.length);
        const header = new DataView(record.buffer);
        header.setBigUint64(0, BigInt(i + 1), true); // d_next
        header.setBigUint64(8, BigInt(i + 2), true); // d_ino
        header.setUint32(16, nameBytes.length, true); // d_namlen
        header.setUint8(20, children[i].node.type === 'dir' ? FILETYPE_DIRECTORY : FILETYPE_REGULAR_FILE);
        record.set(nameBytes, 24);
        // WASI preview 1: a buffer filled to its end means that there is more, so the last entry may be cut off.
        // wasi-libc reads the length of the name from the part that fits.
        const fits = record.subarray(0, bufLen - pos);
        mem.set(fits, bufPtr + pos);
        pos += fits.length;
        if (pos === bufLen) break;
      }
      dv.setUint32(bufUsedPtr, pos, true);
      return ERRNO_SUCCESS;
    },

    fd_sync(_fd) {
      return ERRNO_SUCCESS;
    },

    path_open(dirFd, _dirFlags, pathPtr, pathLen, oflags, _fsRightsBase, _fsRightsInheriting, fdFlags, openedFdPtr) {
      const fullPath = resolveFromDirFd(dirFd, readStr(pathPtr, pathLen));
      if (!fullPath) return ERRNO_BADF;
      let node = vfs.get(fullPath);

      if (node) {
        if ((oflags & OFLAGS_CREAT) && (oflags & OFLAGS_EXCL)) return ERRNO_EXIST;
        if ((oflags & OFLAGS_DIRECTORY) && node.type !== 'dir') return ERRNO_NOTDIR;
        if (node.type === 'file' && (oflags & OFLAGS_TRUNC)) {
          node.data = new Uint8Array(0);
          node.isComplete = false;
          node.mtime = nowNs();
          emitPut(fullPath, node);
        }
      } else {
        if (!(oflags & OFLAGS_CREAT)) return ERRNO_NOENT;
        const pDir = parentDir(fullPath);
        if (!vfs.has(pDir)) ensureDir(pDir);
        node = { type: 'file', data: new Uint8Array(0), mtime: nowNs() };
        vfs.set(fullPath, node);
        emitPut(fullPath, node);
      }

      const fd = nextFd++;
      fds.set(fd, { kind: 'vfs', path: fullPath, offset: 0, flags: fdFlags });
      view().setUint32(openedFdPtr, fd, true);
      return ERRNO_SUCCESS;
    },

    path_filestat_get(dirFd, _flags, pathPtr, pathLen, bufPtr) {
      const fullPath = resolveFromDirFd(dirFd, readStr(pathPtr, pathLen));
      if (!fullPath) return ERRNO_BADF;
      const node = vfs.get(fullPath);
      if (!node) return ERRNO_NOENT;
      writeFilestat(bufPtr, node, fullPath);
      return ERRNO_SUCCESS;
    },

    path_filestat_set_times(dirFd, _flags, pathPtr, pathLen, _atim, mtim, fstFlags) {
      const fullPath = resolveFromDirFd(dirFd, readStr(pathPtr, pathLen));
      if (!fullPath) return ERRNO_BADF;
      const node = vfs.get(fullPath);
      if (!node) return ERRNO_NOENT;
      if (fstFlags & 4) node.mtime = mtim;
      else if (fstFlags & 8) node.mtime = nowNs();
      emitPut(fullPath, node);
      return ERRNO_SUCCESS;
    },

    path_create_directory(dirFd, pathPtr, pathLen) {
      const fullPath = resolveFromDirFd(dirFd, readStr(pathPtr, pathLen));
      if (!fullPath) return ERRNO_BADF;
      if (vfs.has(fullPath)) return ERRNO_EXIST;
      ensureDir(fullPath);
      return ERRNO_SUCCESS;
    },

    path_unlink_file(dirFd, pathPtr, pathLen) {
      const fullPath = resolveFromDirFd(dirFd, readStr(pathPtr, pathLen));
      if (!fullPath) return ERRNO_BADF;
      const node = vfs.get(fullPath);
      if (!node) return ERRNO_NOENT;
      if (node.type === 'dir') return ERRNO_ISDIR;
      vfs.delete(fullPath);
      emitDelete(fullPath);
      return ERRNO_SUCCESS;
    },

    path_remove_directory(dirFd, pathPtr, pathLen) {
      const fullPath = resolveFromDirFd(dirFd, readStr(pathPtr, pathLen));
      if (!fullPath) return ERRNO_BADF;
      const node = vfs.get(fullPath);
      if (!node) return ERRNO_NOENT;
      if (node.type !== 'dir') return ERRNO_NOTDIR;
      if (listChildren(fullPath).length > 0) return ERRNO_NOTEMPTY;
      vfs.delete(fullPath);
      emitDelete(fullPath);
      return ERRNO_SUCCESS;
    },

    path_rename(oldFd, oldPtr, oldLen, newFd, newPtr, newLen) {
      const src = resolveFromDirFd(oldFd, readStr(oldPtr, oldLen));
      const dst = resolveFromDirFd(newFd, readStr(newPtr, newLen));
      if (!src || !dst) return ERRNO_BADF;
      const node = vfs.get(src);
      if (!node) return ERRNO_NOENT;
      if (src === dst) return ERRNO_SUCCESS;
      const problem = renameProblem(src, dst);
      if (problem) return problem.errno;
      ensureDir(parentDir(dst));
      if (node.type === 'dir') {
        const prefix = src + '/';
        const moved = [];
        for (const [k, v] of vfs.entries()) {
          if (k === src || k.startsWith(prefix)) {
            moved.push([k, v]);
          }
        }
        for (const [oldPath] of moved) {
          vfs.delete(oldPath);
          emitDelete(oldPath);
        }
        for (const [oldPath, v] of moved) {
          const suffix = oldPath === src ? '' : oldPath.slice(src.length);
          const nextPath = dst + suffix;
          vfs.set(nextPath, v);
          emitPut(nextPath, v, oldPath);
        }
      } else {
        vfs.delete(src);
        emitDelete(src);
        vfs.set(dst, node);
        emitPut(dst, node, src);
      }
      return ERRNO_SUCCESS;
    },

    path_readlink() { return ERRNO_NOSYS; },
    path_link() { return ERRNO_NOSYS; },
    path_symlink() { return ERRNO_NOSYS; },

    poll_oneoff(_inPtr, _outPtr, nsubscriptions, neventsPtr) {
      view().setUint32(neventsPtr, nsubscriptions > 0 ? 1 : 0, true);
      return ERRNO_SUCCESS;
    },

    proc_exit(code) {
      throw new Error(`WASI proc_exit(${code})`);
    },
  };

  return {
    imports,
    setMemory(mem) {
      memory = mem;
    },
    setMutationObserver(fn) {
      onMutate = typeof fn === 'function' ? fn : null;
    },
    /** `isPartial` tells that a program still writes the file, and that the rest will follow. */
    writeFile(path, bytes, { isPartial = false } = {}) {
      const norm = normalizePath(path);
      const existing = vfs.get(norm);
      if (existing && existing.type === 'dir') {
        const err = new Error(`EISDIR: illegal operation on a directory, open '${norm}'`);
        err.code = 'EISDIR';
        throw err;
      }
      ensureDir(parentDir(norm));
      if (existing && existing.type === 'file') {
        existing.data = new Uint8Array(bytes);
        existing.isComplete = !isPartial;
        existing.mtime = nowNs();
        emitPut(norm, existing);
      } else {
        const node = { type: 'file', data: new Uint8Array(bytes), mtime: nowNs(), isComplete: !isPartial };
        vfs.set(norm, node);
        emitPut(norm, node);
      }
    },
    getXattr(path, name) {
      if (typeof name !== 'string' || name.length === 0) return null;
      const node = vfs.get(normalizePath(path));
      if (!node || !node.xattrs) return null;
      const val = node.xattrs.get(name);
      return val === undefined ? null : val.slice();
    },
    setXattr(path, name, bytes) {
      if (typeof name !== 'string' || name.length === 0) return false;
      const norm = normalizePath(path);
      const node = vfs.get(norm);
      if (!node) return false;
      const copy = bytes instanceof Uint8Array
        ? bytes.slice()
        : new Uint8Array(bytes || 0);
      if (!node.xattrs) node.xattrs = new Map();
      node.xattrs.set(name, copy);
      emitPut(norm, node);
      return true;
    },
    removeXattr(path, name) {
      if (typeof name !== 'string' || name.length === 0) return false;
      const norm = normalizePath(path);
      const node = vfs.get(norm);
      if (!node || !node.xattrs || !node.xattrs.has(name)) return false;
      node.xattrs.delete(name);
      if (node.xattrs.size === 0) delete node.xattrs;
      emitPut(norm, node);
      return true;
    },
    /** Sets the modification date, in milliseconds since 1970. */
    setModifiedAt(path, ms) {
      const norm = normalizePath(path);
      const node = vfs.get(norm);
      if (!node) return false;
      node.mtime = BigInt(Math.trunc(ms)) * 1_000_000n;
      emitPut(norm, node);
      return true;
    },
    listXattr(path) {
      const node = vfs.get(normalizePath(path));
      if (!node) return null;
      if (!node.xattrs || node.xattrs.size === 0) return [];
      return Array.from(node.xattrs.keys()).sort();
    },
    readFile(path) {
      const node = vfs.get(normalizePath(path));
      if (!node || node.type !== 'file') return null;
      return node.data ? node.data.slice() : new Uint8Array(0);
    },
    stat(path) {
      const norm = normalizePath(path);
      const node = vfs.get(norm);
      if (!node) return null;
      return {
        path: norm,
        type: node.type,
        size: node.type === 'file' ? (node.data ? node.data.byteLength : 0) : 0,
        mtimeMs: Number((node.mtime ?? 0n) / 1_000_000n),
      };
    },
    listDir(path) {
      const norm = normalizePath(path);
      const node = vfs.get(norm);
      if (!node) return null;
      if (node.type !== 'dir') {
        const err = new Error(`ENOTDIR: not a directory, scandir '${norm}'`);
        err.code = 'ENOTDIR';
        throw err;
      }
      return listChildren(norm)
        .map(({ name, node: child }) => ({
          name,
          type: child.type,
          size: child.type === 'file' ? (child.data ? child.data.byteLength : 0) : 0,
          mtimeMs: Number((child.mtime ?? 0n) / 1_000_000n),
        }))
        .sort((a, b) => a.name.localeCompare(b.name));
    },
    mkdir(path, { recursive = false } = {}) {
      const norm = normalizePath(path);
      const existing = vfs.get(norm);
      if (existing) {
        if (recursive && existing.type === 'dir') return;
        const err = new Error(`EEXIST: file already exists, mkdir '${norm}'`);
        err.code = 'EEXIST';
        throw err;
      }
      const pDir = parentDir(norm);
      if (!recursive) {
        const parentNode = vfs.get(pDir);
        if (!parentNode) {
          const err = new Error(`ENOENT: no such file or directory, mkdir '${norm}'`);
          err.code = 'ENOENT';
          throw err;
        }
        if (parentNode.type !== 'dir') {
          const err = new Error(`ENOTDIR: not a directory, mkdir '${norm}'`);
          err.code = 'ENOTDIR';
          throw err;
        }
      }
      ensureDir(norm, true);
    },
    unlink(path) {
      const norm = normalizePath(path);
      const node = vfs.get(norm);
      if (!node) {
        const err = new Error(`ENOENT: no such file or directory, unlink '${norm}'`);
        err.code = 'ENOENT';
        throw err;
      }
      if (node.type === 'dir') {
        const err = new Error(`EISDIR: illegal operation on a directory, unlink '${norm}'`);
        err.code = 'EISDIR';
        throw err;
      }
      vfs.delete(norm);
      emitDelete(norm);
    },
    rmdir(path, { recursive = false } = {}) {
      const norm = normalizePath(path);
      if (norm === '/') {
        const err = new Error(`EBUSY: cannot remove root directory '/'`);
        err.code = 'EBUSY';
        throw err;
      }
      const node = vfs.get(norm);
      if (!node) {
        const err = new Error(`ENOENT: no such file or directory, rmdir '${norm}'`);
        err.code = 'ENOENT';
        throw err;
      }
      if (node.type !== 'dir') {
        const err = new Error(`ENOTDIR: not a directory, rmdir '${norm}'`);
        err.code = 'ENOTDIR';
        throw err;
      }
      const children = listChildren(norm);
      if (children.length > 0 && !recursive) {
        const err = new Error(`ENOTEMPTY: directory not empty, rmdir '${norm}'`);
        err.code = 'ENOTEMPTY';
        throw err;
      }
      const prefix = norm + '/';
      const toDelete = [];
      for (const k of vfs.keys()) {
        if (k === norm || k.startsWith(prefix)) toDelete.push(k);
      }
      // Delete deepest paths first
      toDelete.sort((a, b) => b.length - a.length);
      for (const k of toDelete) {
        vfs.delete(k);
        emitDelete(k);
      }
    },
    rename(oldPath, newPath) {
      const src = normalizePath(oldPath);
      const dst = normalizePath(newPath);
      const node = vfs.get(src);
      if (!node) {
        const err = new Error(`ENOENT: no such file or directory, rename '${src}'`);
        err.code = 'ENOENT';
        throw err;
      }
      if (src === dst) return;
      const problem = renameProblem(src, dst);
      if (problem) {
        const err = new Error(`${problem.code}: ${problem.text}, rename '${src}' -> '${dst}'`);
        err.code = problem.code;
        throw err;
      }
      ensureDir(parentDir(dst), true);
      if (node.type === 'dir') {
        const prefix = src + '/';
        const moved = [];
        for (const [k, v] of vfs.entries()) {
          if (k === src || k.startsWith(prefix)) moved.push([k, v]);
        }
        for (const [p] of moved) {
          vfs.delete(p);
          emitDelete(p);
        }
        for (const [p, v] of moved) {
          const suffix = p === src ? '' : p.slice(src.length);
          const nextPath = dst + suffix;
          vfs.set(nextPath, v);
          emitPut(nextPath, v, p);
        }
      } else {
        vfs.delete(src);
        emitDelete(src);
        vfs.set(dst, node);
        emitPut(dst, node, src);
      }
    },
    hydrateEntries(entries) {
      for (const entry of entries || []) {
        if (!entry || !entry.path) continue;
        const norm = normalizePath(entry.path);
        const mtime = entry.mtime !== undefined ? BigInt(entry.mtime) : nowNs();
        const xattrs = deserializeXattrs(entry.xattrs);
        if (entry.type === 'dir') {
          ensureDir(norm, false);
          const dirNode = vfs.get(norm);
          if (dirNode) {
            dirNode.mtime = mtime;
            if (xattrs) dirNode.xattrs = xattrs;
            else delete dirNode.xattrs;
          }
        } else if (entry.type === 'file') {
          ensureDir(parentDir(norm), false);
          const data = entry.data ? new Uint8Array(entry.data) : new Uint8Array(0);
          const node = { type: 'file', data, mtime };
          if (xattrs) node.xattrs = xattrs;
          vfs.set(norm, node);
        }
      }
    },
    exportEntries(filterFn) {
      const out = [];
      for (const [path, node] of vfs.entries()) {
        if (filterFn && !filterFn(path, node)) continue;
        const xattrs = serializeXattrs(node.xattrs);
        const rec = {
          path,
          type: node.type,
          data: node.type === 'file' ? (node.data ? node.data.slice() : new Uint8Array(0)) : undefined,
          mtime: String(node.mtime ?? 0n),
        };
        if (xattrs) rec.xattrs = xattrs;
        out.push(rec);
      }
      return out;
    },
    listPaths() {
      return Array.from(vfs.keys()).sort();
    },
  };
}
