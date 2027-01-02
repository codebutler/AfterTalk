// sync-vfs-bridge.mjs
// SharedArrayBuffer + Atomics futex bridge between synchronous WASI Web Workers
// (`sh.wasm` / `busybox.wasm`) and the main thread's asynchronous `YoreFS`
// (persisted local WASI VFS + live mounted AFP volumes under `/Volumes/...`).
//
// Follows Yore's `sdk/system/kernel/futex.ts` and `vfs-adapter.ts` protocol:
//   Worker (sync, blocks on Atomics.wait) <-> Main Thread Servicer (async YoreFS & spawn)

import { dirname, normalizePath } from './yorefs.mjs';

const enc = new TextEncoder();
const dec = new TextDecoder();

// ── POSIX-style errno subset crossed over the SAB wire ──────────────────────
export const ERRNO = {
  EPERM: 1,
  ENOENT: 2,
  EIO: 5,
  ENXIO: 6,
  EBADF: 9,
  ENOMEM: 12,
  EACCES: 13,
  EBUSY: 16,
  EEXIST: 17,
  EXDEV: 18,
  ENOTDIR: 20,
  EISDIR: 21,
  EINVAL: 22,
  EROFS: 30,
  ENOSYS: 38,
  ENOTEMPTY: 39,
  EMSGSIZE: 90,
  ENOTSUP: 95,
};

export const ERRNO_NAME = Object.fromEntries(
  Object.entries(ERRNO).map(([k, v]) => [v, k]),
);

export class VfsError extends Error {
  constructor(code, path) {
    super(path ? `VFS ${code}: ${path}` : `VFS ${code}`);
    this.name = 'VfsError';
    this.code = code;
    this.errno = ERRNO[code] ?? ERRNO.EIO;
    if (path) this.path = path;
  }
}

// ── SAB Layout ──────────────────────────────────────────────────────────────
// Header: 9 x Int32 control slots (36 bytes), followed by the data region.
export const HEADER_SLOTS = 9;
export const DATA_OFFSET = HEADER_SLOTS * 4;

export const I_TURN = 0; // TURN_WORKER | TURN_SERVICER (futex wait word)
export const I_OP = 1; // OP.*
export const I_STATUS = 2; // 0 = ok, else ERRNO.*
export const I_REQ_LEN = 3; // request path / payload length
export const I_RES_LEN = 4; // response payload byte length
export const I_ARG_OFF = 5; // offset / fd / nredirs / bg
export const I_ARG_LEN = 6; // length / argc / nstages / exitStatus
export const I_WROTE = 7; // bytes written / exit code / poll mask
export const I_SIGNAL = 8; // pending signal number (lock-free store/exchange)

export const TURN_WORKER = 0;
export const TURN_SERVICER = 1;

export const OP = {
  STAT: 1,
  LIST: 2,
  READ: 3,
  WRITE: 4,
  TRUNCATE: 5,
  MKDIR: 6,
  REMOVE: 7,
  READ_STDIN: 8,
  SPAWN: 9,
  SPAWN_PIPELINE: 10,
  SPAWN_REDIRECT: 11,
  POLL_STDIN: 13,
  GET_WINSIZE: 14,
  FORK_RUN: 15,
  FORK_CAPTURE: 16,
  FORK_PIPELINE: 17,
  WRITE_STDOUT: 18,
  POLL_STDIN_MS: 19,
  MOVE: 20,
  SOCK_CONNECT: 21,
  SOCK_SEND: 22,
  SOCK_RECV: 23,
  SOCK_CLOSE: 24,
  SOCK_POLL: 25,
  RESOLVE: 26,
  LOCAL_ADDR: 27,
  READ_TTY: 28,
  WRITE_TTY: 29,
  POLL_TTY: 30,
  SYNC: 31,
  CLOSE: 32,
  FORK_CAPTURED: 33,
  SET_MODIFIED: 34,
};

export const POLL_READABLE = 1;
export const POLL_CLOSED = 4;

export const NET_ERR = {
  EAGAIN: 1,
  ECONNRESET: 2,
  ECONNREFUSED: 3,
  ENOTCONN: 4,
  ENOSYS: 5,
  EINVAL: 6,
};

const DEFAULT_DATA_BYTES = 1024 * 1024; // 1 MiB data region

export function createSab(dataBytes = DEFAULT_DATA_BYTES) {
  return new SharedArrayBuffer(DATA_OFFSET + dataBytes);
}

/** The offset for `write` that stands for the end of the file, wherever it is by then (`O_APPEND`). */
export const AT_END = -1;

/** `position`, a position in a file, in memory that other workers can share. */
export function sharedPosition(position) {
  if (position.buffer instanceof SharedArrayBuffer) return position;
  const shared = new BigInt64Array(new SharedArrayBuffer(8));
  shared.set(position);
  return shared;
}

/** Moves `position` on from `from` by `count` bytes. False when another program has moved it since `from` was read. */
export function movedOn(position, from, count) {
  return Atomics.compareExchange(position, 0, from, from + BigInt(count)) === from;
}

export function viewsOf(buffer, byteOffset = 0, byteLength = buffer.byteLength - byteOffset) {
  return {
    ctrl: new Int32Array(buffer, byteOffset, HEADER_SLOTS),
    data: new Uint8Array(buffer, byteOffset + DATA_OFFSET, byteLength - DATA_OFFSET),
    capacity: byteLength - DATA_OFFSET,
  };
}

export function raiseSignal(sab, signo) {
  Atomics.store(viewsOf(sab).ctrl, I_SIGNAL, signo | 0);
}

// ── Pure Codecs (usable on SharedArrayBuffer or plain ArrayBuffer) ──────────

export function encodeRequest(v, op, { path = '', offset = 0, argLen = 0, data = null } = {}) {
  const pathBytes = enc.encode(path);
  const writeLen = data ? data.length : 0;
  if (pathBytes.length + writeLen > v.capacity) throw new VfsError('EMSGSIZE', path);
  v.data.set(pathBytes, 0);
  if (data) v.data.set(data, pathBytes.length);
  v.ctrl[I_OP] = op;
  v.ctrl[I_REQ_LEN] = pathBytes.length;
  v.ctrl[I_ARG_OFF] = offset | 0;
  v.ctrl[I_ARG_LEN] = argLen | 0;
  return v;
}

