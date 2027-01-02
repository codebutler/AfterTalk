// busybox-worker.mjs
// Self-contained WASI Preview 1 host and Worker entrypoint for running Yore's
// `sh.wasm` (BusyBox POSIX ash) and `busybox.wasm` (160 BusyBox applets) over
// the SharedArrayBuffer futex bridge (`sync-vfs-bridge.mjs`).
//
// Works seamlessly in BOTH:
//   - Browser Web Workers (`new Worker(url, { type: 'module' })`)
//   - Node `worker_threads` (for `node --test` unit tests)
//
// Worker -> Main messages:
//   { t: 'go', longBlock, descriptors } — SAB futex request awaiting main-thread service, its data if too long
//                          for the SAB, and for a program to start what the shell's descriptors stand for
//   { t: 'out', b }      — stdout Uint8Array chunk
//   { t: 'err', b }      — stderr Uint8Array chunk
//   { t: 'exit', code } — process exited with exit code
//   { t: 'copied', src, dst, isFolder } — `cp` has started to copy `src` to `dst`
//
// Main -> Worker start message:
//   { mode: 'sh'|'busybox', module, sab, argv, env, cwd, forkBlock,
//     blockingStdout, tty, stdinIsTty, hasTerminal, applets, descriptors }
//
// `descriptors` is `{ fds: [[fd, index]], entries }`. Descriptors with the same index are copies of each other
// and share one position in a file, which is the only number in `position`. That is shared memory, because programs
// that run at the same time, as the stages of a pipeline do, move on in the file together. An entry is one of:
//   { stream, isTty }      — number `stream` of the streams that the main thread keeps for this shell
//   { path, position, append } — an open file
//   { bytes, position }    — the text of a here-document
//   { terminal: true }     — `/dev/tty`

import { SyncVfsClient, NET_ERR, AT_END, movedOn, sharedPosition } from './sync-vfs-bridge.mjs';

const enc = new TextEncoder();
const dec = new TextDecoder();

// ── WASI Preview 1 Constants ────────────────────────────────────────────────
const WASI_ERRNO = {
  SUCCESS: 0,
  '2BIG': 1,
  ACCES: 2,
  AGAIN: 6,
  BADF: 8,
  BUSY: 10,
  EXIST: 20,
  FAULT: 21,
  FBIG: 22,
  INVAL: 28,
  IO: 29,
  ISDIR: 31,
  MSGSIZE: 35,
  NAMETOOLONG: 37,
  NOENT: 44,
  NOMEM: 48,
  NOSYS: 52,
  NOTDIR: 54,
  NOTEMPTY: 55,
  NOTSUP: 58,
  NXIO: 60,
  PERM: 63,
  PIPE: 64,
  RANGE: 68,
  ROFS: 69,
  SPIPE: 70,
  XDEV: 75,
};

const FILETYPE_UNKNOWN = 0;
const FILETYPE_CHARACTER_DEVICE = 2;
const FILETYPE_DIRECTORY = 3;
const FILETYPE_REGULAR_FILE = 4;

const OFLAGS_CREAT = 1;
const OFLAGS_DIRECTORY = 2;
const OFLAGS_EXCL = 4;
const OFLAGS_TRUNC = 8;

const FDFLAGS_APPEND = 1;

const FSTFLAGS_MTIM = 4;
const FSTFLAGS_MTIM_NOW = 8;

const WHENCE_SET = 0;
const WHENCE_CUR = 1;
const WHENCE_END = 2;

const PREOPENTYPE_DIR = 0;

const CLOCKID_REALTIME = 0;
const CLOCKID_MONOTONIC = 1;

const EVENTTYPE_CLOCK = 0;
const EVENTTYPE_FD_READ = 1;
const EVENTTYPE_FD_WRITE = 2;
const SUBCLOCKFLAGS_ABSTIME = 1;

const RIGHTS_FD_DATASYNC = 1n << 0n;
const RIGHTS_FD_READ = 1n << 1n;
const RIGHTS_FD_SEEK = 1n << 2n;
const RIGHTS_FD_FDSTAT_SET_FLAGS = 1n << 3n;
const RIGHTS_FD_SYNC = 1n << 4n;
const RIGHTS_FD_TELL = 1n << 5n;
const RIGHTS_FD_WRITE = 1n << 6n;
const RIGHTS_FD_ADVISE = 1n << 7n;
const RIGHTS_FD_ALLOCATE = 1n << 8n;
const RIGHTS_PATH_CREATE_DIRECTORY = 1n << 9n;
const RIGHTS_PATH_CREATE_FILE = 1n << 10n;
const RIGHTS_PATH_LINK_SOURCE = 1n << 11n;
const RIGHTS_PATH_LINK_TARGET = 1n << 12n;
const RIGHTS_PATH_OPEN = 1n << 13n;
const RIGHTS_FD_READDIR = 1n << 14n;
const RIGHTS_PATH_READLINK = 1n << 15n;
const RIGHTS_PATH_RENAME_SOURCE = 1n << 16n;
const RIGHTS_PATH_RENAME_TARGET = 1n << 17n;
const RIGHTS_PATH_FILESTAT_GET = 1n << 18n;
const RIGHTS_PATH_FILESTAT_SET_SIZE = 1n << 19n;
const RIGHTS_PATH_FILESTAT_SET_TIMES = 1n << 20n;
const RIGHTS_FD_FILESTAT_GET = 1n << 21n;
const RIGHTS_FD_FILESTAT_SET_SIZE = 1n << 22n;
const RIGHTS_FD_FILESTAT_SET_TIMES = 1n << 23n;
const RIGHTS_PATH_SYMLINK = 1n << 24n;
const RIGHTS_PATH_REMOVE_DIRECTORY = 1n << 25n;
const RIGHTS_PATH_UNLINK_FILE = 1n << 26n;
const RIGHTS_POLL_FD_READWRITE = 1n << 27n;

const FILE_RIGHTS =
  RIGHTS_FD_DATASYNC |
  RIGHTS_FD_READ |
  RIGHTS_FD_SEEK |
  RIGHTS_FD_FDSTAT_SET_FLAGS |
  RIGHTS_FD_SYNC |
  RIGHTS_FD_TELL |
  RIGHTS_FD_WRITE |
  RIGHTS_FD_ADVISE |
  RIGHTS_FD_ALLOCATE |
  RIGHTS_FD_FILESTAT_GET |
  RIGHTS_FD_FILESTAT_SET_SIZE |
  RIGHTS_FD_FILESTAT_SET_TIMES |
  RIGHTS_POLL_FD_READWRITE;

const DIR_RIGHTS =
  FILE_RIGHTS |
  RIGHTS_PATH_CREATE_DIRECTORY |
  RIGHTS_PATH_CREATE_FILE |
  RIGHTS_PATH_LINK_SOURCE |
  RIGHTS_PATH_LINK_TARGET |
  RIGHTS_PATH_OPEN |
  RIGHTS_FD_READDIR |
  RIGHTS_PATH_READLINK |
  RIGHTS_PATH_RENAME_SOURCE |
  RIGHTS_PATH_RENAME_TARGET |
  RIGHTS_PATH_FILESTAT_GET |
  RIGHTS_PATH_FILESTAT_SET_SIZE |
  RIGHTS_PATH_FILESTAT_SET_TIMES |
  RIGHTS_PATH_SYMLINK |
  RIGHTS_PATH_REMOVE_DIRECTORY |
  RIGHTS_PATH_UNLINK_FILE;

// ── Helpers ─────────────────────────────────────────────────────────────────

class WasiExit extends Error {
  constructor(code) {
    super(`WASI proc_exit(${code})`);
    this.code = code | 0;
  }
}

function errnoOf(err) {
  const code = err && typeof err === 'object' && typeof err.code === 'string'
    ? err.code.replace(/^E/, '')
    : '';
  return WASI_ERRNO[code] ?? WASI_ERRNO.IO;
}

/** What a program would print for one of the errors that storing a file can give. */
function errnoText(errno) {
  switch (errno) {
    case WASI_ERRNO.ACCES: return 'Permission denied';
    case WASI_ERRNO.NOENT: return 'No such file or directory';
    case WASI_ERRNO.ROFS: return 'Read-only file system';
    default: return 'I/O error';
  }
}

export function joinVfs(base, rel) {
  const abs = rel.startsWith('/') ? rel : (base === '/' ? '' : base) + '/' + rel;
  const parts = [];
  for (const seg of abs.split('/')) {
    if (seg === '' || seg === '.') continue;
    if (seg === '..') parts.pop();
    else parts.push(seg);
  }
  return '/' + parts.join('/');
}

/** Whether `rel` can only be a folder: POSIX resolves a path that ends in a slash as if "." followed (4.13). */
function namesFolder(rel) {
  return ['', '.', '..'].includes(rel.split('/').at(-1));
}

