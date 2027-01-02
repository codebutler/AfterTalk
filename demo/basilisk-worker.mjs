// basilisk-worker.mjs
// Dedicated Web Worker hosting the patched Infinite Mac Basilisk II WASM engine
// with raw Ethernet TX/RX bridged to the AfterTalk virtual L2 learning switch.

import {
  INPUT,
  DISK_BLOCK_SIZE,
  tryAcquireEmulLock,
  releaseEmulLock,
} from './basilisk-protocol.mjs';
import { buildBasiliskPrefs } from './basilisk-prefs.mjs';
import { buildSheepShaverPrefs } from './sheepshaver-prefs.mjs';
import { createEtherRingReader } from './basilisk-ether-ring.mjs';
import { loadProgram } from './verified-program.mjs';

const CLIPBOARD_DECODER = new TextDecoder();
const ETHER_READ_BURST = 32;
const AUDIO_BUFFER_FULL = 1 << 20;

let control;
let frame;
let dirtyBits;
let pramView = null;
let disks = [];
let lastDiskAct = 0;
let audioPort = null;
let audioQueued = 0;
let etherRead = null;
let etherReadBudget = 0;
let clipboardView = null;

function readClipboardText() {
  if (!clipboardView) return '';
  const end = clipboardView.indexOf(0);
  if (end <= 0) return '';
  try {
    const parsed = JSON.parse(CLIPBOARD_DECODER.decode(clipboardView.slice(0, end)));
    return typeof parsed?.text === 'string' ? parsed.text : '';
  } catch {
    return '';
  }
}

function noteDiskActivity() {
  const now = Date.now();
  if (now - lastDiskAct < 120) return;
  lastDiskAct = now;
  self.postMessage({ type: 'disk-activity' });
}

function markDirty(start, count) {
  if (!dirtyBits) return;
  const end = start + count;
  const first = Math.floor(start / DISK_BLOCK_SIZE);
  const last = Math.floor((end - 1) / DISK_BLOCK_SIZE);
  for (let b = first; b <= last; b++) {
    dirtyBits[b >> 3] |= 1 << (b & 7);
  }
}

self.onmessage = (e) => {
  if (e.data?.type === 'init') {
    boot(e.data).catch((err) => {
      self.postMessage({ type: 'error', message: String(err?.message || err) });
    });
  }
};

