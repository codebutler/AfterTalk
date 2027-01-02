// basilisk-ether-ring.mjs
// Lock-free SharedArrayBuffer Ethernet RX ring for Basilisk II host -> guest delivery.
// Required because Basilisk II's Emscripten main loop blocks inside Atomics.wait and
// never returns to the Worker event loop to drain postMessage for inbound frames.

export const ETHER_MAX_FRAME = 1514;
export const ETHER_SLOT_BYTES = 2 + ETHER_MAX_FRAME;
export const ETHER_SLOTS = 32;
export const ETHER_HEADER_I32 = 2;
export const ETHER_RING_BYTES = ETHER_HEADER_I32 * 4 + ETHER_SLOTS * ETHER_SLOT_BYTES;

const HEAD = 0;
const TAIL = 1;

function slotOffset(slot) {
  return ETHER_HEADER_I32 * 4 + slot * ETHER_SLOT_BYTES;
}

function nextSlot(i) {
  return (i + 1) % ETHER_SLOTS;
}

/** Main-thread writer feeding inbound L2 switch frames to the emulator worker. */
export function createEtherRingWriter(sab) {
  const meta = new Int32Array(sab, 0, ETHER_HEADER_I32);
  const bytes = new Uint8Array(sab);
  return {
    push(frame) {
      const len = Math.min(frame.byteLength, ETHER_MAX_FRAME);
      if (len < 14) return false;
      const head = Atomics.load(meta, HEAD);
      const tail = Atomics.load(meta, TAIL);
      const next = nextSlot(head);
      if (next === tail) return false; // ring full
      const off = slotOffset(head);
      bytes[off] = len & 0xff;
      bytes[off + 1] = (len >> 8) & 0xff;
      bytes.set(frame.subarray(0, len), off + 2);
      Atomics.store(meta, HEAD, next);
      return true;
    },
  };
}

/** Worker-side synchronous reader called by `workerApi.etherRead`. */
export function createEtherRingReader(sab) {
  const meta = new Int32Array(sab, 0, ETHER_HEADER_I32);
  const bytes = new Uint8Array(sab);
  return {
    pop(dest) {
      const head = Atomics.load(meta, HEAD);
      const tail = Atomics.load(meta, TAIL);
      if (head === tail) return 0;
      const off = slotOffset(tail);
      const len = bytes[off] | (bytes[off + 1] << 8);
      const n = Math.min(len, dest.byteLength, ETHER_MAX_FRAME);
      if (n > 0) dest.set(bytes.subarray(off + 2, off + 2 + n), 0);
      Atomics.store(meta, TAIL, nextSlot(tail));
      return n;
    },
  };
}