function parentOf(p) {
  return joinVfs(p, '..');
}

function inoFor(p) {
  let h = 2166136261 >>> 0;
  for (let i = 0; i < p.length; i++) {
    h ^= p.charCodeAt(i);
    h = Math.imul(h, 16777619) >>> 0;
  }
  return BigInt(h || 1);
}

function ftOf(type) {
  return type === 'dir' ? FILETYPE_DIRECTORY : FILETYPE_REGULAR_FILE;
}

function writeFdstat(view, ptr, filetype, flags, rightsBase, rightsInh) {
  view.setUint8(ptr, filetype);
  view.setUint8(ptr + 1, 0);
  view.setUint16(ptr + 2, flags, true);
  view.setUint32(ptr + 4, 0, true);
  view.setBigUint64(ptr + 8, rightsBase, true);
  view.setBigUint64(ptr + 16, rightsInh, true);
}

function writeFilestat(view, ptr, { dev = 0n, ino = 1n, filetype = FILETYPE_REGULAR_FILE, nlink = 1n, size = 0n, atim = 0n, mtim = 0n, ctim = 0n }) {
  view.setBigUint64(ptr, dev, true);
  view.setBigUint64(ptr + 8, ino, true);
  view.setUint8(ptr + 16, filetype);
  // Zero padding bytes 17..23
  for (let i = 17; i < 24; i++) view.setUint8(ptr + i, 0);
  view.setBigUint64(ptr + 24, nlink, true);
  view.setBigUint64(ptr + 32, size, true);
  view.setBigUint64(ptr + 40, atim, true);
  view.setBigUint64(ptr + 48, mtim, true);
  view.setBigUint64(ptr + 56, ctim, true);
}

function statToFilestat(path, st) {
  const mtim = Number.isFinite(st.modifiedAt) && st.modifiedAt >= 0
    ? BigInt(Math.trunc(st.modifiedAt)) * 1_000_000n
    : 0n;
  return {
    dev: 0n,
    ino: inoFor(path),
    filetype: ftOf(st.type),
    nlink: 1n,
    size: BigInt(st.size || 0),
    atim: mtim,
    mtim,
    ctim: mtim,
  };
}

// Private SAB for zero-CPU `Atomics.wait` sleep inside `poll_oneoff` (for BusyBox `sleep`/`usleep`).
const sleepInt32 = typeof SharedArrayBuffer === 'function'
  ? new Int32Array(new SharedArrayBuffer(4))
  : null;

function waitMs(ms) {
  if (ms <= 0) return;
  if (sleepInt32) {
    try {
      Atomics.wait(sleepInt32, 0, 0, ms);
      return;
    } catch {
      /* fallback if called on main thread */
    }
  }
  const end = Date.now() + ms;
  while (Date.now() < end) { /* spin fallback */ }
}

// ── File Descriptor Implementations ─────────────────────────────────────────

export class BytesStdin {
  constructor(bytes) {
    this.data = bytes ?? new Uint8Array(0);
    this.position = new BigInt64Array(1);
  }
  get pos() { return Number(this.position[0]); }
  set pos(pos) { this.position[0] = BigInt(pos); }
  fd_fdstat_get() {
    return { ret: 0, filetype: FILETYPE_UNKNOWN, flags: 0, rightsBase: RIGHTS_FD_READ, rightsInh: 0n };
  }
  fd_filestat_get() {
    return { ret: 0, filestat: { ino: 0n, filetype: FILETYPE_UNKNOWN, size: BigInt(this.data.length) } };
  }
  fd_seek() { return { ret: WASI_ERRNO.SPIPE, offset: 0n }; }
  fd_tell() { return { ret: WASI_ERRNO.SPIPE, offset: 0n }; }
  fd_read(size) {
    const slice = this.data.slice(this.pos, this.pos + size);
    this.pos += slice.length;
    return { ret: 0, data: slice };
  }
  fd_close() { return 0; }
}

export class BlockingStdin {
  constructor(read, tty = true) {
    this.read = read;
    this.filetype = tty ? FILETYPE_CHARACTER_DEVICE : FILETYPE_UNKNOWN;
  }
  fd_fdstat_get() {
    return { ret: 0, filetype: this.filetype, flags: 0, rightsBase: RIGHTS_FD_READ | RIGHTS_POLL_FD_READWRITE, rightsInh: 0n };
  }
  fd_filestat_get() {
    return { ret: 0, filestat: { ino: 0n, filetype: this.filetype, size: 0n } };
  }
  fd_seek() { return { ret: WASI_ERRNO.SPIPE, offset: 0n }; }
  fd_tell() { return { ret: WASI_ERRNO.SPIPE, offset: 0n }; }
  fd_read(size) {
    return { ret: 0, data: this.read(size) };
  }
  fd_close() { return 0; }
}

export class BlockingStdout {
  constructor(write, tty = true) {
    this.write = write;
    this.filetype = tty ? FILETYPE_CHARACTER_DEVICE : FILETYPE_UNKNOWN;
  }
  fd_fdstat_get() {
    return { ret: 0, filetype: this.filetype, flags: 0, rightsBase: RIGHTS_FD_WRITE, rightsInh: 0n };
  }
  fd_filestat_get() {
    return { ret: 0, filestat: { ino: 0n, filetype: this.filetype, size: 0n } };
  }
  fd_seek() { return { ret: WASI_ERRNO.SPIPE, offset: 0n }; }
  fd_tell() { return { ret: WASI_ERRNO.SPIPE, offset: 0n }; }
  fd_write(data) {
    return { ret: 0, nwritten: this.write(data.slice()) };
  }
  fd_close() { return 0; }
}

class SinkStdout {
  constructor(onWrite, tty = true, stream = 1) {
    this.onWrite = onWrite;
    this.stream = stream;
    this.filetype = tty ? FILETYPE_CHARACTER_DEVICE : FILETYPE_UNKNOWN;
  }
  fd_fdstat_get() {
    return { ret: 0, filetype: this.filetype, flags: 0, rightsBase: RIGHTS_FD_WRITE, rightsInh: 0n };
  }
  fd_filestat_get() {
    return { ret: 0, filestat: { ino: 0n, filetype: this.filetype, size: 0n } };
  }
  fd_seek() { return { ret: WASI_ERRNO.SPIPE, offset: 0n }; }
  fd_tell() { return { ret: WASI_ERRNO.SPIPE, offset: 0n }; }
  fd_write(data) {
    this.onWrite(data.slice());
    return { ret: 0, nwritten: data.byteLength };
  }
  fd_close() { return 0; }
}

/** One of the streams that the main thread keeps for a forked shell: a pipe, the terminal or a `$(...)`. */
class HostStream {
  constructor(client, stream, tty) {
    this.client = client;
    this.stream = stream;
    this.filetype = tty ? FILETYPE_CHARACTER_DEVICE : FILETYPE_UNKNOWN;
  }
  fd_fdstat_get() {
    return {
      ret: 0,
      filetype: this.filetype,
      flags: 0,
      rightsBase: RIGHTS_FD_READ | RIGHTS_FD_WRITE | RIGHTS_POLL_FD_READWRITE,
      rightsInh: 0n,
    };
  }
  fd_filestat_get() {
    return { ret: 0, filestat: { ino: 0n, filetype: this.filetype, size: 0n } };
  }
  fd_seek() { return { ret: WASI_ERRNO.SPIPE, offset: 0n }; }
  fd_tell() { return { ret: WASI_ERRNO.SPIPE, offset: 0n }; }
  fd_read(size) { return { ret: 0, data: this.client.readStdin(size, this.stream) }; }
  fd_write(data) { return { ret: 0, nwritten: this.client.writeStdout(data, this.stream) }; }
  fd_close() { return 0; }
}

export class TerminalFd {
  constructor(terminal, rights = FILE_RIGHTS) {
    this.terminal = terminal;
    this.rights = rights;
  }
  fd_fdstat_get() {
    return { ret: 0, filetype: FILETYPE_CHARACTER_DEVICE, flags: 0, rightsBase: this.rights, rightsInh: this.rights };
  }
  fd_filestat_get() {
    return { ret: 0, filestat: { ino: inoFor('/dev/tty'), filetype: FILETYPE_CHARACTER_DEVICE, size: 0n } };
  }
  fd_read(size) {
    if (!(this.rights & RIGHTS_FD_READ)) return { ret: WASI_ERRNO.BADF, data: new Uint8Array(0) };
    return { ret: 0, data: size === 0 ? new Uint8Array(0) : this.terminal.read(size) };
  }
  fd_write(bytes) {
    if (!(this.rights & RIGHTS_FD_WRITE)) return { ret: WASI_ERRNO.BADF, nwritten: 0 };
    return { ret: 0, nwritten: this.terminal.write(bytes) };
  }
  fd_seek() { return { ret: WASI_ERRNO.SPIPE, offset: 0n }; }
  fd_tell() { return { ret: WASI_ERRNO.SPIPE, offset: 0n }; }
  fd_close() { return 0; }
}