export function decodeRequest(v) {
  const op = v.ctrl[I_OP];
  const reqLen = v.ctrl[I_REQ_LEN];
  const offset = v.ctrl[I_ARG_OFF];
  const argLen = v.ctrl[I_ARG_LEN];
  // Always .slice() out of SAB before TextDecoder (browsers reject SAB views in TextDecoder).
  const path = dec.decode(v.data.slice(0, reqLen));
  const writeData = op === OP.WRITE ? v.data.slice(reqLen, reqLen + argLen) : null;
  return { op, path, offset, argLen, writeData };
}

export function encodeResponse(v, { status = 0, bytes = null, wrote = 0 } = {}) {
  if (bytes && bytes.length > v.capacity) {
    v.ctrl[I_STATUS] = ERRNO.EMSGSIZE;
    v.ctrl[I_RES_LEN] = 0;
    v.ctrl[I_WROTE] = 0;
    return v;
  }
  v.ctrl[I_STATUS] = status;
  v.ctrl[I_RES_LEN] = bytes ? bytes.length : 0;
  v.ctrl[I_WROTE] = wrote | 0;
  if (bytes) v.data.set(bytes, 0);
  return v;
}

export function decodeResponse(v) {
  return {
    status: v.ctrl[I_STATUS],
    bytes: v.data.slice(0, v.ctrl[I_RES_LEN]),
    wrote: v.ctrl[I_WROTE],
  };
}

// ── OP.SPAWN / PIPELINE / REDIRECT / FORK Codecs ──────────────────
// Exact wire format produced by Yore's `yore_spawn.c` & `ash-forkshell.patch`, with the changes in
// `vendor/busybox/aftertalk.patch`: each request ends with the shell's exported variables.

/** Reads NUL-terminated `NAME=value` strings up to the end of a request. */
function decodeEnvironment(raw, start) {
  const env = {};
  for (let off = start; off < raw.length;) {
    const end = raw.indexOf(0, off);
    if (end < 0) break;
    const entry = dec.decode(raw.slice(off, end));
    const eq = entry.indexOf('=');
    if (eq > 0) env[entry.slice(0, eq)] = entry.slice(eq + 1);
    off = end + 1;
  }
  return env;
}

export function encodeSpawn(v, argbufBytes, argc) {
  if (argbufBytes.length > v.capacity) throw new VfsError('EMSGSIZE', '<spawn>');
  v.data.set(argbufBytes, 0);
  v.ctrl[I_OP] = OP.SPAWN;
  v.ctrl[I_REQ_LEN] = argbufBytes.length;
  v.ctrl[I_ARG_LEN] = argc;
  return v;
}

export function decodeSpawn(v) {
  const reqLen = v.ctrl[I_REQ_LEN];
  const argc = v.ctrl[I_ARG_LEN];
  const raw = v.data.slice(0, reqLen);
  let cend = 0;
  while (cend < raw.length && raw[cend] !== 0) cend++;
  const cwd = dec.decode(raw.slice(0, cend));
  const argv = [];
  let start = cend + 1;
  for (let i = start; i < raw.length; i++) {
    if (raw[i] === 0) {
      argv.push(dec.decode(raw.slice(start, i)));
      start = i + 1;
      if (argv.length >= argc) break;
    }
  }
  return { argv, cwd, env: decodeEnvironment(raw, start) };
}

export function encodeSpawnResult(v, exitCode) {
  v.ctrl[I_STATUS] = 0;
  v.ctrl[I_WROTE] = exitCode | 0;
  v.ctrl[I_RES_LEN] = 0;
  return v;
}

export function decodeSpawnResult(v) {
  return v.ctrl[I_WROTE];
}

export function encodeSpawnPipeline(v, pipelineBuf, nstages) {
  if (pipelineBuf.length > v.capacity) throw new VfsError('EMSGSIZE', '<spawn_pipeline>');
  v.data.set(pipelineBuf, 0);
  v.ctrl[I_OP] = OP.SPAWN_PIPELINE;
  v.ctrl[I_REQ_LEN] = pipelineBuf.length;
  v.ctrl[I_ARG_LEN] = nstages;
  return v;
}

export function decodeSpawnPipeline(v) {
  const reqLen = v.ctrl[I_REQ_LEN];
  const raw = v.data.slice(0, reqLen);
  let off = 0;
  while (off < raw.length && raw[off] !== 0) off++;
  const cwd = dec.decode(raw.slice(0, off));
  off += 1;

  const readI32 = () => {
    const val = raw[off] | (raw[off + 1] << 8) | (raw[off + 2] << 16) | (raw[off + 3] << 24);
    off += 4;
    return val;
  };

  const nstages = readI32();
  const stages = [];
  for (let s = 0; s < nstages; s++) {
    const argc = readI32();
    const argv = [];
    for (let i = 0; i < argc; i++) {
      let end = off;
      while (end < raw.length && raw[end] !== 0) end++;
      argv.push(dec.decode(raw.slice(off, end)));
      off = end + 1;
    }
    stages.push(argv);
  }
  return { stages, cwd, env: decodeEnvironment(raw, off) };
}

export function encodeSpawnRedirect(v, buf, argc, nredirs) {
  if (buf.length > v.capacity) throw new VfsError('EMSGSIZE', '<spawn_redirect>');
  v.data.set(buf, 0);
  v.ctrl[I_OP] = OP.SPAWN_REDIRECT;
  v.ctrl[I_REQ_LEN] = buf.length;
  v.ctrl[I_ARG_LEN] = argc;
  v.ctrl[I_ARG_OFF] = nredirs;
  return v;
}

export function decodeSpawnRedirect(v) {
  const bufLen = v.ctrl[I_REQ_LEN];
  const argc = v.ctrl[I_ARG_LEN];
  const nredirs = v.ctrl[I_ARG_OFF];
  const raw = v.data.slice(0, bufLen);
  let cend = 0;
  while (cend < raw.length && raw[cend] !== 0) cend++;
  const cwd = dec.decode(raw.slice(0, cend));
  let off = cend + 1 + 8; // skip cwd NUL + [argc:i32][nredirs:i32]

  const argv = [];
  for (let i = 0; i < argc; i++) {
    let end = off;
    while (end < raw.length && raw[end] !== 0) end++;
    argv.push(dec.decode(raw.slice(off, end)));
    off = end + 1;
  }

  const redirs = [];
  for (let r = 0; r < nredirs; r++) {
    if (off + 8 >= raw.length) break;
    const fd = raw[off] | (raw[off + 1] << 8) | (raw[off + 2] << 16) | (raw[off + 3] << 24);
    const op = raw[off + 4] | (raw[off + 5] << 8) | (raw[off + 6] << 16) | (raw[off + 7] << 24);
    off += 8;
    let end = off;
    while (end < raw.length && raw[end] !== 0) end++;
    const path = dec.decode(raw.slice(off, end));
    off = end + 1;
    redirs.push({ fd, op, path });
  }

  return { argv, redirs, cwd, env: decodeEnvironment(raw, off) };
}

