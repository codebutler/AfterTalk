// snow-worker.mjs
// Dedicated Web Worker hosting the patched Snow WASM engine (Macintosh SE/30)
// with DaynaPORT SCSI/Link Ethernet bridged into the AfterTalk L2 learning switch.

import {
  INPUT,
  DISK_BLOCK_SIZE,
  tryAcquireEmulLock,
  releaseEmulLock,
} from './basilisk-protocol.mjs';
import { createEtherRingReader } from './basilisk-ether-ring.mjs';
import { loadProgram } from './verified-program.mjs';

let control;
let frame;
let dirtyBits;
let disks = [];
let lastDiskAct = 0;
let audioPort = null;
let etherRead = null;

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
  engineUrl,
  romBytes,
  extraRoms = [],
  pramBytes = null,
  pramSAB = null,
  diskSAB,
  dirtyBitmapSAB,
  framebufferSAB,
  controlSAB,
  etherSAB,
  audioPort: ap,
  gestaltId = 9,
  ramsize = 8 * 1024 * 1024,
  ethernetScsiId = 3,
  extraDisks = [],
  floppies = [],
  etherSeedValue,
}) {
  control = new Int32Array(controlSAB);
  frame = new Uint8Array(framebufferSAB);
  dirtyBits = dirtyBitmapSAB ? new Uint8Array(dirtyBitmapSAB) : null;
  const pramView = pramSAB ? new Uint8Array(pramSAB) : null;
  audioPort = ap ?? null;
  if (etherSAB) etherRead = createEtherRingReader(etherSAB).pop;

  disks = [{ name: '/disk0', bytes: new Uint8Array(diskSAB) }];
  const diskArgs = ['--disk', '/disk0'];
  for (const d of extraDisks) {
    disks.push({ name: d.name, bytes: new Uint8Array(d.bytes) });
    diskArgs.push('--disk', d.name);
  }
  const floppyArgs = [];
  for (const fl of floppies) {
    disks.push({ name: fl.name, bytes: new Uint8Array(fl.bytes) });
    floppyArgs.push('--floppy', fl.name);
  }

  Atomics.store(control, INPUT.running, 1);
  Atomics.store(control, INPUT.mouseButtonState, -1);
  Atomics.store(control, INPUT.frameRequest, 1);

  const rom = new Uint8Array(romBytes);
  const extraRomArgs = [];
  for (const er of extraRoms) {
    extraRomArgs.push('--extra-rom', er.name);
  }

  const cliArgs = [
    '--rom', '/rom',
    ...diskArgs,
    ...floppyArgs,
    ...extraRomArgs,
    '--gestalt-id', String(gestaltId),
    '--ram-size', String(ramsize),
  ];
  if (pramBytes || pramView) {
    cliArgs.push('--pram', '/pram.bin');
  }
  if (typeof ethernetScsiId === 'number' && ethernetScsiId >= 0) {
    cliArgs.push('--ethernet-scsi-id', String(ethernetScsiId));
  }

  // Suppress repetitive Macintosh SE/30 ROM NuBus slot probing bus-error floods
  // (500+ identical lines in ~25ms during boot) so worker->CDP console IPC stays quiet.
  const seenBusProbeWarnings = new Set();

  const module = {
    arguments: cliArgs,
    locateFile: (file) => new URL(file, engineUrl).href,
    // Snow's Rust env_logger writes INFO/WARN diagnostics to stderr; route them
    // to console.debug/warn instead of polluting DevTools with fake console.error.
    printErr: (text) => {
      const line = String(text ?? '');
      if (/^\[\d{4}-\d{2}-\d{2}T[\d:.]+Z\s+(?:INFO|DEBUG|TRACE)\s+/.test(line)) {
        console.debug(line);
      } else if (/^\[\d{4}-\d{2}-\d{2}T[\d:.]+Z\s+WARN\s+/.test(line)) {
        const busProbeMatch = line.match(/snow_core::mac::macii::bus\]\s+(.+)$/);
        if (busProbeMatch) {
          const key = busProbeMatch[1];
          if (seenBusProbeWarnings.has(key)) return;
          seenBusProbeWarnings.add(key);
          console.debug(line);
          return;
        }
        console.warn(line);
      } else {
        console.error(line);
      }
    },
    preRun: [
      () => {
        module.FS.createDataFile('/', 'rom', rom, true, false);
        for (const er of extraRoms) {
          module.FS.createDataFile('/', er.name, new Uint8Array(er.bytes), true, false);
        }
        if (pramBytes) {
          module.FS.createDataFile('/', 'pram.bin', new Uint8Array(pramBytes), true, true);
        } else if (pramView) {
          module.FS.createDataFile('/', 'pram.bin', new Uint8Array(256), true, true);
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
      if (Atomics.load(control, INPUT.paused) === 1) {
        Atomics.wait(control, INPUT.paused, 1);
      }
      return 1;
    },

    releaseInputLock: () => releaseEmulLock(control),

    checkForPeriodicTasks: () => {
      if (pramView && module.FS) {
        try {
          const data = module.FS.readFile('/pram.bin');
          if (data && data.byteLength <= pramView.byteLength) {
            pramView.set(data, 0);
          }
        } catch {}
      }
      if (Atomics.load(control, INPUT.stopFlag) === 1) {
        Atomics.store(control, INPUT.running, 0);
      }
    },

    sleep: (timeSeconds) => {
      const ms = Math.max(0, (timeSeconds || 0) * 1000);
      if (ms > 0) Atomics.wait(control, INPUT.running, 1, ms);
    },

    reportError: (msg) => {
      self.postMessage({ type: 'error', message: String(msg || 'Snow emulator error') });
    },

    updateEmulatorStats: () => {},

    consumeFrameRequest: () => Atomics.exchange(control, INPUT.frameRequest, 0) === 1,

    didOpenVideo: (w, h) => {
      Atomics.store(control, INPUT.screenW, w);
      Atomics.store(control, INPUT.screenH, h);
      self.postMessage({ type: 'video', w, h });
    },

    blit: (ptr, len) => {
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
      consumeCdromName: () => null,
      consumeFloppyName: () => null,
    },

    didOpenAudio: (freq, format, channels) => {
      audioPort?.postMessage({ type: 'open', freq, format, channels });
    },

    enqueueAudio: (ptr, len) => {
      if (!Atomics.load(control, INPUT.audioContextRunningFlag)) return 0;
      if (!audioPort || len <= 0) return 0;
      const bytes = module.HEAPU8.slice(ptr, ptr + len);
      audioPort.postMessage({ type: 'pcm', bytes }, [bytes.buffer]);
      return len;
    },

    // Return 0 so Snow's audio sink never blocks on audio drain while browser audio is muted.
    audioBufferSize: () => 0,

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
      if (!etherRead) return 0;
      const dest = module.HEAPU8.subarray(ptr, ptr + max);
      return etherRead(dest);
    },

    setClipboardText: (t) => {
      self.postMessage({ type: 'clip-out', text: t ?? '' });
    },
  };

  const emulator = await loadProgram(engineUrl);
  // emulator(module) runs Snow's blocking Emscripten loop; do not await.
  emulator(module).catch((err) => {
    // Tell the page, so the window shows an error instead of a frozen screen.
    self.postMessage({ type: 'error', message: `The emulator crashed: ${err?.message || err}` });
    throw err;
  });
}