class SyncVfsFile {
  constructor(vfs, path, append = false, wrote = false) {
    this.vfs = vfs;
    this.path = path;
    this.append = append;
    this.position = new BigInt64Array(1);
    if (append) this.pos = BigInt(vfs.stat(path)?.size ?? 0);
    /** Whether the file system took the first piece of data that the shell wrote. See `fd_write`. */
    this.accepted = false;
    /** Whether there are changes that `store()` must store. */
    this.wrote = wrote;
  }
  get pos() { return Atomics.load(this.position, 0); }
  set pos(pos) { Atomics.store(this.position, 0, pos); }
  _size() {
    return BigInt(this.vfs.stat(this.path)?.size ?? 0);
  }
  /** Stores what was written. The file system holds writes back until then, so this can fail. */
  store() {
    if (!this.wrote || !this.vfs.close) return 0;
    this.wrote = false;
    try {
      this.vfs.close(this.path);
      return 0;
    } catch (e) {
      return errnoOf(e);
    }
  }
  fd_fdstat_get() {
    return {
      ret: 0,
      filetype: FILETYPE_REGULAR_FILE,
      flags: this.append ? FDFLAGS_APPEND : 0,
      rightsBase: FILE_RIGHTS,
      rightsInh: FILE_RIGHTS,
    };
  }
  fd_filestat_get() {
    try {
      const st = this.vfs.stat(this.path);
      return st
        ? { ret: 0, filestat: statToFilestat(this.path, st) }
        : { ret: WASI_ERRNO.NOENT, filestat: null };
    } catch (e) {
      return { ret: errnoOf(e), filestat: null };
    }
  }
  fd_read(size) {
    try {
      const maxChunk = Math.max(4096, (this.vfs.capacity || 1048576) - 4096);
      const want = Math.min(size, maxChunk);
      let from;
      let data;
      // When another program has read the same bytes meanwhile, they are its own.
      do {
        from = this.pos;
        data = this.vfs.read(this.path, Number(from), want);
      } while (!movedOn(this.position, from, data.length));
      return { ret: 0, data };
    } catch (e) {
      return { ret: errnoOf(e), data: new Uint8Array(0) };
    }
  }
  fd_pread(size, offset) {
    try {
      const maxChunk = Math.max(4096, (this.vfs.capacity || 1048576) - 4096);
      const want = Math.min(size, maxChunk);
      return { ret: 0, data: this.vfs.read(this.path, Number(offset), want) };
    } catch (e) {
      return { ret: errnoOf(e), data: new Uint8Array(0) };
    }
  }
  fd_write(data) {
    try {
      const maxChunk = Math.max(4096, (this.vfs.capacity || 1048576) - 4096);
      let written = 0;
      while (written < data.length) {
        const chunk = data.subarray(written, Math.min(data.length, written + maxChunk));
        this.wrote = true;
        // Another program may write here at the same time, so this takes its place in the file first.
        const at = this.append ? AT_END : Number(Atomics.add(this.position, 0, BigInt(chunk.length)));
        const n = this.vfs.write(this.path, at, chunk);
        written += n;
        if (n === 0) break;
      }
      if (this.append) this.pos = this._size();
      return { ret: 0, nwritten: written };
    } catch (e) {
      return { ret: errnoOf(e), nwritten: 0 };
    }
  }
  fd_pwrite(data, offset) {
    try {
      const maxChunk = Math.max(4096, (this.vfs.capacity || 1048576) - 4096);
      let written = 0;
      let curOff = Number(offset);
      while (written < data.length) {
        const chunk = data.subarray(written, Math.min(data.length, written + maxChunk));
        this.wrote = true;
        const n = this.vfs.write(this.path, curOff, chunk);
        curOff += n;
        written += n;
        if (n === 0) break;
      }
      return { ret: 0, nwritten: written };
    } catch (e) {
      return { ret: errnoOf(e), nwritten: 0 };
    }
  }
  fd_seek(offset, whence) {
    let p;
    if (whence === WHENCE_SET) p = offset;
    else if (whence === WHENCE_CUR) p = this.pos + offset;
    else if (whence === WHENCE_END) p = this._size() + offset;
    else return { ret: WASI_ERRNO.INVAL, offset: 0n };
    if (p < 0n) return { ret: WASI_ERRNO.INVAL, offset: 0n };
    this.pos = p;
    return { ret: 0, offset: p };
  }
  fd_tell() {
    return { ret: 0, offset: this.pos };
  }
  fd_filestat_set_size(size) {
    try {
      this.wrote = true;
      this.vfs.truncate(this.path, Number(size));
      return 0;
    } catch (e) {
      return errnoOf(e);
    }
  }
  fd_allocate(offset, len) {
    const need = Number(offset + len);
    try {
      if (Number(this._size()) < need) {
        this.wrote = true;
        this.vfs.truncate(this.path, need);
      }
      return 0;
    } catch (e) {
      return errnoOf(e);
    }
  }
  fd_sync() {
    if (!this.vfs.sync) return WASI_ERRNO.NOSYS;
    try {
      this.vfs.sync();
      return 0;
    } catch (e) {
      return errnoOf(e);
    }
  }
  fd_close() { return this.store(); }
}

class SyncVfsDir {
  constructor(vfs, path, prestatName = null, terminal = undefined) {
    this.vfs = vfs;
    this.path = path;
    this.prestatName = prestatName;
    this.terminal = terminal;
    /** What `fd_readdir` is going through. */
    this.listing = null;
  }
  fd_fdstat_get() {
    return { ret: 0, filetype: FILETYPE_DIRECTORY, flags: 0, rightsBase: DIR_RIGHTS, rightsInh: DIR_RIGHTS };
  }
  fd_filestat_get() {
    try {
      const st = this.vfs.stat(this.path) ?? { type: 'dir', size: 0 };
      return { ret: 0, filestat: statToFilestat(this.path, st) };
    } catch (e) {
      return { ret: errnoOf(e), filestat: null };
    }
  }
  fd_sync() {
    if (!this.vfs.sync) return WASI_ERRNO.NOSYS;
    try {
      this.vfs.sync();
      return 0;
    } catch (e) {
      return errnoOf(e);
    }
  }
  getEntries() {
    if (this.path === '/dev') {
      const base = this.vfs.stat('/dev')?.type === 'dir' ? this.vfs.list('/dev') : [];
      const devices = ['stderr', 'stdin', 'stdout', 'tty'];
      const filtered = base.filter((e) => !devices.includes(e.name));
      return [...filtered, ...devices.map((name) => ({ name, type: 'tty' }))];
    }
    return this.vfs.list(this.path);
  }
  path_filestat_get(pathStr) {
    const p = joinVfs(this.path, pathStr);
    if (p === '/dev/tty') {
      return { ret: 0, filestat: { ino: inoFor(p), filetype: FILETYPE_CHARACTER_DEVICE, size: 0n } };
    }
    try {
      const st = p === '/dev' ? { type: 'dir', size: 0 } : this.vfs.stat(p);
      if (!st) return { ret: WASI_ERRNO.NOENT, filestat: null };
      if (st.type !== 'dir' && namesFolder(pathStr)) return { ret: WASI_ERRNO.NOTDIR, filestat: null };
      return { ret: 0, filestat: statToFilestat(p, st) };
    } catch (e) {
      return { ret: errnoOf(e), filestat: null };
    }
  }
  path_open(pathStr, oflags, rightsBase, fdFlags) {
    const p = joinVfs(this.path, pathStr);
    const wantDir = (oflags & OFLAGS_DIRECTORY) === OFLAGS_DIRECTORY;
    const creat = (oflags & OFLAGS_CREAT) === OFLAGS_CREAT;
    const excl = (oflags & OFLAGS_EXCL) === OFLAGS_EXCL;
    const trunc = (oflags & OFLAGS_TRUNC) === OFLAGS_TRUNC;

    if (p === '/dev/tty') {
      if (!this.terminal) return { ret: WASI_ERRNO.NXIO, fd_obj: null };
      if (wantDir) return { ret: WASI_ERRNO.NOTDIR, fd_obj: null };
      if (creat && excl) return { ret: WASI_ERRNO.EXIST, fd_obj: null };
      return { ret: 0, fd_obj: new TerminalFd(this.terminal, rightsBase || FILE_RIGHTS) };
    }

    let st;
    try {
      st = p === '/dev' ? { type: 'dir', size: 0 } : this.vfs.stat(p);
    } catch (e) {
      return { ret: errnoOf(e), fd_obj: null };
    }

    if (st && excl) return { ret: WASI_ERRNO.EXIST, fd_obj: null };
    if (!st) {
      if (!creat) return { ret: WASI_ERRNO.NOENT, fd_obj: null };
      if (!wantDir && namesFolder(pathStr)) return { ret: WASI_ERRNO.ISDIR, fd_obj: null };
      try {
        if (wantDir) this.vfs.mkdir(p);
        else this.vfs.write(p, 0, new Uint8Array(0));
        st = this.vfs.stat(p);
      } catch (e) {
        return { ret: errnoOf(e), fd_obj: null };
      }
      if (!st) return { ret: WASI_ERRNO.IO, fd_obj: null };
    }

    if ((wantDir || namesFolder(pathStr)) && st.type !== 'dir') return { ret: WASI_ERRNO.NOTDIR, fd_obj: null };
    if (st.type === 'dir') {
      return { ret: 0, fd_obj: new SyncVfsDir(this.vfs, p, null, this.terminal) };
    }
    if (trunc) {
      try {
        this.vfs.truncate(p, 0);
      } catch (e) {
        return { ret: errnoOf(e), fd_obj: null };
      }
    }
    const append = (fdFlags & FDFLAGS_APPEND) === FDFLAGS_APPEND;
    return { ret: 0, fd_obj: new SyncVfsFile(this.vfs, p, append, trunc) };
  }
  path_create_directory(pathStr) {
    try {
      this.vfs.mkdir(joinVfs(this.path, pathStr));
      return 0;
    } catch (e) {
      return errnoOf(e);
    }
  }
  path_unlink_file(pathStr) {
    const p = joinVfs(this.path, pathStr);
    try {
      const st = this.vfs.stat(p);
      if (!st) return WASI_ERRNO.NOENT;
      if (st.type === 'dir') return WASI_ERRNO.ISDIR;
      this.vfs.remove(p);
      return 0;
    } catch (e) {
      return errnoOf(e);
    }
  }
  path_remove_directory(pathStr) {
    const p = joinVfs(this.path, pathStr);
    try {
      const st = this.vfs.stat(p);
      if (!st) return WASI_ERRNO.NOENT;
      if (st.type !== 'dir') return WASI_ERRNO.NOTDIR;
      this.vfs.remove(p);
      return 0;
    } catch (e) {
      return errnoOf(e);
    }
  }
  fd_close() { return 0; }
}