/**
 * Returns the block when it is too long for `v`, as it is when a variable holds a lot of text. It then
 * travels with the message that wakes the main thread.
 */
export function encodeFork(v, op, blockBytes, bg = 0) {
  const fits = blockBytes.length <= v.capacity;
  if (fits) v.data.set(blockBytes, 0);
  v.ctrl[I_OP] = op;
  v.ctrl[I_REQ_LEN] = blockBytes.length;
  v.ctrl[I_ARG_OFF] = bg | 0;
  v.ctrl[I_ARG_LEN] = 0;
  return fits ? undefined : blockBytes;
}

export function decodeFork(v, longBlock) {
  return {
    block: longBlock ?? v.data.slice(0, v.ctrl[I_REQ_LEN]),
    bg: v.ctrl[I_ARG_OFF],
  };
}

/**
 * The output of `$(...)` from `offset` on, as much as fits. `I_ARG_OFF` holds its whole length, so that
 * the worker can ask for the rest with `OP.FORK_CAPTURED`.
 */
export function encodeForkCaptureResult(v, result, offset = 0) {
  if (!result) {
    v.ctrl[I_STATUS] = 1;
    v.ctrl[I_WROTE] = 0;
    v.ctrl[I_RES_LEN] = 0;
    return v;
  }
  const part = result.captured.subarray(offset, offset + v.capacity);
  v.data.set(part, 0);
  v.ctrl[I_STATUS] = 0;
  v.ctrl[I_WROTE] = part.length;
  v.ctrl[I_RES_LEN] = part.length;
  v.ctrl[I_ARG_OFF] = result.captured.length;
  v.ctrl[I_ARG_LEN] = result.status & 0xff;
  return v;
}

export function decodeForkPipeline(v, longBlock) {
  const raw = longBlock ?? v.data.slice(0, v.ctrl[I_REQ_LEN]);
  let off = 0;
  const readI32 = () => {
    const val = raw[off] | (raw[off + 1] << 8) | (raw[off + 2] << 16) | (raw[off + 3] << 24);
    off += 4;
    return val;
  };
  const nstages = readI32();
  const blocks = [];
  for (let i = 0; i < nstages; i++) {
    const len = readI32();
    blocks.push(raw.slice(off, off + len));
    off += len;
  }
  return { blocks, bg: v.ctrl[I_ARG_OFF] };
}

// ── Worker Side: Synchronous Futex Client ───────────────────────────────────

export class SyncVfsClient {
  constructor(sab, { onGo }) {
    this._v = viewsOf(sab);
    this._onGo = onGo;
  }

  get capacity() {
    return this._v.capacity;
  }

  _round(op, args, path) {
    encodeRequest(this._v, op, args);
    Atomics.store(this._v.ctrl, I_TURN, TURN_SERVICER);
    this._onGo();
    Atomics.wait(this._v.ctrl, I_TURN, TURN_SERVICER);
    const res = decodeResponse(this._v);
    if (res.status !== 0) {
      throw new VfsError(ERRNO_NAME[res.status] ?? 'EIO', path);
    }
    return res;
  }

  stat(path) {
    const { bytes } = this._round(OP.STAT, { path }, path);
    return JSON.parse(dec.decode(bytes));
  }

  sync() {
    this._round(OP.SYNC, {}, '');
  }

  list(path) {
    const { bytes } = this._round(OP.LIST, { path }, path);
    return JSON.parse(dec.decode(bytes));
  }

  read(path, offset = 0, length = Infinity) {
    const want = Math.min(length === Infinity ? this.capacity : length, this.capacity);
    const { bytes } = this._round(OP.READ, { path, offset, argLen: want }, path);
    return bytes;
  }

  write(path, offset, bytes) {
    if (bytes.length > this.capacity) throw new VfsError('EMSGSIZE', path);
    const { wrote } = this._round(
      OP.WRITE,
      { path, offset, argLen: bytes.length, data: bytes },
      path,
    );
    return wrote;
  }

  truncate(path, size) {
    this._round(OP.TRUNCATE, { path, argLen: size }, path);
  }

  /** Stores what was written to `path`. Throws when the file system refuses it. */
  close(path) {
    this._round(OP.CLOSE, { path }, path);
  }

  mkdir(path) {
    this._round(OP.MKDIR, { path }, path);
  }

  remove(path) {
    this._round(OP.REMOVE, { path }, path);
  }

  move(src, dst) {
    const dstBytes = enc.encode(dst);
    this._round(OP.MOVE, { path: src, argLen: dstBytes.length, data: dstBytes }, src);
  }

  /** Sets the modification date of `path`, in milliseconds since 1970. */
  setModifiedAt(path, ms) {
    const data = enc.encode(String(ms));
    this._round(OP.SET_MODIFIED, { path, argLen: data.length, data }, path);
  }

  /** `stream` is the number of one of the servicer's `streams`. Without these, there is only the standard input. */
  readStdin(size, stream = 0) {
    const want = Math.min(size, this.capacity);
    const { bytes } = this._round(OP.READ_STDIN, { argLen: want, offset: stream }, '<stdin>');
    return bytes;
  }

  readTty(size) {
    return this._round(OP.READ_TTY, { argLen: Math.min(size, this.capacity) }, '/dev/tty').bytes;
  }

  writeTty(bytes) {
    const data = bytes.subarray(0, this.capacity);
    return this._round(OP.WRITE_TTY, { argLen: data.length, data }, '/dev/tty').wrote;
  }

  pollTty(ms = 0) {
    return this._round(OP.POLL_TTY, { argLen: ms }, '/dev/tty').wrote;
  }

  pollStdin() {
    encodeRequest(this._v, OP.POLL_STDIN, { argLen: 0 });
    Atomics.store(this._v.ctrl, I_TURN, TURN_SERVICER);
    this._onGo();
    Atomics.wait(this._v.ctrl, I_TURN, TURN_SERVICER);
    return decodeResponse(this._v).wrote;
  }

