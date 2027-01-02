// wasm-memory.js
// Copies bytes into the memory of `AfterTalkGUI.wasm`. Shared by its own page and the web demo.

/** The app takes sizes as 32-bit numbers with a sign. */
const LARGEST_SIZE = 0x7fff_ffff;

/** The bytes do not fit into the app's memory. */
export class WasmMemoryFullError extends Error {
  constructor(byteLength) {
    super(`${byteLength} bytes do not fit into the app's memory`);
    this.name = 'WasmMemoryFullError';
  }
}

/** @param {() => object} getExports gives the exports of `AfterTalkGUI.wasm` */
export function createWasmWriter(getExports) {
  /** `malloc` answers 0 when there is no room, and writing there would damage the program's own data. */
  function allocate(byteLength) {
    // Addresses above 2 GB arrive as negative numbers.
    const ptr = byteLength <= LARGEST_SIZE ? getExports().wasi_gui_alloc(Math.max(1, byteLength)) >>> 0 : 0;
    if (ptr === 0) throw new WasmMemoryFullError(byteLength);
    return ptr;
  }

  /** Calls `fn(ptr, length)` with a copy of `bytes` in the app's memory, which lasts until `fn` returns. */
  function withWasmBytes(bytes, fn) {
    const ptr = allocate(bytes.byteLength);
    try {
      new Uint8Array(getExports().memory.buffer, ptr, bytes.byteLength).set(bytes);
      return fn(ptr, bytes.byteLength);
    } finally {
      getExports().wasi_gui_free(ptr);
    }
  }

  /**
   * As `withWasmBytes()`, for a file of any size. The app makes a copy of its own and stops for good when
   * that does not fit, so this first looks whether there is room for it.
   */
  function withWasmFile(bytes, fn) {
    return withWasmBytes(bytes, (ptr, length) => {
      getExports().wasi_gui_free(allocate(length));
      return fn(ptr, length);
    });
  }

  return { withWasmBytes, withWasmFile };
}