/** The names in `/dev` that stand for a descriptor of the program that opens them. */
const STD_DEVICES = new Map([['/dev/stdin', 0], ['/dev/stdout', 1], ['/dev/stderr', 2]]);

/** The highest descriptor that a user can name in a redirection (`2>&1`) and its programs get. */
const LAST_USER_FD = 9;

/** What the descriptors of the shell stand for, as `descriptors` above, and the object behind each entry. */
function describeDescriptors(fds) {
  const table = { fds: [], entries: [] };
  const objects = [];
  for (let fd = 0; fd <= LAST_USER_FD; fd++) {
    const object = fds[fd];
    let index = objects.indexOf(object);
    if (index < 0) {
      let entry;
      if (object instanceof HostStream) entry = { stream: object.stream };
      else if (object instanceof BlockingStdin) entry = { stream: 0 };
      else if (object instanceof SinkStdout) entry = { stream: object.stream };
      else if (object instanceof SyncVfsFile) entry = { path: object.path, position: object.position, append: object.append };
      else if (object instanceof BytesStdin) entry = { bytes: object.data, position: object.position };
      else if (object instanceof TerminalFd) entry = { terminal: true };
      else continue;
      if (entry.position) entry.position = object.position = sharedPosition(entry.position);
      index = objects.push(object) - 1;
      table.entries.push(entry);
    }
    table.fds.push([fd, index]);
  }
  return { table, objects };
}

/** The objects for `descriptors` in a forked shell. */
function openDescriptors({ entries }, client, terminal) {
  return entries.map((entry) => {
    if (entry.stream !== undefined) return new HostStream(client, entry.stream, entry.isTty);
    if (entry.terminal) return new TerminalFd(terminal);
    if (entry.bytes) {
      const text = new BytesStdin(entry.bytes);
      text.position = entry.position;
      return text;
    }
    const file = new SyncVfsFile(client, entry.path, entry.append);
    file.position = entry.position;
    return file;
  });
}

/**
 * Finds out what `cp` copies to what from the files that it opens: BusyBox opens the source and then
 * the copy, and reads a folder right after it has made the copy of it (`copy_file()`, libbb/copy_file.c).
 */
class CopyTracker {
  constructor(onCopy) {
    this.onCopy = onCopy;
    this.source = null;
    this.newFolder = null;
  }

  opened(path, file, oflags) {
    if (file instanceof SyncVfsDir) {
      if (this.newFolder) this.onCopy({ src: path, dst: this.newFolder, isFolder: true });
      this.newFolder = null;
    } else if (oflags & (OFLAGS_CREAT | OFLAGS_TRUNC)) {
      if (this.source) this.onCopy({ src: this.source, dst: path, isFolder: false });
      this.source = null;
    } else {
      this.source = path;
    }
  }

  madeFolder(path) {
    this.newFolder = path;
  }
}

// ── WASI Preview 1 Runner ───────────────────────────────────────────────────