  pollStdinMs(ms, stream = 0) {
    encodeRequest(this._v, OP.POLL_STDIN_MS, { argLen: ms, offset: stream });
    Atomics.store(this._v.ctrl, I_TURN, TURN_SERVICER);
    this._onGo();
    Atomics.wait(this._v.ctrl, I_TURN, TURN_SERVICER);
    return decodeResponse(this._v).wrote;
  }

  getWinsize() {
    encodeRequest(this._v, OP.GET_WINSIZE, { argLen: 0 });
    Atomics.store(this._v.ctrl, I_TURN, TURN_SERVICER);
    this._onGo();
    Atomics.wait(this._v.ctrl, I_TURN, TURN_SERVICER);
    return decodeResponse(this._v).wrote;
  }

  pollSignal(consume) {
    return consume
      ? Atomics.exchange(this._v.ctrl, I_SIGNAL, 0)
      : Atomics.load(this._v.ctrl, I_SIGNAL);
  }

  writeStdout(bytes, stream = 1) {
    if (bytes.length > this.capacity) bytes = bytes.subarray(0, this.capacity);
    this._v.data.set(bytes, 0);
    this._v.ctrl[I_OP] = OP.WRITE_STDOUT;
    this._v.ctrl[I_REQ_LEN] = bytes.length;
    this._v.ctrl[I_ARG_OFF] = stream;
    Atomics.store(this._v.ctrl, I_TURN, TURN_SERVICER);
    this._onGo();
    Atomics.wait(this._v.ctrl, I_TURN, TURN_SERVICER);
    return decodeResponse(this._v).wrote;
  }

  spawn(argbufBytes, argc, descriptors) {
    encodeSpawn(this._v, argbufBytes, argc);
    Atomics.store(this._v.ctrl, I_TURN, TURN_SERVICER);
    this._onGo(undefined, descriptors);
    Atomics.wait(this._v.ctrl, I_TURN, TURN_SERVICER);
    const res = decodeResponse(this._v);
    if (res.status !== 0) return 127;
    return decodeSpawnResult(this._v);
  }

  spawnPipeline(pipelineBuf, nstages, descriptors) {
    encodeSpawnPipeline(this._v, pipelineBuf, nstages);
    Atomics.store(this._v.ctrl, I_TURN, TURN_SERVICER);
    this._onGo(undefined, descriptors);
    Atomics.wait(this._v.ctrl, I_TURN, TURN_SERVICER);
    const res = decodeResponse(this._v);
    if (res.status !== 0) return 127;
    return decodeSpawnResult(this._v);
  }

  spawnRedirect(buf, argc, nredirs, descriptors) {
    encodeSpawnRedirect(this._v, buf, argc, nredirs);
    Atomics.store(this._v.ctrl, I_TURN, TURN_SERVICER);
    this._onGo(undefined, descriptors);
    Atomics.wait(this._v.ctrl, I_TURN, TURN_SERVICER);
    const res = decodeResponse(this._v);
    if (res.status !== 0) return 127;
    return decodeSpawnResult(this._v);
  }

  forkRun(blockBytes, bg, descriptors) {
    const longBlock = encodeFork(this._v, OP.FORK_RUN, blockBytes, bg);
    Atomics.store(this._v.ctrl, I_TURN, TURN_SERVICER);
    this._onGo(longBlock, descriptors);
    Atomics.wait(this._v.ctrl, I_TURN, TURN_SERVICER);
    const res = decodeResponse(this._v);
    if (res.status !== 0) return -1;
    return decodeSpawnResult(this._v);
  }

  forkCapture(blockBytes, descriptors) {
    const longBlock = encodeFork(this._v, OP.FORK_CAPTURE, blockBytes, 0);
    Atomics.store(this._v.ctrl, I_TURN, TURN_SERVICER);
    this._onGo(longBlock, descriptors);
    Atomics.wait(this._v.ctrl, I_TURN, TURN_SERVICER);
    if (this._v.ctrl[I_STATUS] !== 0) return { error: true };
    const status = this._v.ctrl[I_ARG_LEN];
    const captured = new Uint8Array(this._v.ctrl[I_ARG_OFF]);
    let length = this._v.ctrl[I_WROTE];
    captured.set(this._v.data.subarray(0, length), 0);
    while (length < captured.length) {
      let wrote;
      try {
        ({ wrote } = this._round(OP.FORK_CAPTURED, { offset: length }, ''));
      } catch {
        return { error: true };
      }
      if (wrote === 0) return { error: true };
      captured.set(this._v.data.subarray(0, wrote), length);
      length += wrote;
    }
    return { captured, status };
  }

  forkPipeline(buf, bg, descriptors) {
    const longBlock = encodeFork(this._v, OP.FORK_PIPELINE, buf, bg);
    Atomics.store(this._v.ctrl, I_TURN, TURN_SERVICER);
    this._onGo(longBlock, descriptors);
    Atomics.wait(this._v.ctrl, I_TURN, TURN_SERVICER);
    const res = decodeResponse(this._v);
    if (res.status !== 0) return -1;
    return decodeSpawnResult(this._v);
  }
}

// ── Main Thread Side: Async Servicer ────────────────────────────────────────

