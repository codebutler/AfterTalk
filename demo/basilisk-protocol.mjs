// basilisk-protocol.mjs
// SharedArrayBuffer layout and lock helpers for the Infinite Mac Basilisk II
// workerApi contract (Apache-2.0, adapted from Infinite Mac / Yore).
// Pure zero-DOM ES module.

/** Infinite Mac InputBufferAddresses — Int32 indices into the control SAB. */
export const INPUT = Object.freeze({
  lock: 0,
  mousePositionFlag: 1,
  mousePositionX: 2,
  mousePositionY: 3,
  mouseButtonState: 4, // -1 = no change, 0 = up, 1 = down
  keyEventFlag: 5,
  keyCode: 6,
  keyState: 7,
  stopFlag: 8,
  ethernetInterruptFlag: 9,
  audioContextRunningFlag: 10,
  speedFlag: 11,
  speed: 12,
  mouseDeltaX: 13,
  mouseDeltaY: 14,
  keyModifiers: 15,
  mouseButton2State: 16,
  useMouseDeltasFlag: 17,
  useMouseDeltas: 18,
  paused: 19,
  // Host/worker status slots
  frameReady: 20,
  screenW: 21,
  screenH: 22,
  running: 23,
  frameRequest: 24,
});

export const CONTROL_I32_LEN = 32;

/** Cyclical lock states shared between host UI thread and emulator worker. */
export const LOCK = Object.freeze({
  READY_FOR_UI_THREAD: 0,
  UI_THREAD_LOCK: 1,
  READY_FOR_EMUL_THREAD: 2,
  EMUL_THREAD_LOCK: 3,
});

export const DISK_BLOCK_SIZE = 4096;

export function framebufferByteLength(maxW, maxH) {
  return maxW * maxH * 4;
}

export function dirtyBitmapByteLength(diskBytes) {
  const nBlocks = Math.ceil(diskBytes / DISK_BLOCK_SIZE);
  return Math.ceil(nBlocks / 8);
}

export function resetInputBuffer(i32) {
  i32[INPUT.mousePositionFlag] = 0;
  i32[INPUT.mousePositionX] = 0;
  i32[INPUT.mousePositionY] = 0;
  i32[INPUT.mouseDeltaX] = 0;
  i32[INPUT.mouseDeltaY] = 0;
  i32[INPUT.mouseButtonState] = -1;
  i32[INPUT.mouseButton2State] = 0;
  i32[INPUT.keyEventFlag] = 0;
  i32[INPUT.keyCode] = 0;
  i32[INPUT.keyState] = 0;
  i32[INPUT.keyModifiers] = 0;
  i32[INPUT.speedFlag] = 0;
  i32[INPUT.speed] = 0;
  i32[INPUT.ethernetInterruptFlag] = 0;
}

export function tryAcquireEmulLock(i32) {
  return Atomics.compareExchange(
    i32,
    INPUT.lock,
    LOCK.READY_FOR_EMUL_THREAD,
    LOCK.EMUL_THREAD_LOCK,
  ) === LOCK.READY_FOR_EMUL_THREAD
    ? 1
    : 0;
}

export function releaseEmulLock(i32) {
  resetInputBuffer(i32);
  Atomics.store(i32, INPUT.lock, LOCK.READY_FOR_UI_THREAD);
}

export function tryAcquireUiLock(i32) {
  return (
    Atomics.compareExchange(
      i32,
      INPUT.lock,
      LOCK.READY_FOR_UI_THREAD,
      LOCK.UI_THREAD_LOCK,
    ) === LOCK.READY_FOR_UI_THREAD
  );
}

export function releaseUiLock(i32) {
  Atomics.store(i32, INPUT.lock, LOCK.READY_FOR_EMUL_THREAD);
  Atomics.notify(i32, INPUT.lock);
}