export function runWasi({
  module,
  argv,
  env = {},
  cwd = '/',
  syncVfs,
  stdin,
  stdinFd,
  stdoutFd,
  stdoutIsTty = true,
  onStdout,
  onStderr,
  extraImports = {},
  onInstance,
  onWasi,
  terminal,
  inheritedFds,
  runCommand,
  onCopy,
}) {
  const normCwd = joinVfs('/', cwd || '/');
  const copyTracker = new CopyTracker(onCopy);
  const envPairs = Object.entries({ PWD: normCwd, ...env }).map(([k, v]) => `${k}=${v}`);
  const argvBytes = argv.map((a) => enc.encode(`${a}\0`));
  const envBytes = envPairs.map((e) => enc.encode(`${e}\0`));

  const fds = inheritedFds
    ? inheritedFds.slice()
    : [
        stdinFd ?? new BytesStdin(stdin),
        stdoutFd ?? new SinkStdout(onStdout ?? (() => {}), stdoutIsTty),
        new SinkStdout(onStderr ?? (() => {}), stdoutIsTty, 2),
        new SyncVfsDir(syncVfs, '/', '/', terminal),
        new SyncVfsDir(syncVfs, normCwd, normCwd, terminal),
      ];

  // The C library opens every path from these two. `exec 3>file` puts a file in the place of the first.
  const preopens = argv[0] === 'sh' ? [, , , fds[3], fds[4]] : [];
  const dirAt = (fd) => preopens[fd] ?? fds[fd];
  const firstFreeFd = Math.max(3, preopens.length);

  let memory = null;
  const memU8 = () => new Uint8Array(memory.buffer);
  const memView = () => new DataView(memory.buffer);

  function allocFd(obj) {
    for (let i = firstFreeFd; i < fds.length; i++) {
      if (!fds[i]) {
        fds[i] = obj;
        return i;
      }
    }
    fds.push(obj);
    return fds.length - 1;
  }

  function readGuestStr(ptr, len) {
    return dec.decode(memU8().subarray(ptr, ptr + len));
  }

  function readGuestCStr(ptr) {
    const u8 = memU8();
    if (ptr < 0 || ptr >= u8.length) throw new Error('Invalid guest string ptr');
    const end = u8.indexOf(0, ptr);
    if (end < 0) throw new Error('Unterminated guest string');
    return dec.decode(u8.subarray(ptr, end));
  }

  function readIovecs(iovsPtr, iovsLen) {
    const view = memView();
    const out = [];
    for (let i = 0; i < iovsLen; i++) {
      const base = iovsPtr + i * 8;
      out.push({
        ptr: view.getUint32(base, true),
        len: view.getUint32(base + 4, true),
      });
    }
    return out;
  }

  /** Stores a file and tells the user when that fails, for callers that can't pass the error on. */
  function storeFailed(file) {
    const errno = file.store();
    if (errno === 0) return false;
    onStderr?.(enc.encode(`${argv.at(argv[0] === 'busybox' ? 1 : 0)}: can't save '${file.path}': ${errnoText(errno)}\n`));
    return true;
  }

  /** Sets the modification date of an item. The file system keeps no date of the last access. */
  function setModifiedAt(vfs, path, mtim, flags) {
    let ms;
    if (flags & FSTFLAGS_MTIM) ms = Math.max(0, Number(BigInt(mtim) / 1_000_000n));
    else if (flags & FSTFLAGS_MTIM_NOW) ms = Date.now();
    else return 0;
    try {
      vfs.setModifiedAt(path, ms);
      return 0;
    } catch (e) {
      const errno = errnoOf(e);
      // A mounted volume takes no dates. `cp -p` and `mv` still copied the file, so only `touch` says so.
      const program = argv.at(argv[0] === 'busybox' ? 1 : 0);
      return errno === WASI_ERRNO.NOTSUP && program !== 'touch' ? 0 : errno;
    }
  }

  /** Closes what a descriptor stood for, unless another descriptor still stands for it. */
  function closeEntry(entry) {
    if (fds.includes(entry)) return 0;
    // The shell ignores errors when it closes what `>` opened.
    if (argv[0] === 'sh' && entry instanceof SyncVfsFile) storeFailed(entry);
    return entry.fd_close?.() ?? 0;
  }

  const wasiRuntime = { fds };
  onWasi?.(wasiRuntime);

  const wasiImport = {
    args_sizes_get(argcPtr, argvBufSizePtr) {
      const view = memView();
      view.setUint32(argcPtr, argvBytes.length, true);
      let total = 0;
      for (const b of argvBytes) total += b.length;
      view.setUint32(argvBufSizePtr, total, true);
      return 0;
    },
    args_get(argvPtr, argvBufPtr) {
      const view = memView();
      const u8 = memU8();
      let bufOff = argvBufPtr;
      for (let i = 0; i < argvBytes.length; i++) {
        view.setUint32(argvPtr + i * 4, bufOff, true);
        u8.set(argvBytes[i], bufOff);
        bufOff += argvBytes[i].length;
      }
      return 0;
    },
    environ_sizes_get(countPtr, bufSizePtr) {
      const view = memView();
      view.setUint32(countPtr, envBytes.length, true);
      let total = 0;
      for (const b of envBytes) total += b.length;
      view.setUint32(bufSizePtr, total, true);
      return 0;
    },
    environ_get(environPtr, environBufPtr) {
      const view = memView();
      const u8 = memU8();
      let bufOff = environBufPtr;
      for (let i = 0; i < envBytes.length; i++) {
        view.setUint32(environPtr + i * 4, bufOff, true);
        u8.set(envBytes[i], bufOff);
        bufOff += envBytes[i].length;
      }
      return 0;
    },
    clock_time_get(clockId, _precision, timePtr) {
      const view = memView();
      let ns;
      if (clockId === CLOCKID_REALTIME) {
        ns = BigInt(Date.now()) * 1_000_000n;
      } else {
        const ms = typeof performance !== 'undefined' ? performance.now() : Date.now();
        ns = BigInt(Math.floor(ms * 1_000_000));
      }
      view.setBigUint64(timePtr, ns, true);
      return 0;
    },
    random_get(bufPtr, bufLen) {
      const u8 = memU8();
      let off = 0;
      while (off < bufLen) {
        const chunk = Math.min(65536, bufLen - off);
        const slice = new Uint8Array(chunk);
        globalThis.crypto.getRandomValues(slice);
        u8.set(slice, bufPtr + off);
        off += chunk;
      }
      return 0;
    },
    sched_yield() {
      return 0;
    },
    proc_exit(code) {
      throw new WasiExit(code);
    },
    fd_prestat_get(fd, prestatPtr) {
      const entry = dirAt(fd);
      if (!entry || !(entry instanceof SyncVfsDir) || entry.prestatName == null) {
        return WASI_ERRNO.BADF;
      }
      const nameBytes = enc.encode(entry.prestatName);
      const view = memView();
      view.setUint8(prestatPtr, PREOPENTYPE_DIR);
      view.setUint32(prestatPtr + 4, nameBytes.length, true);
      return 0;
    },
    fd_prestat_dir_name(fd, pathPtr, pathLen) {
      const entry = dirAt(fd);
      if (!entry || !(entry instanceof SyncVfsDir) || entry.prestatName == null) {
        return WASI_ERRNO.BADF;
      }
      const nameBytes = enc.encode(entry.prestatName);
      if (pathLen < nameBytes.length) return WASI_ERRNO.NAMETOOLONG;
      memU8().set(nameBytes, pathPtr);
      return 0;
    },
    fd_fdstat_get(fd, bufPtr) {
      const entry = fds[fd] ?? preopens[fd];
      if (!entry) return WASI_ERRNO.BADF;
      const r = entry.fd_fdstat_get();
      if (r.ret !== 0) return r.ret;
      writeFdstat(memView(), bufPtr, r.filetype, r.flags, r.rightsBase, r.rightsInh);
      return 0;
    },
    fd_filestat_get(fd, bufPtr) {
      const entry = fds[fd];
      if (!entry) return WASI_ERRNO.BADF;
      const r = entry.fd_filestat_get();
      if (r.ret !== 0) return r.ret;
      writeFilestat(memView(), bufPtr, r.filestat);
      return 0;
    },
    fd_filestat_set_size(fd, size) {
      const entry = fds[fd];
      if (!entry) return WASI_ERRNO.BADF;
      if (typeof entry.fd_filestat_set_size !== 'function') return WASI_ERRNO.BADF;
      return entry.fd_filestat_set_size(BigInt(size));
    },
    fd_filestat_set_times(fd, _atim, mtim, flags) {
      const entry = fds[fd];
      if (!entry) return WASI_ERRNO.BADF;
      const hasDate = entry instanceof SyncVfsFile || entry instanceof SyncVfsDir;
      return hasDate ? setModifiedAt(entry.vfs, entry.path, mtim, flags) : 0;
    },
    fd_allocate(fd, offset, len) {
      const entry = fds[fd];
      if (!entry) return WASI_ERRNO.BADF;
      if (typeof entry.fd_allocate !== 'function') return WASI_ERRNO.BADF;
      return entry.fd_allocate(BigInt(offset), BigInt(len));
    },
    fd_sync(fd) {
      const entry = fds[fd];
      if (!entry) return WASI_ERRNO.BADF;
      return typeof entry.fd_sync === 'function' ? entry.fd_sync() : 0;
    },
    fd_datasync(fd) {
      const entry = fds[fd];
      if (!entry) return WASI_ERRNO.BADF;
      return typeof entry.fd_sync === 'function' ? entry.fd_sync() : 0;
    },
    fd_close(fd) {
      const entry = fds[fd];
      if (!entry) return WASI_ERRNO.BADF;
      fds[fd] = null;
      return closeEntry(entry);
    },
    /**
     * WASI has no `dup()`, so ash's `dup2()` arrives here too. ash closes the source itself when it is done
     * with it, so for ash this copies: POSIX 2.7.6 keeps both descriptors of `>&2` open.
     */
    fd_renumber(from, to) {
      const entry = fds[from];
      if (!entry) return WASI_ERRNO.BADF;
      if (from === to) return 0;
      const replaced = fds[to];
      fds[to] = entry;
      if (argv[0] !== 'sh') fds[from] = null;
      // POSIX dup2() ignores errors of this close, so the user is told here.
      if (replaced instanceof SyncVfsFile) {
        if (!fds.includes(replaced)) storeFailed(replaced);
      } else if (replaced) {
        closeEntry(replaced);
      }
      return 0;
    },
    fd_seek(fd, offset, whence, newOffsetPtr) {
      const entry = fds[fd];
      if (!entry) return WASI_ERRNO.BADF;
      if (typeof entry.fd_seek !== 'function') return WASI_ERRNO.ISDIR;
      const r = entry.fd_seek(BigInt(offset), whence);
      if (r.ret !== 0) return r.ret;
      memView().setBigUint64(newOffsetPtr, r.offset, true);
      return 0;
    },
    fd_tell(fd, offsetPtr) {
      const entry = fds[fd];
      if (!entry) return WASI_ERRNO.BADF;
      if (typeof entry.fd_tell !== 'function') return WASI_ERRNO.ISDIR;
      const r = entry.fd_tell();
      if (r.ret !== 0) return r.ret;
      memView().setBigUint64(offsetPtr, r.offset, true);
      return 0;
    },
    fd_read(fd, iovsPtr, iovsLen, nreadPtr) {
      const entry = fds[fd];
      if (entry instanceof SyncVfsDir) return WASI_ERRNO.ISDIR;
      if (!entry || typeof entry.fd_read !== 'function') return WASI_ERRNO.BADF;
      const iovs = readIovecs(iovsPtr, iovsLen);
      let totalRead = 0;
      for (const iov of iovs) {
        if (iov.len === 0) continue;
        const r = entry.fd_read(iov.len);
        if (r.ret !== 0) return r.ret;
        if (r.data.length > 0) {
          memU8().set(r.data.subarray(0, iov.len), iov.ptr);
          totalRead += Math.min(r.data.length, iov.len);
        }
        if (r.data.length < iov.len) break;
      }
      memView().setUint32(nreadPtr, totalRead, true);
      return 0;
    },
    fd_pread(fd, iovsPtr, iovsLen, offset, nreadPtr) {
      const entry = fds[fd];
      if (!entry || typeof entry.fd_pread !== 'function') return WASI_ERRNO.BADF;
      const iovs = readIovecs(iovsPtr, iovsLen);
      let totalRead = 0;
      let curOff = BigInt(offset);
      for (const iov of iovs) {
        if (iov.len === 0) continue;
        const r = entry.fd_pread(iov.len, curOff);
        if (r.ret !== 0) return r.ret;
        if (r.data.length > 0) {
          memU8().set(r.data.subarray(0, iov.len), iov.ptr);
          const got = Math.min(r.data.length, iov.len);
          totalRead += got;
          curOff += BigInt(got);
        }
        if (r.data.length < iov.len) break;
      }
      memView().setUint32(nreadPtr, totalRead, true);
      return 0;
    },
    fd_write(fd, iovsPtr, iovsLen, nwrittenPtr) {
      const entry = fds[fd];
      if (!entry || typeof entry.fd_write !== 'function') return WASI_ERRNO.BADF;
      const iovs = readIovecs(iovsPtr, iovsLen);
      let totalLen = 0;
      for (const iov of iovs) totalLen += iov.len;
      let totalWritten = 0;
      if (totalLen > 0) {
        // Coalesce scatter-gather iovecs into one write call to avoid extra SAB round-trips.
        const combined = new Uint8Array(totalLen);
        const u8 = memU8();
        let off = 0;
        for (const iov of iovs) {
          if (iov.len === 0) continue;
          combined.set(u8.subarray(iov.ptr, iov.ptr + iov.len), off);
          off += iov.len;
        }
        const r = entry.fd_write(combined);
        // The shell ignores errors when it closes what `>` opened, so that `echo a > full && b` would go on. A full or
        // locked volume refuses the first data already, and `echo` does report a failed write.
        if (argv[0] === 'sh' && entry instanceof SyncVfsFile && r.ret === 0 && !entry.accepted) {
          const errno = entry.store();
          if (errno !== 0) return errno;
          entry.accepted = true;
        }
        if (r.ret !== 0) return r.ret;
        totalWritten = r.nwritten;
      }
      memView().setUint32(nwrittenPtr, totalWritten, true);
      return 0;
    },
    fd_pwrite(fd, iovsPtr, iovsLen, offset, nwrittenPtr) {
      const entry = fds[fd];
      if (!entry || typeof entry.fd_pwrite !== 'function') return WASI_ERRNO.BADF;
      const iovs = readIovecs(iovsPtr, iovsLen);
      let totalWritten = 0;
      let curOff = BigInt(offset);
      const u8 = memU8();
      for (const iov of iovs) {
        if (iov.len === 0) continue;
        const r = entry.fd_pwrite(u8.slice(iov.ptr, iov.ptr + iov.len), curOff);
        if (r.ret !== 0) return r.ret;
        totalWritten += r.nwritten;
        curOff += BigInt(r.nwritten);
      }
      memView().setUint32(nwrittenPtr, totalWritten, true);
      return 0;
    },
    fd_readdir(fd, bufPtr, bufLen, rawCookie, bufUsedPtr) {
      const cookie = BigInt(rawCookie);
      const entry = fds[fd];
      if (!entry) return WASI_ERRNO.BADF;
      if (!(entry instanceof SyncVfsDir)) return WASI_ERRNO.NOTDIR;

      // One listing serves the whole walk. Entries are found by position, so a new listing after
      // `rm -r` has deleted some would skip others.
      if (cookie === 0n || !entry.listing) {
        try {
          entry.listing = entry.getEntries();
        } catch (e) {
          return errnoOf(e);
        }
      }
      const entries = entry.listing;

      const items = [
        { next: 1n, ino: inoFor(entry.path), name: '.', type: FILETYPE_DIRECTORY },
        { next: 2n, ino: inoFor(parentOf(entry.path)), name: '..', type: FILETYPE_DIRECTORY },
      ];
      for (let i = 0; i < entries.length; i++) {
        const ent = entries[i];
        items.push({
          next: BigInt(i + 3),
          ino: inoFor(joinVfs(entry.path, ent.name)),
          name: ent.name,
          type: ent.type === 'tty' ? FILETYPE_CHARACTER_DEVICE : ftOf(ent.type),
        });
      }

      const startIdx = Number(cookie);
      let used = 0;
      const u8 = memU8();
      for (let idx = startIdx; idx < items.length && used < bufLen; idx++) {
        const it = items[idx];
        const nameBytes = enc.encode(it.name);
        const recLen = 24 + nameBytes.length;
        const rec = new Uint8Array(recLen);
        const rv = new DataView(rec.buffer);
        rv.setBigUint64(0, it.next, true);
        rv.setBigUint64(8, it.ino, true);
        rv.setUint32(16, nameBytes.length, true);
        rv.setUint8(20, it.type);
        rec.set(nameBytes, 24);
        const toCopy = Math.min(recLen, bufLen - used);
        u8.set(rec.subarray(0, toCopy), bufPtr + used);
        used += toCopy;
        if (toCopy < recLen) break;
      }

      memView().setUint32(bufUsedPtr, used, true);
      return 0;
    },
    path_filestat_get(dirFd, _flags, pathPtr, pathLen, bufPtr) {
      const dir = dirAt(dirFd);
      if (!dir) return WASI_ERRNO.BADF;
      if (!(dir instanceof SyncVfsDir)) return WASI_ERRNO.NOTDIR;
      const pathStr = readGuestStr(pathPtr, pathLen);
      const device = STD_DEVICES.get(joinVfs(dir.path, pathStr));
      if (device !== undefined && !fds[device]) return WASI_ERRNO.NOENT;
      const r = device !== undefined ? fds[device].fd_filestat_get() : dir.path_filestat_get(pathStr);
      if (r.ret !== 0) return r.ret;
      writeFilestat(memView(), bufPtr, r.filestat);
      return 0;
    },
    path_filestat_set_times(dirFd, _lookupFlags, pathPtr, pathLen, _atim, mtim, flags) {
      const dir = dirAt(dirFd);
      if (!dir) return WASI_ERRNO.BADF;
      if (!(dir instanceof SyncVfsDir)) return WASI_ERRNO.NOTDIR;
      const pathStr = readGuestStr(pathPtr, pathLen);
      const path = joinVfs(dir.path, pathStr);
      if (path === '/dev/tty' || STD_DEVICES.has(path)) return 0;
      // `touch` creates the file when this answers that there is none.
      const found = dir.path_filestat_get(pathStr);
      return found.ret !== 0 ? found.ret : setModifiedAt(dir.vfs, path, mtim, flags);
    },
    path_open(dirFd, _dirFlags, pathPtr, pathLen, oflags, rightsBase, _rightsInh, fdFlags, openedFdPtr) {
      const dir = dirAt(dirFd);
      if (!dir) return WASI_ERRNO.BADF;
      if (!(dir instanceof SyncVfsDir)) return WASI_ERRNO.NOTDIR;
      const pathStr = readGuestStr(pathPtr, pathLen);
      const device = STD_DEVICES.get(joinVfs(dir.path, pathStr));
      if (device !== undefined) {
        if (!fds[device]) return WASI_ERRNO.NOENT;
        memView().setUint32(openedFdPtr, allocFd(fds[device]), true);
        return 0;
      }
      const r = dir.path_open(pathStr, oflags, BigInt(rightsBase), fdFlags);
      if (r.ret !== 0) return r.ret;
      if (onCopy) copyTracker.opened(joinVfs(dir.path, pathStr), r.fd_obj, oflags);
      const newFd = allocFd(r.fd_obj);
      memView().setUint32(openedFdPtr, newFd, true);
      return 0;
    },
    path_create_directory(dirFd, pathPtr, pathLen) {
      const dir = dirAt(dirFd);
      if (!dir) return WASI_ERRNO.BADF;
      if (!(dir instanceof SyncVfsDir)) return WASI_ERRNO.NOTDIR;
      const pathStr = readGuestStr(pathPtr, pathLen);
      const ret = dir.path_create_directory(pathStr);
      if (ret === 0 && onCopy) copyTracker.madeFolder(joinVfs(dir.path, pathStr));
      return ret;
    },
    path_unlink_file(dirFd, pathPtr, pathLen) {
      const dir = dirAt(dirFd);
      if (!dir) return WASI_ERRNO.BADF;
      if (!(dir instanceof SyncVfsDir)) return WASI_ERRNO.NOTDIR;
      return dir.path_unlink_file(readGuestStr(pathPtr, pathLen));
    },
    path_remove_directory(dirFd, pathPtr, pathLen) {
      const dir = dirAt(dirFd);
      if (!dir) return WASI_ERRNO.BADF;
      if (!(dir instanceof SyncVfsDir)) return WASI_ERRNO.NOTDIR;
      return dir.path_remove_directory(readGuestStr(pathPtr, pathLen));
    },
    path_rename(oldFd, oldPtr, oldLen, newFd, newPtr, newLen) {
      const from = dirAt(oldFd);
      const to = dirAt(newFd);
      if (!from || !to) return WASI_ERRNO.BADF;
      if (!(from instanceof SyncVfsDir) || !(to instanceof SyncVfsDir)) return WASI_ERRNO.NOTDIR;
      if (!from.vfs.move) return WASI_ERRNO.NOTSUP;
      const oldPath = readGuestStr(oldPtr, oldLen);
      const newPath = readGuestStr(newPtr, newLen);
      if (!oldPath || !newPath) return WASI_ERRNO.NOENT;
      if (oldPath.includes('\0') || newPath.includes('\0')) return WASI_ERRNO.INVAL;
      const src = joinVfs(from.path, oldPath);
      const dst = joinVfs(to.path, newPath);
      if (src === '/dev' || src.startsWith('/dev/') || dst === '/dev' || dst.startsWith('/dev/')) {
        return WASI_ERRNO.PERM;
      }
      try {
        if ((namesFolder(oldPath) || namesFolder(newPath)) && from.vfs.stat(src)?.type === 'file') {
          return WASI_ERRNO.NOTDIR;
        }
        from.vfs.move(src, dst);
        return 0;
      } catch (e) {
        return errnoOf(e);
      }
    },
    path_readlink(dirFd, pathPtr, pathLen) {
      const dir = dirAt(dirFd);
      if (!dir) return WASI_ERRNO.BADF;
      if (!(dir instanceof SyncVfsDir)) return WASI_ERRNO.NOTDIR;
      const p = joinVfs(dir.path, readGuestStr(pathPtr, pathLen));
      try {
        const st = dir.vfs.stat(p);
        return st ? WASI_ERRNO.INVAL : WASI_ERRNO.NOENT;
      } catch (e) {
        return errnoOf(e);
      }
    },
    path_link() { return WASI_ERRNO.NOSYS; },
    path_symlink() { return WASI_ERRNO.NOSYS; },
    poll_oneoff(inPtr, outPtr, nsubscriptions, neventsPtr) {
      const view = memView();
      if (nsubscriptions === 0) {
        view.setUint32(neventsPtr, 0, true);
        return WASI_ERRNO.INVAL;
      }
      let sleepNs = null;
      const subs = [];
      for (let i = 0; i < nsubscriptions; i++) {
        const base = inPtr + i * 48;
        const userdata = view.getBigUint64(base, true);
        const tag = view.getUint8(base + 8);
        if (tag === EVENTTYPE_CLOCK) {
          const clockId = view.getUint32(base + 16, true);
          const timeout = view.getBigUint64(base + 24, true);
          const flags = view.getUint16(base + 40, true);
          let waitNs = timeout;
          if ((flags & SUBCLOCKFLAGS_ABSTIME) !== 0) {
            const nowNs = clockId === CLOCKID_REALTIME
              ? BigInt(Date.now()) * 1_000_000n
              : BigInt(Math.floor((typeof performance !== 'undefined' ? performance.now() : Date.now()) * 1_000_000));
            waitNs = timeout > nowNs ? timeout - nowNs : 0n;
          }
          if (sleepNs === null || waitNs < sleepNs) sleepNs = waitNs;
          subs.push({ userdata, tag });
        } else {
          const fd = view.getUint32(base + 16, true);
          subs.push({ userdata, tag, fd });
        }
      }
      if (sleepNs !== null && sleepNs > 0n && subs.every((s) => s.tag === EVENTTYPE_CLOCK)) {
        waitMs(Number(sleepNs / 1_000_000n));
      }
      let emitted = 0;
      for (const s of subs) {
        const evBase = outPtr + emitted * 32;
        view.setBigUint64(evBase, s.userdata, true);
        view.setUint16(evBase + 8, 0, true);
        view.setUint8(evBase + 10, s.tag);
        view.setBigUint64(evBase + 16, s.tag === EVENTTYPE_CLOCK ? 0n : 1n, true);
        view.setUint16(evBase + 24, 0, true);
        emitted++;
      }
      view.setUint32(neventsPtr, emitted, true);
      return 0;
    },
  };

  // Generic `yore.*` helpers shared by BusyBox & ash
  const runGuestCommand = (argvPtr, envPtr, cwdPtr) => {
    if (!runCommand) return -WASI_ERRNO.NOSYS;
    const view = memView();
    const u8 = memU8();
    const readVec = (ptr) => {
      const vals = [];
      while (ptr >= 0 && ptr + 4 <= u8.length) {
        const item = view.getUint32(ptr, true);
        if (!item) return vals;
        vals.push(readGuestCStr(item));
        ptr += 4;
      }
      throw new Error('Invalid guest vector');
    };
    let args;
    let environment;
    let directory;
    try {
      args = readVec(argvPtr);
      environment = Object.fromEntries(
        readVec(envPtr).map((entry) => {
          const eq = entry.indexOf('=');
          return eq >= 0 ? [entry.slice(0, eq), entry.slice(eq + 1)] : [entry, ''];
        }),
      );
      directory = readGuestCStr(cwdPtr);
    } catch {
      return -WASI_ERRNO.FAULT;
    }
    return runCommand(args, environment, directory, fds.slice());
  };

  const directoryPath = (fd, ptr, size) => {
    const dir = fds[fd];
    if (!dir) return -WASI_ERRNO.BADF;
    if (!(dir instanceof SyncVfsDir)) return -WASI_ERRNO.NOTDIR;
    const u8 = memU8();
    if (ptr < 0 || size < 0 || ptr + size > u8.length) return -WASI_ERRNO.FAULT;
    const pBytes = enc.encode(dir.path);
    if (size <= pBytes.length) return -WASI_ERRNO.RANGE;
    u8.set(pBytes, ptr);
    u8[ptr + pBytes.length] = 0;
    return pBytes.length;
  };

  const fdReplace = (fd, ptr, size) => {
    if (!fds[fd]) return WASI_ERRNO.BADF;
    const u8 = memU8();
    if (ptr < 0 || size < 0 || ptr + size > u8.length) return WASI_ERRNO.FAULT;
    if (size > 64 * 1024 * 1024) return WASI_ERRNO.FBIG;
    const decoded = new BytesStdin(u8.slice(ptr, ptr + size));
    fds[fd].fd_close?.();
    fds[fd] = decoded;
    return 0;
  };

  const imports = {
    ...extraImports,
    wasi_snapshot_preview1: wasiImport,
    yore: {
      run_command: runGuestCommand,
      fd_path: directoryPath,
      fd_replace: fdReplace,
      sync: () => {
        if (!syncVfs.sync) return WASI_ERRNO.NOSYS;
        try {
          syncVfs.sync();
          return 0;
        } catch (e) {
          return errnoOf(e);
        }
      },
      ...extraImports.yore,
    },
  };

  const inst = new WebAssembly.Instance(module, imports);
  memory = inst.exports.memory;
  onInstance?.(inst);

  let code = 0;
  try {
    inst.exports._start();
  } catch (err) {
    if (!(err instanceof WasiExit)) throw err;
    code = err.code;
  } finally {
    // Files that the program left open.
    for (const entry of fds) {
      if (entry instanceof SyncVfsFile && storeFailed(entry) && code === 0) code = 1;
    }
  }
  return code;
}