export function createServicer(sab, vfs, opts = {}) {
  const v = viewsOf(sab, opts.byteOffset ?? 0, opts.byteLength);
  const readStdin = opts.stdin;
  const getWinsize = opts.winsize;
  const doSpawn = opts.spawn;
  const doSpawnPipeline = opts.spawnPipeline;
  const doSpawnRedirect = opts.spawnRedirect;
  const doForkRun = opts.forkRun;
  const doForkCapture = opts.forkCapture;
  /** Output of a `$(...)` that the worker has not got all of yet. */
  let forkCaptured = null;
  const doForkPipeline = opts.forkPipeline;
  const doStdoutWrite = opts.stdoutWrite;
  const doStdinReadable = opts.stdinReadable;
  /** For a forked shell: what its `HostStream`s read and write. */
  const { streams } = opts;

  let stdinBuf = new Uint8Array(0);
  let stdinEof = false;
  let ttyBuf = new Uint8Array(0);
  let ttyEof = false;

  const wake = () => {
    Atomics.store(v.ctrl, I_TURN, TURN_WORKER);
    Atomics.notify(v.ctrl, I_TURN);
  };

  async function service(longBlock, descriptors) {
    // Acquire barrier pairing with worker's Atomics.store(TURN, TURN_SERVICER).
    Atomics.load(v.ctrl, I_TURN);
    let result = {};
    try {
      const req = decodeRequest(v);
      switch (req.op) {
        case OP.READ_STDIN: {
          if (streams) {
            result = { bytes: await streams[req.offset].read(req.argLen) ?? new Uint8Array(0) };
            break;
          }
          if (stdinBuf.length === 0 && !stdinEof) {
            const chunk = readStdin ? await readStdin(req.argLen) : null;
            if (chunk == null) stdinEof = true;
            else stdinBuf = chunk;
          }
          const n = Math.min(req.argLen, stdinBuf.length);
          const served = new Uint8Array(n);
          served.set(stdinBuf.subarray(0, n));
          result = { bytes: served };
          stdinBuf = stdinBuf.subarray(n);
          break;
        }
        case OP.READ_TTY: {
          if (!opts.terminal) throw new VfsError('ENXIO');
          if (opts.stdinIsTty) {
            if (stdinBuf.length === 0 && !stdinEof) {
              const chunk = await opts.terminal.read();
              if (chunk == null) stdinEof = true;
              else stdinBuf = chunk;
            }
            const n = Math.min(req.argLen, stdinBuf.length);
            result = { bytes: stdinBuf.slice(0, n) };
            stdinBuf = stdinBuf.subarray(n);
          } else {
            if (ttyBuf.length === 0 && !ttyEof) {
              const chunk = await opts.terminal.read();
              if (chunk == null) ttyEof = true;
              else ttyBuf = chunk;
            }
            const n = Math.min(req.argLen, ttyBuf.length);
            result = { bytes: ttyBuf.slice(0, n) };
            ttyBuf = ttyBuf.subarray(n);
          }
          break;
        }
        case OP.WRITE_TTY: {
          if (!opts.terminal) throw new VfsError('ENXIO');
          await opts.terminal.write(v.data.slice(0, req.argLen));
          result = { wrote: req.argLen };
          break;
        }
        case OP.POLL_TTY: {
          if (!opts.terminal) throw new VfsError('ENXIO');
          let ready = opts.stdinIsTty
            ? stdinBuf.length > 0 || stdinEof
            : ttyBuf.length > 0 || ttyEof;
          if (!ready && opts.terminal.readable) {
            ready = await opts.terminal.readable(req.argLen);
          }
          result = { wrote: ready ? 1 : 0 };
          break;
        }
        case OP.POLL_STDIN_MS: {
          if (streams) {
            result = { wrote: await streams[req.offset].waitReadable(req.argLen) ? 1 : 0 };
            break;
          }
          let ready = stdinBuf.length > 0 || stdinEof;
          if (!ready && doStdinReadable) ready = await doStdinReadable(req.argLen);
          result = { wrote: ready ? 1 : 0 };
          break;
        }
        case OP.POLL_STDIN: {
          let ready = stdinBuf.length > 0 || stdinEof;
          if (!ready && doStdinReadable) ready = await doStdinReadable(0);
          result = { wrote: ready ? 1 : 0 };
          break;
        }
        case OP.GET_WINSIZE: {
          const ws = getWinsize ? getWinsize() : null;
          result = {
            wrote: ws ? (((ws.cols & 0xffff) << 16) | (ws.rows & 0xffff)) >>> 0 : 0,
          };
          break;
        }
        case OP.WRITE_STDOUT: {
          const outBytes = v.data.slice(0, v.ctrl[I_REQ_LEN]);
          if (streams) await streams[v.ctrl[I_ARG_OFF]].write(outBytes);
          else if (doStdoutWrite) await doStdoutWrite(outBytes);
          result = { wrote: outBytes.length };
          break;
        }
        case OP.STAT:
          result = { bytes: enc.encode(JSON.stringify(await vfs.stat(req.path))) };
          break;
        case OP.SYNC:
          if (!vfs.sync) result = { status: ERRNO.ENOSYS };
          else await vfs.sync();
          break;
        case OP.LIST:
          result = { bytes: enc.encode(JSON.stringify(await vfs.list(req.path))) };
          break;
        case OP.READ:
          result = { bytes: await vfs.read(req.path, req.offset, req.argLen) };
          break;
        case OP.WRITE:
          result = { wrote: await vfs.write(req.path, req.offset, req.writeData) };
          break;
        case OP.TRUNCATE:
          await vfs.truncate(req.path, req.argLen);
          break;
        case OP.CLOSE:
          await vfs.close?.(req.path);
          break;
        case OP.MKDIR:
          await vfs.mkdir(req.path);
          break;
        case OP.REMOVE:
          await vfs.remove(req.path);
          break;
        case OP.MOVE: {
          if (typeof vfs.move !== 'function') {
            result = { status: ERRNO.EPERM };
            break;
          }
          const dst = dec.decode(v.data.slice(v.ctrl[I_REQ_LEN], v.ctrl[I_REQ_LEN] + req.argLen));
          await vfs.move(req.path, dst);
          break;
        }
        case OP.SET_MODIFIED: {
          const ms = dec.decode(v.data.slice(v.ctrl[I_REQ_LEN], v.ctrl[I_REQ_LEN] + req.argLen));
          await vfs.setModifiedAt(req.path, Number(ms));
          break;
        }
        case OP.SPAWN: {
          const { argv, cwd, env } = decodeSpawn(v);
          let exitCode = 127;
          if (doSpawn) {
            try {
              exitCode = await doSpawn(argv, cwd, env, descriptors);
            } catch {
              exitCode = 1;
            }
          }
          encodeSpawnResult(v, exitCode);
          wake();
          return;
        }
        case OP.SPAWN_PIPELINE: {
          const { stages, cwd, env } = decodeSpawnPipeline(v);
          let pipeExitCode = 127;
          if (doSpawnPipeline) {
            try {
              pipeExitCode = await doSpawnPipeline(stages, cwd, env, descriptors);
            } catch {
              pipeExitCode = 1;
            }
          }
          encodeSpawnResult(v, pipeExitCode);
          wake();
          return;
        }
        case OP.SPAWN_REDIRECT: {
          const { argv: rdArgv, redirs, cwd, env } = decodeSpawnRedirect(v);
          let rdExitCode = 127;
          if (doSpawnRedirect) {
            try {
              rdExitCode = await doSpawnRedirect(rdArgv, redirs, cwd, env, descriptors);
            } catch {
              rdExitCode = 1;
            }
          }
          encodeSpawnResult(v, rdExitCode);
          wake();
          return;
        }
        case OP.FORK_RUN: {
          const { block, bg } = decodeFork(v, longBlock);
          let forkExitCode = -1;
          if (doForkRun) {
            try {
              forkExitCode = await doForkRun(block, bg, descriptors);
            } catch {
              forkExitCode = -1;
            }
          }
          encodeSpawnResult(v, forkExitCode);
          wake();
          return;
        }
        case OP.FORK_CAPTURE: {
          const { block: capBlock } = decodeFork(v, longBlock);
          forkCaptured = null;
          if (doForkCapture) {
            try {
              forkCaptured = await doForkCapture(capBlock, descriptors);
            } catch {
              // Reported to the shell below.
            }
          }
          encodeForkCaptureResult(v, forkCaptured);
          if (!forkCaptured || forkCaptured.captured.length <= v.capacity) forkCaptured = null;
          wake();
          return;
        }
        case OP.FORK_CAPTURED: {
          const end = req.offset + v.capacity;
          encodeForkCaptureResult(v, forkCaptured, req.offset);
          if (forkCaptured && end >= forkCaptured.captured.length) forkCaptured = null;
          wake();
          return;
        }
        case OP.FORK_PIPELINE: {
          const { blocks, bg: plBg } = decodeForkPipeline(v, longBlock);
          let plExitCode = -1;
          if (doForkPipeline) {
            try {
              plExitCode = await doForkPipeline(blocks, plBg, descriptors);
            } catch {
              plExitCode = -1;
            }
          }
          encodeSpawnResult(v, plExitCode);
          wake();
          return;
        }
        default:
          result = { status: ERRNO.EINVAL };
      }
    } catch (e) {
      const code = e && typeof e === 'object' && 'code' in e ? e.code : undefined;
      result = { status: (code !== undefined ? ERRNO[code] : undefined) ?? ERRNO.EIO };
    }
    encodeResponse(v, result);
    wake();
  }

  return { service };
}