async function boot({
  emulatorType = 'basiliskii',
  engineUrl,
  romBytes,
  diskSAB,
  dirtyBitmapSAB,
  framebufferSAB,
  controlSAB,
  etherSAB,
  clipboardSAB,
  pramBytes,
  pramSAB,
  audioPort: ap,
  ramsize,
  modelid,
  cpu,
  screenW,
  screenH,
  extraDisks,
  appletalk = true,
  etherSeedValue,
}) {
  control = new Int32Array(controlSAB);
  frame = new Uint8Array(framebufferSAB);
  dirtyBits = dirtyBitmapSAB ? new Uint8Array(dirtyBitmapSAB) : null;
  pramView = pramSAB ? new Uint8Array(pramSAB) : null;
  audioPort = ap ?? null;
  clipboardView = clipboardSAB ? new Uint8Array(clipboardSAB) : null;
  if (etherSAB) etherRead = createEtherRingReader(etherSAB).pop;

  disks = [{ name: '/disk0', bytes: new Uint8Array(diskSAB) }];
  const extraPaths = [];
  for (const d of extraDisks ?? []) {
    disks.push({ name: d.name, bytes: new Uint8Array(d.bytes) });
    extraPaths.push(d.name);
  }

  Atomics.store(control, INPUT.running, 1);
  Atomics.store(control, INPUT.mouseButtonState, -1);

  const rom = new Uint8Array(romBytes);
  const prefs =
    emulatorType === 'sheepshaver'
      ? buildSheepShaverPrefs({
          ramsize,
          screenW,
          screenH,
          nosound: false,
          nocdrom: true,
          appletalk,
          extraDisks: extraPaths,
        })
      : buildBasiliskPrefs({
          ramsize,
          modelid,
          cpu,
          screenW,
          screenH,
          nosound: false,
          nocdrom: true,
          appletalk,
          extraDisks: extraPaths,
        });

  const nvramFileName = emulatorType === 'sheepshaver' ? '.sheepshaver_nvram' : '.basilisk_ii_xpram';
  const nvramPath = `/home/web_user/${nvramFileName}`;
  const module = {
    arguments: ['--config', 'prefs'],
    locateFile: (file) => new URL(file, engineUrl).href,
    preRun: [
      () => {
        try { module.FS.mkdir('/Shared'); } catch {}
        try { module.FS.mkdir('/home'); } catch {}
        try { module.FS.mkdir('/home/web_user'); } catch {}
        module.FS.createDataFile('/', 'rom', rom, true, false);
        module.FS.createDataFile('/', 'prefs', new TextEncoder().encode(prefs), true, false);
        if (pramBytes && pramBytes.byteLength > 0) {
          const initPram = new Uint8Array(pramBytes);
          module.FS.createDataFile('/home/web_user', nvramFileName, initPram, true, true);
          if (pramView && initPram.byteLength <= pramView.byteLength) {
            pramView.set(initPram);
          }
        }
      },
    ],
    onExit: () => self.postMessage({ type: 'exit' }),
  };

  self.workerApi = {
    InputBufferAddresses: {
      globalLockAddr: INPUT.lock,
      mousePositionFlagAddr: INPUT.mousePositionFlag,
      mousePositionXAddr: INPUT.mousePositionX,
      mousePositionYAddr: INPUT.mousePositionY,
      mouseButtonStateAddr: INPUT.mouseButtonState,
      mouseButton2StateAddr: INPUT.mouseButton2State,
      mouseDeltaXAddr: INPUT.mouseDeltaX,
      mouseDeltaYAddr: INPUT.mouseDeltaY,
      keyEventFlagAddr: INPUT.keyEventFlag,
      keyCodeAddr: INPUT.keyCode,
      keyStateAddr: INPUT.keyState,
      keyModifiersAddr: INPUT.keyModifiers,
      stopFlagAddr: INPUT.stopFlag,
      ethernetInterruptFlagAddr: INPUT.ethernetInterruptFlag,
      audioContextRunningFlagAddr: INPUT.audioContextRunningFlag,
      speedFlagAddr: INPUT.speedFlag,
      speedAddr: INPUT.speed,
      useMouseDeltasFlagAddr: INPUT.useMouseDeltasFlag,
      useMouseDeltasAddr: INPUT.useMouseDeltas,
      pausedAddr: INPUT.paused,
    },

    getInputValue: (addr) => Atomics.load(control, addr),

    acquireInputLock: () => {
      const got = tryAcquireEmulLock(control);
      if (!got) return 0;
      etherReadBudget = ETHER_READ_BURST;
      if (Atomics.load(control, INPUT.paused) === 1) {
        Atomics.wait(control, INPUT.paused, 1);
      }
      return 1;
    },

    releaseInputLock: () => releaseEmulLock(control),

    idleWait: () => {
      try {
        if (Atomics.load(control, INPUT.stopFlag) === 1) {
          Atomics.store(control, INPUT.running, 0);
        }
        const r = Atomics.wait(control, INPUT.lock, 0, 14);
        return r === 'ok';
      } catch (err) {
        console.error('[basilisk-worker] idleWait error', err);
        return false;
      }
    },

    sleep: (timeSeconds) => {
      const ms = Math.max(0, (timeSeconds || 0) * 1000);
      Atomics.wait(control, INPUT.running, 1, ms);
    },

    didOpenVideo: (w, h) => {
      Atomics.store(control, INPUT.screenW, w);
      Atomics.store(control, INPUT.screenH, h);
      self.postMessage({ type: 'video', w, h });
    },

    blit: (ptr, len) => {
      if (pramView && module.FS) {
        try {
          const data = module.FS.readFile(nvramPath);
          if (data && data.byteLength <= pramView.byteLength) pramView.set(data);
        } catch {}
      }
      if (!len) {
        Atomics.store(control, INPUT.frameReady, 1);
        return;
      }
      frame.set(module.HEAPU8.subarray(ptr, ptr + len), 0);
      Atomics.store(control, INPUT.frameReady, 1);
    },

    disks: {
      open: (name) => disks.findIndex((d) => d.name === name),
      size: (id) => (disks[id] ? disks[id].bytes.length : -1),
      isMediaPresent: (id) => (disks[id] ? 1 : 0),
      isFixedDisk: () => 1,
      eject: () => {},
      close: () => {},
      read: (id, ptr, start, count) => {
        if (!disks[id] || !disks[id].bytes.length) return 0;
        const n = Math.min(count, disks[id].bytes.length - start);
        if (n <= 0) return 0;
        module.HEAPU8.set(disks[id].bytes.subarray(start, start + n), ptr);
        noteDiskActivity();
        return n;
      },
      write: (id, ptr, start, count) => {
        if (!disks[id]) return 0;
        const n = Math.min(count, disks[id].bytes.length - start);
        if (n <= 0) return 0;
        disks[id].bytes.set(module.HEAPU8.subarray(ptr, ptr + n), start);
        if (id === 0) markDirty(start, n);
        noteDiskActivity();
        return n;
      },
      consumeDiskImagePath: () => undefined,
      consumeDiskName: () => null,
    },

    didOpenAudio: (freq, format, channels) => {
      audioPort?.postMessage({ type: 'open', freq, format, channels });
    },

    enqueueAudio: (ptr, len) => {
      if (!Atomics.load(control, INPUT.audioContextRunningFlag)) return 0;
      if (!audioPort || len <= 0) return 0;
      const bytes = module.HEAPU8.slice(ptr, ptr + len);
      audioPort.postMessage({ type: 'pcm', bytes }, [bytes.buffer]);
      audioQueued += len;
      if (audioQueued > len * 8) audioQueued = len * 4;
      return len;
    },

    audioBufferSize: () => {
      if (!Atomics.load(control, INPUT.audioContextRunningFlag)) return AUDIO_BUFFER_FULL;
      return audioQueued;
    },

    etherSeed: () => {
      if (typeof etherSeedValue === 'number') return etherSeedValue >>> 0;
      const buf = new Uint32Array(1);
      crypto.getRandomValues(buf);
      return buf[0];
    },

    etherInit: (mac) => {
      self.postMessage({ type: 'ether-init', mac });
    },

    etherWrite: (_dest, ptr, len) => {
      if (len <= 0) return;
      const frameBytes = module.HEAPU8.slice(ptr, ptr + len);
      self.postMessage({ type: 'net-send', frame: frameBytes }, [frameBytes.buffer]);
    },

    etherRead: (ptr, max) => {
      if (!etherRead || etherReadBudget <= 0) return 0;
      etherReadBudget--;
      const dest = module.HEAPU8.subarray(ptr, ptr + max);
      return etherRead(dest);
    },

    getClipboardText: () => readClipboardText(),
    setClipboardText: (t) => {
      self.postMessage({ type: 'clip-out', text: t ?? '' });
    },
  };

  const emulator = await loadProgram(engineUrl);
  // emulator(module) runs the blocking Emscripten main loop; do not await.
  emulator(module).catch((err) => {
    // Tell the page, so the window shows an error instead of a frozen screen.
    self.postMessage({ type: 'error', message: `The emulator crashed: ${err?.message || err}` });
    throw err;
  });
}