// ── Worker Message Handler (Browser Web Worker + Node worker_threads) ───────

function handleStartMessage(data, postMsg) {
  const {
    mode = 'busybox',
    module,
    sab,
    argv,
    env,
    cwd,
    forkBlock,
    blockingStdout,
    tty,
    stdinIsTty,
    hasTerminal,
    applets,
    descriptors,
  } = data;

  const client = new SyncVfsClient(sab, {
    onGo: (longBlock, table) => postMsg({ t: 'go', longBlock, descriptors: table }),
  });
  const terminal = hasTerminal
    ? {
        read: (size) => client.readTty(size),
        write: (bytes) => client.writeTty(bytes),
        poll: (ms) => client.pollTty(ms),
      }
    : undefined;

  if (mode === 'sh') {
    const stdinFd = new BlockingStdin((size) => client.readStdin(size), stdinIsTty !== false);
    /** What `descriptors` stands for here. */
    const inherited = descriptors ? openDescriptors(descriptors, client, terminal) : [];

    let wasmMemory = null;
    let wasiObj = null;
    /** Output of the last `$(...)`, when it was too long for the shell's buffer. */
    let captured = null;

    /** Starts programs with the shell's own descriptors (POSIX 2.12). */
    const withDescriptors = (start) => {
      const { table, objects } = describeDescriptors(wasiObj.fds);
      const files = objects.filter((object) => object instanceof SyncVfsFile);
      const before = files.map((file) => file.pos);
      const result = start(table);
      files.forEach((file, i) => {
        if (file.pos !== before[i]) file.wrote = true; // Perhaps. Storing a file without changes does nothing.
      });
      return result;
    };

    const shYoreImports = {
      spawn(argbufPtr, len, argc) {
        if (!wasmMemory) return 127;
        const copy = new Uint8Array(wasmMemory.buffer, argbufPtr, len).slice();
        return withDescriptors((table) => client.spawn(copy, argc, table));
      },
      spawn_pipeline(bufPtr, len, nstages) {
        if (!wasmMemory) return 127;
        const copy = new Uint8Array(wasmMemory.buffer, bufPtr, len).slice();
        return withDescriptors((table) => client.spawnPipeline(copy, nstages, table));
      },
      spawn_redirect(bufPtr, len, argc, nredirs) {
        if (!wasmMemory) return 127;
        const copy = new Uint8Array(wasmMemory.buffer, bufPtr, len).slice();
        return withDescriptors((table) => client.spawnRedirect(copy, argc, nredirs, table));
      },
      fork_run(blockPtr, len, bg) {
        if (!wasmMemory) return -1;
        const block = new Uint8Array(wasmMemory.buffer, blockPtr, len).slice();
        return withDescriptors((table) => client.forkRun(block, bg, table));
      },
      fork_capture(blockPtr, len, outbufPtr, outbufSize, statusPtr) {
        if (!wasmMemory) return -1;
        const block = new Uint8Array(wasmMemory.buffer, blockPtr, len).slice();
        const result = withDescriptors((table) => client.forkCapture(block, table));
        if (result.error) return -1;
        new DataView(wasmMemory.buffer).setInt32(statusPtr, result.status, true);
        // What doesn't fit is asked for again with `fork_captured`.
        const fits = result.captured.length <= outbufSize;
        if (fits) new Uint8Array(wasmMemory.buffer, outbufPtr, outbufSize).set(result.captured);
        captured = fits ? null : result.captured;
        return result.captured.length;
      },
      fork_captured(outbufPtr, outbufSize) {
        if (!wasmMemory || captured?.length !== outbufSize) return -1;
        new Uint8Array(wasmMemory.buffer, outbufPtr, outbufSize).set(captured);
        captured = null;
        return outbufSize;
      },
      fork_pipeline(bufPtr, len, bg) {
        if (!wasmMemory) return -1;
        const copy = new Uint8Array(wasmMemory.buffer, bufPtr, len).slice();
        return withDescriptors((table) => client.forkPipeline(copy, bg, table));
      },
      poll_signal(consume) {
        return client.pollSignal(consume);
      },
      poll_stdin_ms(ms) {
        const stdin = wasiObj?.fds[0];
        // A file or a here-document never keeps a reader waiting.
        if (stdin instanceof SyncVfsFile || stdin instanceof BytesStdin) return 1;
        return client.pollStdinMs(ms, stdin instanceof HostStream ? stdin.stream : 0);
      },
      here_fd(textPtr, len) {
        if (!wasmMemory || !wasiObj) return -1;
        const bytes = new Uint8Array(wasmMemory.buffer, textPtr, len).slice();
        let fd = LAST_USER_FD + 1;
        while (wasiObj.fds[fd] !== undefined && wasiObj.fds[fd] !== null) fd++;
        wasiObj.fds[fd] = new BytesStdin(bytes);
        return fd;
      },
      fork_block(bufPtr, len) {
        if (!forkBlock) return -1;
        if (len === 0) return forkBlock.length;
        if (!wasmMemory || len < forkBlock.length) return -1;
        new Uint8Array(wasmMemory.buffer, bufPtr, forkBlock.length).set(forkBlock);
        return forkBlock.length;
      },
    };

    let code = 0;
    try {
      code = runWasi({
        module,
        argv,
        env,
        cwd,
        syncVfs: client,
        stdinFd,
        stdoutIsTty: tty !== false,
        terminal,
        extraImports: { yore: shYoreImports },
        onInstance: (inst) => { wasmMemory = inst.exports.memory; },
        onWasi: (w) => {
          wasiObj = w;
          if (!descriptors) return;
          w.fds.fill(null, 0, 3);
          for (const [fd, index] of descriptors.fds) w.fds[fd] = inherited[index];
        },
        onStdout: (b) => postMsg({ t: 'out', b }),
        onStderr: (b) => postMsg({ t: 'err', b }),
      });
    } catch (err) {
      postMsg({ t: 'err', b: enc.encode(`sh.wasm: ${err?.stack ?? err?.message ?? err}\n`) });
      code = 1;
    }
    postMsg({ t: 'exit', code });
    return;
  }

  // BusyBox applet execution mode (supports nested `run_command` for xargs / find -exec / env)
  const appletSet = new Set(Array.isArray(applets) ? applets : []);

  function runBusyBoxProcess(procArgv, procEnv, procCwd, inheritedFds = undefined, depth = 0) {
    let wasiRuntime = null;
    const stdinFd = new BlockingStdin((size) => client.readStdin(size), stdinIsTty !== false);
    // Into a pipe: the program waits while the pipe is full.
    const stdoutFd = blockingStdout
      ? new BlockingStdout((b) => client.writeStdout(b), tty !== false)
      : undefined;

    return runWasi({
      module,
      argv: procArgv,
      env: procEnv,
      cwd: procCwd,
      syncVfs: client,
      stdinFd,
      stdoutFd,
      inheritedFds,
      terminal,
      stdoutIsTty: tty !== false,
      onWasi: (w) => { wasiRuntime = w; },
      onCopy: procArgv[1] === 'cp' ? (copy) => postMsg({ t: 'copied', ...copy }) : undefined,
      onStdout: (b) => postMsg({ t: 'out', b }),
      onStderr: (b) => postMsg({ t: 'err', b }),
      runCommand: (args, environment, directory, fds) => {
        if (depth >= 32) return -WASI_ERRNO['2BIG'];
        const name = args[0];
        if (!name) return -WASI_ERRNO.NOENT;
        const baseName = name.includes('/') ? name.split('/').pop() : name;
        if (!appletSet.has(baseName)) return -WASI_ERRNO.NOENT;
        return runBusyBoxProcess(
          ['busybox', baseName, ...args.slice(1)],
          { ...environment, PWD: directory },
          directory,
          fds,
          depth + 1,
        );
      },
      extraImports: {
        yore: {
          poll_stdin: () => client.pollStdin(),
          poll_fd: (fd, timeout) => {
            if (timeout < 0 || timeout > 100) return 1;
            return wasiRuntime?.fds[fd] instanceof TerminalFd
              ? client.pollTty(timeout)
              : client.pollStdin();
          },
          get_winsize: () => client.getWinsize(),
          sock_connect: () => -NET_ERR.ENOSYS,
          sock_send: () => -NET_ERR.ENOSYS,
          sock_recv: () => -NET_ERR.ENOSYS,
          sock_close: () => 0,
          sock_poll: () => 0,
          sock_resolve: () => -NET_ERR.ENOSYS,
        },
      },
    });
  }

  let code = 0;
  try {
    code = runBusyBoxProcess(argv, env, cwd);
  } catch (err) {
    postMsg({ t: 'err', b: enc.encode(`busybox.wasm: ${err?.stack ?? err?.message ?? err}\n`) });
    code = 1;
  }
  postMsg({ t: 'exit', code });
}

// ── Auto-wire Worker Entrypoint (Browser Web Worker or Node worker_threads) ─

const isBrowserWorker =
  typeof self !== 'undefined' &&
  typeof self.postMessage === 'function' &&
  typeof window === 'undefined';

if (isBrowserWorker) {
  self.addEventListener('error', (e) => {
    try {
      postMessage({ t: 'err', b: enc.encode(`busybox-worker error: ${e.message || e}\n`) });
    } catch {}
  });
  self.onmessage = (e) => {
    handleStartMessage(e.data, (msg) => self.postMessage(msg));
  };
} else if (typeof process !== 'undefined' && process.versions?.node) {
  // In Node.js, only attach if actually running inside a worker_thread (`parentPort !== null`).
  import('node:worker_threads')
    .then(({ parentPort }) => {
      if (!parentPort) return;
      parentPort.on('message', (data) => {
        handleStartMessage(data, (msg) => parentPort.postMessage(msg));
      });
    })
    .catch(() => {});
}