// ── Async YoreFS Adapter ────────────────────────────────────────────────────
// Adapts `YoreFS` (local persisted WASI VFS + live mounted AFP volumes under
// `/Volumes/<VolumeName>`) to the async VFS interface expected by `createServicer`.
// Also synthesizes `/dev` and `/dev/null` for POSIX shell redirections.

const DEV_DIR = '/dev';
const DEV_NULL = '/dev/null';

function normalizeError(err, path) {
  if (err instanceof VfsError) return err;
  const rawCode = err && typeof err === 'object' && typeof err.code === 'string' ? err.code : '';
  if (rawCode && rawCode in ERRNO) return new VfsError(rawCode, path);
  const msg = String(err?.message || err || '').toLowerCase();
  if (msg.includes('read-only') || msg.includes('erofs')) return new VfsError('EROFS', path);
  if (msg.includes('not empty') || msg.includes('enotempty')) return new VfsError('ENOTEMPTY', path);
  if (msg.includes('already exists') || msg.includes('eexist')) return new VfsError('EEXIST', path);
  if (msg.includes('is a directory') || msg.includes('eisdir')) return new VfsError('EISDIR', path);
  if (msg.includes('not a directory') || msg.includes('enotdir')) return new VfsError('ENOTDIR', path);
  if (msg.includes('no such') || msg.includes('not found') || msg.includes('enoent')) return new VfsError('ENOENT', path);
  return new VfsError('EIO', path);
}

/** A mounted file that is read from its start again is fetched again after this time. */
const REMOTE_READ_FRESH_MS = 500;
/** A reader that continues in a file may pause this long before the file is fetched again. */
const REMOTE_READ_IDLE_MS = 10_000;
/** Written data that nobody closes, as with `ls >> log` in a loop, is stored after this pause. */
const WRITE_IDLE_MS = 500;

/**
 * Adapts `yorefs` to the servicer.
 *
 * Programs write in pieces of a few KB, but YoreFS can only store whole files, and on a mounted
 * volume that sends the whole file over the network. So writes collect in memory, one buffer for
 * each path. They are stored when the program closes the file, asks for a sync, moves the file,
 * or stops writing for a moment. All programs of a Terminal share the adapter and so see each
 * other's unsaved writes.
 *
 * @param {import('./yorefs.mjs').YoreFS} yorefs
 */
