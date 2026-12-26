// wasi-shim.js
// Minimal, zero-dependency browser WASI Preview 1 (`wasi_snapshot_preview1`)
// host shim tailored for `AfterTalkEmbed.wasm` (WASI reactor module).
//
// Per `Embed/README.md`, `AfterTalkEmbed.wasm` invokes `clock_time_get`,
// `random_get`, and `environ_sizes_get` at runtime while declaring the standard
// WASI Preview 1 libc imports. Every declared import is implemented cleanly so
// `WebAssembly.instantiate` succeeds in all modern browsers without Node polyfills.

const ERRNO_SUCCESS = 0;
const ERRNO_BADF = 8;
const ERRNO_NOSYS = 52;

/**
 * Create a `wasi_snapshot_preview1` import object bound to a WebAssembly
 * instance's linear memory (attached via `bindMemory(memory)` right after instantiation).
 */
export function createBrowserWASI(onStderr = null) {
  let memory = null;
  const decoder = new TextDecoder();

  const view = () => new DataView(memory.buffer);
  const u8 = () => new Uint8Array(memory.buffer);

  const wasiImport = {
    args_sizes_get(argcPtr, argvBufSizePtr) {
      const v = view();
      v.setUint32(argcPtr, 0, true);
      v.setUint32(argvBufSizePtr, 0, true);
      return ERRNO_SUCCESS;
    },
    args_get() {
      return ERRNO_SUCCESS;
    },
    environ_sizes_get(countPtr, bufSizePtr) {
      const v = view();
      v.setUint32(countPtr, 0, true);
      v.setUint32(bufSizePtr, 0, true);
      return ERRNO_SUCCESS;
    },
    environ_get() {
      return ERRNO_SUCCESS;
    },
    clock_res_get(_id, resPtr) {
      view().setBigUint64(resPtr, 1_000_000n, true);
      return ERRNO_SUCCESS;
    },
    clock_time_get(clockId, _precision, timePtr) {
      // WASI clock IDs: 0 = realtime (Unix ns), 1 = monotonic (performance.now ns).
      let ns;
      if (clockId === 0) {
        ns = BigInt(Date.now()) * 1_000_000n;
      } else {
        ns = BigInt(Math.round(performance.now() * 1_000_000));
      }
      view().setBigUint64(timePtr, ns, true);
      return ERRNO_SUCCESS;
    },
    random_get(bufPtr, bufLen) {
      const target = u8().subarray(bufPtr, bufPtr + bufLen);
      // Web Crypto getRandomValues has a 65536-byte per-call quota.
      for (let off = 0; off < target.length; off += 65536) {
        crypto.getRandomValues(target.subarray(off, Math.min(target.length, off + 65536)));
      }
      return ERRNO_SUCCESS;
    },
    fd_write(fd, iovsPtr, iovsLen, nwrittenPtr) {
      const v = view();
      const mem = u8();
      let total = 0;
      let text = "";
      for (let i = 0; i < iovsLen; i++) {
        const ptr = v.getUint32(iovsPtr + i * 8, true);
        const len = v.getUint32(iovsPtr + i * 8 + 4, true);
        total += len;
        if (fd === 1 || fd === 2) {
          text += decoder.decode(mem.subarray(ptr, ptr + len));
        }
      }
      if ((fd === 1 || fd === 2) && text && onStderr) {
        onStderr(text);
      }
      v.setUint32(nwrittenPtr, total, true);
      return ERRNO_SUCCESS;
    },
    fd_read(_fd, _iovsPtr, _iovsLen, nreadPtr) {
      view().setUint32(nreadPtr, 0, true);
      return ERRNO_BADF;
    },
    fd_close() {
      return ERRNO_SUCCESS;
    },
    fd_fdstat_get(fd, statPtr) {
      if (fd > 2) return ERRNO_BADF;
      const v = view();
      v.setUint8(statPtr, 2); // FILETYPE_CHARACTER_DEVICE
      v.setUint16(statPtr + 2, 0, true);
      v.setBigUint64(statPtr + 8, 0n, true);
      v.setBigUint64(statPtr + 16, 0n, true);
      return ERRNO_SUCCESS;
    },
    fd_fdstat_set_flags() {
      return ERRNO_SUCCESS;
    },
    fd_prestat_get() {
      return ERRNO_BADF;
    },
    fd_prestat_dir_name() {
      return ERRNO_BADF;
    },
    fd_seek() {
      return ERRNO_BADF;
    },
    fd_tell() {
      return ERRNO_BADF;
    },
    fd_sync() {
      return ERRNO_SUCCESS;
    },
    fd_filestat_get() {
      return ERRNO_BADF;
    },
    fd_readdir() {
      return ERRNO_BADF;
    },
    path_open() {
      return ERRNO_NOSYS;
    },
    path_filestat_get() {
      return ERRNO_NOSYS;
    },
    path_create_directory() {
      return ERRNO_NOSYS;
    },
    path_remove_directory() {
      return ERRNO_NOSYS;
    },
    path_unlink_file() {
      return ERRNO_NOSYS;
    },
    path_rename() {
      return ERRNO_NOSYS;
    },
    poll_oneoff(_inPtr, _outPtr, _nsubscriptions, neventsPtr) {
      view().setUint32(neventsPtr, 0, true);
      return ERRNO_SUCCESS;
    },
    sched_yield() {
      return ERRNO_SUCCESS;
    },
    proc_exit(code) {
      throw new Error(`WASI proc_exit(${code})`);
    },
  };

  return {
    wasiImport,
    bindMemory(mem) {
      memory = mem;
    },
  };
}
