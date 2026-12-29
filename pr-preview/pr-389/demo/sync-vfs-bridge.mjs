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
  SPAWN_CAPTURE: 12,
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

// ── OP.SPAWN / PIPELINE / REDIRECT / CAPTURE / FORK Codecs ──────────────────
// Exact wire format produced by Yore's `yore_spawn.c` & `ash-forkshell.patch`.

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
  return { argv, cwd };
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
  return { stages, cwd };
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

  return { argv, redirs, cwd };
}

export function encodeSpawnCapture(v, argbufBytes, argc) {
  if (argbufBytes.length > v.capacity) throw new VfsError('EMSGSIZE', '<spawn_capture>');
  v.data.set(argbufBytes, 0);
  v.ctrl[I_OP] = OP.SPAWN_CAPTURE;
  v.ctrl[I_REQ_LEN] = argbufBytes.length;
  v.ctrl[I_ARG_LEN] = argc;
  return v;
}

export function decodeSpawnCapture(v) {
  return decodeSpawn(v);
}

export function encodeSpawnCaptureResult(v, captured) {
  if (!captured) {
    v.ctrl[I_STATUS] = 1;
    v.ctrl[I_WROTE] = 0;
    v.ctrl[I_RES_LEN] = 0;
    return v;
  }
  const toWrite = captured.length > v.capacity ? v.capacity : captured.length;
  v.data.set(captured.subarray(0, toWrite), 0);
  v.ctrl[I_STATUS] = 0;
  v.ctrl[I_WROTE] = toWrite;
  v.ctrl[I_RES_LEN] = toWrite;
  return v;
}

export function encodeFork(v, op, blockBytes, bg = 0) {
  if (blockBytes.length > v.capacity) throw new VfsError('EMSGSIZE', '<fork>');
  v.data.set(blockBytes, 0);
  v.ctrl[I_OP] = op;
  v.ctrl[I_REQ_LEN] = blockBytes.length;
  v.ctrl[I_ARG_OFF] = bg | 0;
  v.ctrl[I_ARG_LEN] = 0;
  return v;
}

export function decodeFork(v) {
  return {
    block: v.data.slice(0, v.ctrl[I_REQ_LEN]),
    bg: v.ctrl[I_ARG_OFF],
  };
}

export function encodeForkCaptureResult(v, result) {
  if (!result) {
    v.ctrl[I_STATUS] = 1;
    v.ctrl[I_WROTE] = 0;
    v.ctrl[I_RES_LEN] = 0;
    return v;
  }
  const toWrite = result.captured.length > v.capacity ? v.capacity : result.captured.length;
  v.data.set(result.captured.subarray(0, toWrite), 0);
  v.ctrl[I_STATUS] = 0;
  v.ctrl[I_WROTE] = toWrite;
  v.ctrl[I_RES_LEN] = toWrite;
  v.ctrl[I_ARG_LEN] = result.status & 0xff;
  return v;
}