export function createYoreFSAdapter(yorefs) {
  if (!yorefs) throw new Error('createYoreFSAdapter requires a YoreFS instance.');

  /** Changes other than writes that are still running. `sync()` waits for them. */
  const pendingChanges = new Set();

  /**
   * path -> `{ mount, bytes, size, version, storedVersion, changedAt, storing, timer }`.
   * `bytes` may be longer than `size`. `version` counts changes, so that a change made while the
   * file is being stored is not lost.
   */
  const buffers = new Map();
  /** path -> why `sync()` gave up its buffer, until the program that wrote it is told. */
  const lost = new Map();
  /** path -> Promise of a buffer that is still being filled from the file. */
  const opening = new Map();

  // Whole-file cache for reading a mounted file in many pieces.
  let remoteRead = null; // { path, bytes, fetchedAt, usedAt }

  /** Forgets the cached content of `p`, or of any file. */
  const invalidateCache = (p = remoteRead?.path) => {
    if (remoteRead?.path === p) remoteRead = null;
  };
  yorefs.onMountChange(() => invalidateCache());

  async function track(op) {
    const p = op();
    pendingChanges.add(p);
    try {
      return await p;
    } finally {
      pendingChanges.delete(p);
    }
  }

  // ── Write buffers ─────────────────────────────────────────────────────────

  function storeSoon(p, buffer) {
    clearTimeout(buffer.timer);
    // A failure stays in the buffer: the next close or sync tries again and reports it.
    buffer.timer = setTimeout(() => { store(p, { isPartial: true }).catch(() => {}); }, WRITE_IDLE_MS);
    buffer.timer.unref?.();
  }

  /** Tells a program, once, that what was written to `p` had to be given up. */
  function reportLoss(p) {
    const err = lost.get(p);
    lost.delete(p);
    if (err) throw err;
  }

  /** Changes the content of `p` with `change(buffer)`. */
  async function edit(p, empty, change) {
    if (empty) lost.delete(p);
    else reportLoss(p);
    let buffer;
    // It may have been stored and let go while this waited for it.
    do buffer = await bufferFor(p, empty); while (buffers.get(p) !== buffer);
    change(buffer);
    buffer.version++;
    buffer.changedAt = Date.now();
    invalidateCache(p);
    storeSoon(p, buffer);
  }

  function resize(buffer, size) {
    if (size > buffer.bytes.length) {
      const grown = new Uint8Array(Math.max(size, buffer.bytes.length * 2, 4096));
      grown.set(buffer.bytes.subarray(0, buffer.size));
      buffer.bytes = grown;
    } else if (size < buffer.size) {
      // What a later write skips must read as zeros.
      buffer.bytes.fill(0, size, buffer.size);
    }
    buffer.size = size;
  }

  /**
   * The buffer of `p`, filled from the file unless `empty`. A new file is created at once, so that
   * a program learns right away when it can't.
   */
  async function bufferFor(p, empty = false) {
    for (;;) {
      const buffer = buffers.get(p);
      if (buffer) return buffer;
      if (!opening.has(p)) break;
      await opening.get(p);
    }
    const open = (async () => {
      const { mount } = yorefs.resolveMount(p);
      const st = await yorefs.stat(p);
      if (st?.type === 'dir') throw new VfsError('EISDIR', p);
      if (mount?.meta.readOnly) throw new VfsError('EROFS', p);
      let bytes = new Uint8Array(0);
      if (!st) {
        const parent = dirname(p);
        const pStat = await yorefs.stat(parent);
        if (!pStat) throw new VfsError('ENOENT', parent);
        if (pStat.type !== 'dir') throw new VfsError('ENOTDIR', parent);
        await yorefs.writeFile(p, bytes);
      } else if (!empty) {
        bytes = new Uint8Array(await yorefs.readFile(p));
      }
      const buffer = {
        mount,
        bytes,
        size: bytes.length,
        version: 0,
        storedVersion: 0,
        changedAt: Date.now(),
        storing: null,
        timer: null,
      };
      buffers.set(p, buffer);
      storeSoon(p, buffer);
      return buffer;
    })();
    opening.set(p, open);
    try {
      return await open;
    } finally {
      opening.delete(p);
    }
  }

  /** Stores the buffer of `p` and lets go of it. Keeps it when the file system refuses. */
  async function store(p, { isPartial = false } = {}) {
    for (;;) {
      await opening.get(p)?.catch(() => {});
      const buffer = buffers.get(p);
      if (!buffer) return;
      if (buffer.storing) {
        await buffer.storing.catch(() => {});
        continue;
      }
      clearTimeout(buffer.timer);
      if (buffer.version === buffer.storedVersion) {
        buffers.delete(p);
        return;
      }
      // Without its volume, the path would be one on another disk.
      if (yorefs.resolveMount(p).mount !== buffer.mount) throw new VfsError('EIO', p);
      const { version } = buffer;
      buffer.storing = yorefs.writeFile(p, buffer.bytes.slice(0, buffer.size), '/', { isPartial });
      try {
        await buffer.storing;
        buffer.storedVersion = version;
      } finally {
        buffer.storing = null;
        invalidateCache(p);
      }
    }
  }

  /** As `store()`, but what can't be stored is given up, and `lost` says so. */
  async function storeOrLose(p) {
    try {
      await store(p);
    } catch (err) {
      const error = normalizeError(err, p);
      dropBuffer(p);
      lost.set(p, error);
      throw error;
    }
  }

  function dropBuffer(p) {
    clearTimeout(buffers.get(p)?.timer);
    buffers.delete(p);
  }

  const buffersIn = (dir) =>
    Array.from(buffers.keys()).filter((p) => p === dir || p.startsWith(dir + '/'));

  // ── Operations ────────────────────────────────────────────────────────────

  async function stat(rawPath) {
    const p = normalizePath(rawPath, '/', yorefs.home);
    if (p === DEV_NULL) return { type: 'file', size: 0 };
    if (p === DEV_DIR) return { type: 'dir', size: 0 };
    const buffer = buffers.get(p);
    if (buffer) return { type: 'file', size: buffer.size, modifiedAt: buffer.changedAt };
    try {
      const st = await yorefs.stat(p);
      if (!st) return null;
      return {
        type: st.type === 'dir' ? 'dir' : 'file',
        size: Number(st.size || 0),
        modifiedAt: Number.isFinite(st.mtimeMs) ? st.mtimeMs : undefined,
      };
    } catch (err) {
      throw normalizeError(err, p);
    }
  }

  async function list(rawPath) {
    const p = normalizePath(rawPath, '/', yorefs.home);
    if (p === DEV_DIR) return [{ name: 'null', type: 'file' }];
    try {
      // Invisible items too: `rm -r` must delete them, and `ls` hides dot files itself.
      const entries = await yorefs.readdir(p, '/', { includeHidden: true });
      const out = entries.map((e) => ({
        name: e.name,
        type: e.type === 'dir' ? 'dir' : 'file',
      }));
      if (p === '/' && !out.some((e) => e.name === 'dev')) {
        out.push({ name: 'dev', type: 'dir' });
        out.sort((a, b) => a.name.localeCompare(b.name));
      }
      return out;
    } catch (err) {
      throw normalizeError(err, p);
    }
  }

  /** The cached content of mounted file `p`, if a read at `offset` may still use it. */
  function cachedRead(p, offset) {
    if (remoteRead?.path !== p) return null;
    const now = Date.now();
    const fresh = offset > 0
      ? now - remoteRead.usedAt < REMOTE_READ_IDLE_MS
      : now - remoteRead.fetchedAt < REMOTE_READ_FRESH_MS;
    if (!fresh) return null;
    remoteRead.usedAt = now;
    return remoteRead.bytes;
  }

  async function readWholeBytes(p) {
    const st = await yorefs.stat(p);
    if (!st) throw new VfsError('ENOENT', p);
    if (st.type === 'dir') throw new VfsError('EISDIR', p);
    const bytes = await yorefs.readFile(p);
    const u8 = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes);
    if (yorefs.resolveMount(p).mount) {
      const now = Date.now();
      remoteRead = { path: p, bytes: u8, fetchedAt: now, usedAt: now };
    }
    return u8;
  }

  async function read(rawPath, offset = 0, length = Infinity) {
    const p = normalizePath(rawPath, '/', yorefs.home);
    if (p === DEV_NULL) return new Uint8Array(0);
    try {
      const start = Math.max(0, offset | 0);
      const buffer = buffers.get(p);
      const bytes = buffer
        ? buffer.bytes.subarray(0, buffer.size)
        : cachedRead(p, start) ?? await readWholeBytes(p);
      const end = length === Infinity ? bytes.length : Math.min(bytes.length, start + (length | 0));
      return bytes.slice(start, Math.max(start, end));
    } catch (err) {
      throw normalizeError(err, p);
    }
  }

  async function write(rawPath, offset, bytes) {
    const p = normalizePath(rawPath, '/', yorefs.home);
    if (p === DEV_NULL) return bytes.length;
    try {
      if (bytes.length === 0) {
        await bufferFor(p); // Creates the file.
        return 0;
      }
      await edit(p, false, (buffer) => {
        const start = offset === AT_END ? buffer.size : Math.max(0, offset | 0);
        resize(buffer, Math.max(buffer.size, start + bytes.length));
        buffer.bytes.set(bytes, start);
      });
      return bytes.length;
    } catch (err) {
      throw normalizeError(err, p);
    }
  }

  async function truncate(rawPath, size) {
    const p = normalizePath(rawPath, '/', yorefs.home);
    if (p === DEV_NULL) return;
    try {
      const target = Math.max(0, size | 0);
      await edit(p, target === 0, (buffer) => resize(buffer, target));
    } catch (err) {
      throw normalizeError(err, p);
    }
  }

  /** Stores what was written to a file. Fails when the file system refuses it. */
  async function close(rawPath) {
    const p = normalizePath(rawPath, '/', yorefs.home);
    await storeOrLose(p).catch(() => {});
    // Its own failure, or that of a `sync()` before or meanwhile.
    reportLoss(p);
  }

  async function mkdir(rawPath) {
    const p = normalizePath(rawPath, '/', yorefs.home);
    if (p === DEV_DIR || p.startsWith(DEV_DIR + '/')) throw new VfsError('EPERM', p);
    invalidateCache();
    return track(async () => {
      try {
        const existing = await yorefs.stat(p);
        if (existing) throw new VfsError('EEXIST', p);
        const parent = dirname(p);
        const pStat = await yorefs.stat(parent);
        if (!pStat) throw new VfsError('ENOENT', parent);
        if (pStat.type !== 'dir') throw new VfsError('ENOTDIR', parent);
        await yorefs.mkdir(p, { recursive: false });
      } catch (err) {
        throw normalizeError(err, p);
      }
    });
  }

  async function remove(rawPath) {
    const p = normalizePath(rawPath, '/', yorefs.home);
    if (p === DEV_DIR || p.startsWith(DEV_DIR + '/')) throw new VfsError('EPERM', p);
    invalidateCache();
    return track(async () => {
      try {
        const st = await yorefs.stat(p);
        if (!st) throw new VfsError('ENOENT', p);
        if (st.type === 'dir') {
          const children = await yorefs.readdir(p, '/', { includeHidden: true });
          if (children.length > 0) throw new VfsError('ENOTEMPTY', p);
        }
        await buffers.get(p)?.storing?.catch(() => {});
        dropBuffer(p);
        lost.delete(p);
        await yorefs.rm(p, { recursive: false });
      } catch (err) {
        throw normalizeError(err, p);
      }
    });
  }

  async function move(rawSrc, rawDst) {
    const src = normalizePath(rawSrc, '/', yorefs.home);
    const dst = normalizePath(rawDst, '/', yorefs.home);
    if (
      src === DEV_DIR || src.startsWith(DEV_DIR + '/') ||
      dst === DEV_DIR || dst.startsWith(DEV_DIR + '/')
    ) {
      throw new VfsError('EPERM', src);
    }
    invalidateCache();
    return track(async () => {
      try {
        const srcStat = await stat(src);
        if (!srcStat) throw new VfsError('ENOENT', src);
        if (src === dst) return;
        if (src === '/' || dst === '/' || dst.startsWith(src + '/')) {
          throw new VfsError('EINVAL', dst);
        }
        const parent = dirname(dst);
        const parentStat = await stat(parent);
        if (!parentStat) throw new VfsError('ENOENT', parent);
        if (parentStat.type !== 'dir') throw new VfsError('ENOTDIR', parent);
        const target = await stat(dst);
        if (target) {
          if (srcStat.type === 'dir' && target.type !== 'dir') throw new VfsError('ENOTDIR', dst);
          if (srcStat.type !== 'dir' && target.type === 'dir') throw new VfsError('EISDIR', dst);
          if (target.type === 'dir' && (await list(dst)).length > 0) {
            throw new VfsError('ENOTEMPTY', dst);
          }
        }
        for (const written of buffersIn(src)) await store(written);
        await buffers.get(dst)?.storing?.catch(() => {});
        dropBuffer(dst);
        // Replaces the target, and keeps it when the move fails.
        await yorefs.rename(src, dst);
      } catch (err) {
        throw normalizeError(err, src);
      }
    });
  }

  /** Sets a modification date, after storing what was written, since that sets the date too. */
  async function setModifiedAt(rawPath, ms) {
    const p = normalizePath(rawPath, '/', yorefs.home);
    if (p === DEV_DIR || p.startsWith(DEV_DIR + '/')) return;
    return track(async () => {
      try {
        await store(p);
        await yorefs.setModifiedAt(p, ms);
      } catch (err) {
        throw normalizeError(err, p);
      }
    });
  }

  /**
   * Stores everything that was written. Fails with the first error, after trying all files. A program that still
   * has one of the failed files open learns of it at its next write or close.
   */
  async function sync() {
    // A failed change was already reported to the program that made it.
    await Promise.allSettled(pendingChanges);
    const written = new Set([...buffers.keys(), ...opening.keys()]);
    const results = await Promise.allSettled(Array.from(written, storeOrLose));
    const failed = results.find((r) => r.status === 'rejected');
    if (failed) throw failed.reason;
  }

  /** Stores everything that was written to files in `dir`, and keeps what can't be stored. */
  async function flush(dir = '/') {
    await Promise.allSettled(pendingChanges);
    const written = new Set([...buffers.keys(), ...opening.keys()]
      .filter((p) => dir === '/' || p.startsWith(dir + '/')));
    await Promise.all(Array.from(written, (p) => store(p).catch((err) => { throw normalizeError(err, p); })));
  }

  const stopWatchingUnmounts = yorefs.onBeforeUnmount(flush);
  /** The last call: stores what was written. */
  async function dispose() {
    await sync().catch(() => {});
    stopWatchingUnmounts();
  }

  return { stat, list, read, write, truncate, close, mkdir, remove, move, setModifiedAt, sync, flush, dispose };
}