export function decodeForkPipeline(v) {
  const raw = v.data.slice(0, v.ctrl[I_REQ_LEN]);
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

  readStdin(size) {
    const want = Math.min(size, this.capacity);
    const { bytes } = this._round(OP.READ_STDIN, { argLen: want }, '<stdin>');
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

  pollStdinMs(ms) {
    encodeRequest(this._v, OP.POLL_STDIN_MS, { argLen: ms });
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

  writeStdout(bytes) {
    if (bytes.length > this.capacity) bytes = bytes.subarray(0, this.capacity);
    this._v.data.set(bytes, 0);
    this._v.ctrl[I_OP] = OP.WRITE_STDOUT;
    this._v.ctrl[I_REQ_LEN] = bytes.length;
    Atomics.store(this._v.ctrl, I_TURN, TURN_SERVICER);
    this._onGo();
    Atomics.wait(this._v.ctrl, I_TURN, TURN_SERVICER);
    return decodeResponse(this._v).wrote;
  }

  spawn(argbufBytes, argc) {
    encodeSpawn(this._v, argbufBytes, argc);
    Atomics.store(this._v.ctrl, I_TURN, TURN_SERVICER);
    this._onGo();
    Atomics.wait(this._v.ctrl, I_TURN, TURN_SERVICER);
    const res = decodeResponse(this._v);
    if (res.status !== 0) return 127;
    return decodeSpawnResult(this._v);
  }

  spawnPipeline(pipelineBuf, nstages) {
    encodeSpawnPipeline(this._v, pipelineBuf, nstages);
    Atomics.store(this._v.ctrl, I_TURN, TURN_SERVICER);
    this._onGo();
    Atomics.wait(this._v.ctrl, I_TURN, TURN_SERVICER);
    const res = decodeResponse(this._v);
    if (res.status !== 0) return 127;
    return decodeSpawnResult(this._v);
  }

  spawnRedirect(buf, argc, nredirs) {
    encodeSpawnRedirect(this._v, buf, argc, nredirs);
    Atomics.store(this._v.ctrl, I_TURN, TURN_SERVICER);
    this._onGo();
    Atomics.wait(this._v.ctrl, I_TURN, TURN_SERVICER);
    const res = decodeResponse(this._v);
    if (res.status !== 0) return 127;
    return decodeSpawnResult(this._v);
  }

  spawnCapture(argbufBytes, argc) {
    encodeSpawnCapture(this._v, argbufBytes, argc);
    Atomics.store(this._v.ctrl, I_TURN, TURN_SERVICER);
    this._onGo();
    Atomics.wait(this._v.ctrl, I_TURN, TURN_SERVICER);
    if (this._v.ctrl[I_STATUS] !== 0) return { error: true };
    const capturedBytes = this._v.ctrl[I_WROTE];
    const dataView = this._v.data.slice(0, capturedBytes);
    return { capturedBytes, dataView };
  }

  forkRun(blockBytes, bg) {
    encodeFork(this._v, OP.FORK_RUN, blockBytes, bg);
    Atomics.store(this._v.ctrl, I_TURN, TURN_SERVICER);
    this._onGo();
    Atomics.wait(this._v.ctrl, I_TURN, TURN_SERVICER);
    const res = decodeResponse(this._v);
    if (res.status !== 0) return -1;
    return decodeSpawnResult(this._v);
  }

  forkCapture(blockBytes) {
    encodeFork(this._v, OP.FORK_CAPTURE, blockBytes, 0);
    Atomics.store(this._v.ctrl, I_TURN, TURN_SERVICER);
    this._onGo();
    Atomics.wait(this._v.ctrl, I_TURN, TURN_SERVICER);
    if (this._v.ctrl[I_STATUS] !== 0) return { error: true };
    const capturedBytes = this._v.ctrl[I_WROTE];
    return {
      capturedBytes,
      dataView: this._v.data.slice(0, capturedBytes),
      status: this._v.ctrl[I_ARG_LEN],
    };
  }

  forkPipeline(buf, bg) {
    encodeFork(this._v, OP.FORK_PIPELINE, buf, bg);
    Atomics.store(this._v.ctrl, I_TURN, TURN_SERVICER);
    this._onGo();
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
  const doSpawnCapture = opts.spawnCapture;
  const doForkRun = opts.forkRun;
  const doForkCapture = opts.forkCapture;
  const doForkPipeline = opts.forkPipeline;
  const doStdoutWrite = opts.stdoutWrite;
  const doStdinReadable = opts.stdinReadable;

  let stdinBuf = new Uint8Array(0);
  let stdinEof = false;
  let ttyBuf = new Uint8Array(0);
  let ttyEof = false;

  const wake = () => {
    Atomics.store(v.ctrl, I_TURN, TURN_WORKER);
    Atomics.notify(v.ctrl, I_TURN);
  };

  async function service() {
    // Acquire barrier pairing with worker's Atomics.store(TURN, TURN_SERVICER).
    Atomics.load(v.ctrl, I_TURN);
    let result = {};
    try {
      const req = decodeRequest(v);
      switch (req.op) {
        case OP.READ_STDIN: {
          if (stdinBuf.length === 0 && !stdinEof) {
            const chunk = readStdin ? await readStdin() : null;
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
          let ready = stdinBuf.length > 0 || stdinEof;
          if (!ready && doStdinReadable) ready = await doStdinReadable(req.argLen);
          result = { wrote: ready ? 1 : 0 };
          break;
        }
        case OP.POLL_STDIN: {
          result = { wrote: stdinBuf.length > 0 || stdinEof ? 1 : 0 };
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
          if (doStdoutWrite) await doStdoutWrite(outBytes);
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
        case OP.SPAWN: {
          const { argv, cwd } = decodeSpawn(v);
          let exitCode = 127;
          if (doSpawn) {
            try {
              exitCode = await doSpawn(argv, cwd);
            } catch {
              exitCode = 1;
            }
          }
          encodeSpawnResult(v, exitCode);
          wake();
          return;
        }
        case OP.SPAWN_PIPELINE: {
          const { stages, cwd } = decodeSpawnPipeline(v);
          let pipeExitCode = 127;
          if (doSpawnPipeline) {
            try {
              pipeExitCode = await doSpawnPipeline(stages, cwd);
            } catch {
              pipeExitCode = 1;
            }
          }
          encodeSpawnResult(v, pipeExitCode);
          wake();
          return;
        }
        case OP.SPAWN_REDIRECT: {
          const { argv: rdArgv, redirs, cwd } = decodeSpawnRedirect(v);
          let rdExitCode = 127;
          if (doSpawnRedirect) {
            try {
              rdExitCode = await doSpawnRedirect(rdArgv, redirs, cwd);
            } catch {
              rdExitCode = 1;
            }
          }
          encodeSpawnResult(v, rdExitCode);
          wake();
          return;
        }
        case OP.SPAWN_CAPTURE: {
          const { argv: capArgv, cwd } = decodeSpawnCapture(v);
          let captured = null;
          if (doSpawnCapture) {
            try {
              captured = await doSpawnCapture(capArgv, cwd);
            } catch {
              captured = null;
            }
          }
          encodeSpawnCaptureResult(v, captured);
          wake();
          return;
        }
        case OP.FORK_RUN: {
          const { block, bg } = decodeFork(v);
          let forkExitCode = -1;
          if (doForkRun) {
            try {
              forkExitCode = await doForkRun(block, bg);
            } catch {
              forkExitCode = -1;
            }
          }
          encodeSpawnResult(v, forkExitCode);
          wake();
          return;
        }
        case OP.FORK_CAPTURE: {
          const { block: capBlock } = decodeFork(v);
          let forkCaptured = null;
          if (doForkCapture) {
            try {
              forkCaptured = await doForkCapture(capBlock);
            } catch {
              forkCaptured = null;
            }
          }
          encodeForkCaptureResult(
            v,
            forkCaptured ? { captured: forkCaptured.captured, status: forkCaptured.status } : null,
          );
          wake();
          return;
        }
        case OP.FORK_PIPELINE: {
          const { blocks, bg: plBg } = decodeForkPipeline(v);
          let plExitCode = -1;
          if (doForkPipeline) {
            try {
              plExitCode = await doForkPipeline(blocks, plBg);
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

export function createYoreFSAdapter(yorefs) {
  if (!yorefs) throw new Error('createYoreFSAdapter requires a YoreFS instance.');

  const pendingWrites = new Set();
  // Short-lived single-file read cache for multi-chunk WASI `fd_read` over remote
  // AFP mounts so `cat`, `wc`, `sha256sum`, etc. don't re-fetch the entire file per 4KB chunk.
  let remoteReadCache = null; // { path, bytes, ts }
  const REMOTE_CACHE_TTL_MS = 500;

  const invalidateCache = () => {
    remoteReadCache = null;
  };
  yorefs.onMountChange(invalidateCache);

  async function track(op) {
    const p = op();
    pendingWrites.add(p);
    try {
      return await p;
    } finally {
      pendingWrites.delete(p);
    }
  }

  async function stat(rawPath) {
    const p = normalizePath(rawPath, '/', yorefs.home);
    if (p === DEV_NULL) return { type: 'file', size: 0 };
    if (p === DEV_DIR) return { type: 'dir', size: 0 };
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
      const entries = await yorefs.readdir(p);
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

  async function readWholeBytes(p) {
    const resolved = yorefs.resolveMount(p);
    if (
      resolved.mount &&
      remoteReadCache &&
      remoteReadCache.path === p &&
      Date.now() - remoteReadCache.ts < REMOTE_CACHE_TTL_MS
    ) {
      return remoteReadCache.bytes;
    }
    const bytes = await yorefs.readFile(p);
    const u8 = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes);
    if (resolved.mount) {
      remoteReadCache = { path: p, bytes: u8, ts: Date.now() };
    }
    return u8;
  }

  async function read(rawPath, offset = 0, length = Infinity) {
    const p = normalizePath(rawPath, '/', yorefs.home);
    if (p === DEV_NULL) return new Uint8Array(0);
    try {
      const st = await yorefs.stat(p);
      if (!st) throw new VfsError('ENOENT', p);
      if (st.type === 'dir') throw new VfsError('EISDIR', p);
      const bytes = await readWholeBytes(p);
      const start = Math.max(0, offset | 0);
      const end = length === Infinity ? bytes.length : Math.min(bytes.length, start + (length | 0));
      return bytes.slice(start, Math.max(start, end));
    } catch (err) {
      throw normalizeError(err, p);
    }
  }

  async function write(rawPath, offset, bytes) {
    const p = normalizePath(rawPath, '/', yorefs.home);
    if (p === DEV_NULL) return bytes.length;
    invalidateCache();
    return track(async () => {
      try {
        const st = await yorefs.stat(p);
        if (st && st.type === 'dir') throw new VfsError('EISDIR', p);
        if (!st) {
          const parent = dirname(p);
          const pStat = await yorefs.stat(parent);
          if (!pStat) throw new VfsError('ENOENT', parent);
          if (pStat.type !== 'dir') throw new VfsError('ENOTDIR', parent);
        }
        const cur = st ? await yorefs.readFile(p) : new Uint8Array(0);
        const start = Math.max(0, offset | 0);
        const end = start + bytes.length;
        const nextLen = Math.max(cur.length, end);
        const next = new Uint8Array(nextLen);
        next.set(cur, 0);
        next.set(bytes, start);
        await yorefs.writeFile(p, next);
        return bytes.length;
      } catch (err) {
        throw normalizeError(err, p);
      }
    });
  }

  async function truncate(rawPath, size) {
    const p = normalizePath(rawPath, '/', yorefs.home);
    if (p === DEV_NULL) return;
    invalidateCache();
    return track(async () => {
      try {
        const st = await yorefs.stat(p);
        if (st && st.type === 'dir') throw new VfsError('EISDIR', p);
        const cur = st ? await yorefs.readFile(p) : new Uint8Array(0);
        const targetSize = Math.max(0, size | 0);
        const next = new Uint8Array(targetSize);
        next.set(cur.subarray(0, Math.min(cur.length, targetSize)), 0);
        await yorefs.writeFile(p, next);
      } catch (err) {
        throw normalizeError(err, p);
      }
    });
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
          const children = await yorefs.readdir(p);
          if (children.length > 0) throw new VfsError('ENOTEMPTY', p);
        }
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
          // Remove existing target file/empty dir before replacing if needed
          if (target.type === 'file') {
            await yorefs.rm(dst, { recursive: false }).catch(() => {});
          }
        }
        await yorefs.mv(src, dst);
      } catch (err) {
        throw normalizeError(err, src);
      }
    });
  }

  async function sync() {
    await Promise.all(Array.from(pendingWrites));
  }

  return { stat, list, read, write, truncate, mkdir, remove, move, sync };
}
