// basilisk-host.mjs
// Main-thread host for a Basilisk II Classic Mac emulator window targeting a
// standard HTML <canvas>, bridging raw Ethernet frames into L2EthernetSwitch.

import {
  INPUT,
  CONTROL_I32_LEN,
  framebufferByteLength,
  dirtyBitmapByteLength,
  tryAcquireUiLock,
  releaseUiLock,
} from './basilisk-protocol.mjs';
import { ETHER_RING_BYTES, createEtherRingWriter } from './basilisk-ether-ring.mjs';
import { toMacKeyCode } from './basilisk-keymap.mjs';
import { createGuestKeys, isPageControlFocused } from './guest-keys.mjs';

const CLIPBOARD_BUFFER_SIZE = 10240;

function writeClipboardBuffer(sab, text) {
  const view = new Uint8Array(sab);
  const encoded = new TextEncoder().encode(JSON.stringify(text ? { text } : {}));
  if (encoded.length + 1 > CLIPBOARD_BUFFER_SIZE) {
    view[0] = 0x7b; view[1] = 0x7d; view[2] = 0;
    return;
  }
  view.set(encoded, 0);
  view[encoded.length] = 0;
}

function createSimpleAudioBridge() {
  const channel = new MessageChannel();
  let ctx = null;
  let sampleRate = 22050;
  let sampleBits = 16;
  let channels = 1;
  let nextTime = 0;
  let closed = false;

  channel.port2.onmessage = (ev) => {
    if (closed || !ev.data) return;
    if (ev.data.type === 'open') {
      if (ev.data.freq) sampleRate = ev.data.freq;
      if (ev.data.format === 8 || ev.data.format === 16) sampleBits = ev.data.format;
      if (ev.data.channels >= 1) channels = ev.data.channels | 0;
      return;
    }
    if (ev.data.type !== 'pcm' || !(ev.data.bytes instanceof Uint8Array) || !ev.data.bytes.length) return;
    try {
      if (!ctx) {
        const AudioCtx = window.AudioContext || window.webkitAudioContext;
        if (!AudioCtx) return;
        ctx = new AudioCtx();
      }
      if (ctx.state === 'suspended') {
        ctx.resume().catch(() => {});
      }
      const bytes = ev.data.bytes;
      let frames = 0;
      let audioBuf;
      if (sampleBits === 16) {
        frames = Math.floor(bytes.length / (2 * channels));
        if (frames <= 0) return;
        audioBuf = ctx.createBuffer(channels, frames, sampleRate);
        const dv = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
        for (let ch = 0; ch < channels; ch++) {
          const out = audioBuf.getChannelData(ch);
          for (let i = 0; i < frames; i++) {
            out[i] = dv.getInt16((i * channels + ch) * 2, true) / 32768;
          }
        }
      } else {
        frames = bytes.length;
        audioBuf = ctx.createBuffer(1, frames, sampleRate);
        const out = audioBuf.getChannelData(0);
        for (let i = 0; i < frames; i++) out[i] = (bytes[i] - 128) / 128;
      }
      const src = ctx.createBufferSource();
      src.buffer = audioBuf;
      src.connect(ctx.destination);
      const now = ctx.currentTime;
      if (nextTime < now + 0.01) nextTime = now + 0.02;
      src.start(nextTime);
      nextTime += audioBuf.duration;
    } catch {
      // Ignore Web Audio autoplay blocks until user gesture.
    }
  };

  return {
    port: channel.port1,
    unlock() {
      if (!ctx) {
        const AudioCtx = window.AudioContext || window.webkitAudioContext;
        if (AudioCtx) ctx = new AudioCtx();
      }
      ctx?.resume?.().catch(() => {});
    },
    stop() {
      closed = true;
      try { channel.port1.close(); } catch {}
      try { channel.port2.close(); } catch {}
      try { ctx?.close?.(); } catch {}
    },
  };
}

/**
 * Starts a Basilisk II Classic Mac instance rendering onto `canvas` and wired
 * into raw Ethernet callbacks (`onNetSend` / `receiveEthernet`).
 */
export async function startBasiliskMachine({
  emulatorType = 'basiliskii',
  engineUrl,
  canvas,
  romBytes,
  diskBytes,
  pramBytes = null,
  extraDisks = [],
  ramsize = 16 * 1024 * 1024,
  modelid = null,
  cpu = null,
  screenW: prefW = 640,
  screenH: prefH = 480,
  maxW = 1024,
  maxH = 768,
  appletalk = true,
  etherSeedValue,
  onVideoOpen,
  onDiskActivity,
  onEtherInit,
  onNetSend,
  onError,
  onExit,
  isFocused = () => document.activeElement === canvas,
}) {
  if (typeof SharedArrayBuffer === 'undefined') {
    throw new Error('SharedArrayBuffer is unavailable (page must be cross-origin isolated via COOP/COEP).');
  }

  const ctx2d = canvas.getContext('2d', { alpha: false });
  const controlSAB = new SharedArrayBuffer(CONTROL_I32_LEN * 4);
  const framebufferSAB = new SharedArrayBuffer(framebufferByteLength(maxW, maxH));
  const control = new Int32Array(controlSAB);
  const frame = new Uint8ClampedArray(framebufferSAB);

  const diskSAB = new SharedArrayBuffer(diskBytes.byteLength);
  new Uint8Array(diskSAB).set(diskBytes);
  const dirtyBitmapSAB = new SharedArrayBuffer(dirtyBitmapByteLength(diskBytes.byteLength));

  const etherSAB = new SharedArrayBuffer(ETHER_RING_BYTES);
  const etherWriter = createEtherRingWriter(etherSAB);
  let etherIrqPending = false;
  let guestHasSentFrame = false;

  const clipboardSAB = new SharedArrayBuffer(CLIPBOARD_BUFFER_SIZE);
  writeClipboardBuffer(clipboardSAB, '');
  const pramSAB = new SharedArrayBuffer(emulatorType === 'sheepshaver' ? 8192 : 256);
  // Before the emulator starts too, since closing its window saves what is in here.
  if (pramBytes && pramBytes.byteLength <= pramSAB.byteLength) new Uint8Array(pramSAB).set(pramBytes);

  const audio = createSimpleAudioBridge();
  const pixelBuf = new Uint8ClampedArray(framebufferByteLength(maxW, maxH));

  const worker = new Worker(new URL('./basilisk-worker.mjs', import.meta.url), {
    type: 'module',
  });

  let screenW = 0;
  let screenH = 0;
  let raf = 0;
  let alive = true;
  let paused = false;
  let etherMac = null;
  let blitCount = 0;

  worker.onmessage = (e) => {
    const m = e.data;
    if (!m) return;
    if (m.type === 'video') {
      screenW = m.w;
      screenH = m.h;
      canvas.width = m.w;
      canvas.height = m.h;
      onVideoOpen?.(m.w, m.h);
    } else if (m.type === 'exit') {
      alive = false;
      onExit?.();
    } else if (m.type === 'error') {
      onError?.(new Error(m.message || 'Basilisk II worker error'));
    } else if (m.type === 'disk-activity') {
      onDiskActivity?.();
    } else if (m.type === 'net-send') {
      guestHasSentFrame = true;
      onNetSend?.(m.frame);
    } else if (m.type === 'ether-init') {
      etherMac = m.mac;
      onEtherInit?.(m.mac);
    } else if (m.type === 'clip-out' && m.text) {
      navigator.clipboard?.writeText(m.text).catch(() => {});
    }
  };

  worker.onerror = (ev) => {
    onError?.(new Error(ev.message || 'Basilisk II worker failed'));
  };

  const romCopy = romBytes.buffer.slice(romBytes.byteOffset, romBytes.byteOffset + romBytes.byteLength);
  const pramCopy = pramBytes
    ? pramBytes.buffer.slice(pramBytes.byteOffset, pramBytes.byteOffset + pramBytes.byteLength)
    : null;
  const extraPayload = extraDisks.map((d) => ({
    name: d.name,
    bytes: d.bytes.buffer.slice(d.bytes.byteOffset, d.bytes.byteOffset + d.bytes.byteLength),
  }));

  worker.postMessage(
    {
      type: 'init',
      emulatorType,
      engineUrl: new URL(engineUrl, document.baseURI).href,
      romBytes: romCopy,
      diskSAB,
      dirtyBitmapSAB,
      framebufferSAB,
      controlSAB,
      etherSAB,
      clipboardSAB,
      pramBytes: pramCopy,
      pramSAB,
      audioPort: audio.port,
      ramsize,
      modelid,
      cpu,
      screenW: prefW,
      screenH: prefH,
      extraDisks: extraPayload,
      appletalk,
      etherSeedValue,
    },
    [romCopy, ...(pramCopy ? [pramCopy] : []), audio.port, ...extraPayload.map((d) => d.bytes)],
  );

  // Coalesced input + Ethernet IRQ scheduler (Infinite Mac cyclical lock protocol).
  const inputQueue = [];
  let inputFlushTimer = 0;
  let lastSentX = -1;
  let lastSentY = -1;

  const raiseEtherIrq = () => {
    if (!alive) return;
    if (!tryAcquireUiLock(control)) {
      etherIrqPending = true;
      return;
    }
    try {
      Atomics.store(control, INPUT.ethernetInterruptFlag, 1);
      etherIrqPending = false;
    } finally {
      releaseUiLock(control);
    }
  };

  const flushInput = () => {
    inputFlushTimer = 0;
    if (!alive || !inputQueue.length || paused) return;
    if (!tryAcquireUiLock(control)) {
      inputFlushTimer = setTimeout(flushInput, 4);
      return;
    }
    try {
      let hasPos = false;
      let x = 0;
      let y = 0;
      let button = -1;
      let hasKey = false;
      let keyCode = 0;
      let keyState = 0;
      let i = 0;
      for (; i < inputQueue.length; i++) {
        const ev = inputQueue[i];
        if (ev.type === 'mousemove') {
          hasPos = true;
          x = ev.x;
          y = ev.y;
        } else if (ev.type === 'mousedown' || ev.type === 'mouseup') {
          // BasiliskII.wasm reads mouseButtonState before mousePositionFlag in
          // the same tick; flush any position change on its own tick first so
          // a click at a new coordinate never triggers mousedown at the old one.
          if (hasPos && (x !== lastSentX || y !== lastSentY)) break;
          if (button !== -1) break;
          button = ev.type === 'mousedown' ? 1 : 0;
        } else if (ev.type === 'keydown' || ev.type === 'keyup') {
          if (hasKey) break;
          hasKey = true;
          keyCode = ev.mkc;
          keyState = ev.type === 'keydown' ? 1 : 0;
        }
      }
      inputQueue.splice(0, i);
      if (hasPos) {
        Atomics.store(control, INPUT.mousePositionX, x);
        Atomics.store(control, INPUT.mousePositionY, y);
        Atomics.store(control, INPUT.mousePositionFlag, 1);
        lastSentX = x;
        lastSentY = y;
      }
      Atomics.store(control, INPUT.mouseButtonState, button);
      if (hasKey) {
        Atomics.store(control, INPUT.keyCode, keyCode);
        Atomics.store(control, INPUT.keyState, keyState);
        Atomics.store(control, INPUT.keyEventFlag, 1);
      }
      if (etherIrqPending) {
        Atomics.store(control, INPUT.ethernetInterruptFlag, 1);
        etherIrqPending = false;
      }
    } finally {
      releaseUiLock(control);
    }
    if (inputQueue.length) inputFlushTimer = setTimeout(flushInput, 4);
  };

  const enqueueInput = (ev) => {
    inputQueue.push(ev);
    if (!inputFlushTimer) inputFlushTimer = setTimeout(flushInput, 0);
  };

  const macXY = (clientX, clientY) => {
    const r = canvas.getBoundingClientRect();
    const w = screenW || prefW;
    const h = screenH || prefH;
    const mx = Math.max(0, Math.min(w - 1, Math.round(((clientX - r.left) / Math.max(1, r.width)) * w)));
    const my = Math.max(0, Math.min(h - 1, Math.round(((clientY - r.top) / Math.max(1, r.height)) * h)));
    return [mx, my];
  };

  const onPointerMove = (e) => {
    if (paused) return;
    const [x, y] = macXY(e.clientX, e.clientY);
    enqueueInput({ type: 'mousemove', x, y });
  };

  const onPointerDown = (e) => {
    if (e.button !== 0 || paused) return;
    canvas.focus({ preventScroll: true });
    audio.unlock();
    Atomics.store(control, INPUT.audioContextRunningFlag, 1);
    canvas.setPointerCapture?.(e.pointerId);
    const [x, y] = macXY(e.clientX, e.clientY);
    enqueueInput({ type: 'mousemove', x, y });
    enqueueInput({ type: 'mousedown' });
  };

  const onPointerUp = (e) => {
    if (e.button !== 0 || paused) return;
    const [x, y] = macXY(e.clientX, e.clientY);
    enqueueInput({ type: 'mousemove', x, y });
    enqueueInput({ type: 'mouseup' });
  };

  const onContextMenu = (e) => e.preventDefault();

  const keys = createGuestKeys(enqueueInput);
  const releaseHeldKeys = () => keys.releaseAll();

  const onKeyDown = (e) => {
    if (paused || !isFocused() || isPageControlFocused(canvas)) return;
    if (keys.keydown(e)) e.preventDefault();
  };

  const onKeyUp = (e) => {
    if (keys.keyup(e) && isFocused()) e.preventDefault();
  };

  canvas.addEventListener('pointermove', onPointerMove);
  canvas.addEventListener('pointerdown', onPointerDown);
  canvas.addEventListener('pointerup', onPointerUp);
  canvas.addEventListener('pointercancel', onPointerUp);
  canvas.addEventListener('contextmenu', onContextMenu);
  window.addEventListener('keydown', onKeyDown);
  // In the capture phase, because the Terminal keeps its key events from reaching the window after it.
  window.addEventListener('keyup', onKeyUp, true);
  window.addEventListener('blur', releaseHeldKeys);

  const tick = () => {
    if (!alive) return;
    if (etherIrqPending) raiseEtherIrq();
    if (!paused && screenW > 0 && screenH > 0) {
      if (Atomics.exchange(control, INPUT.frameReady, 0)) {
        const pixelCount = screenW * screenH * 4;
        pixelBuf.set(frame.subarray(0, pixelCount));
        const img = new ImageData(pixelBuf.subarray(0, pixelCount), screenW, screenH);
        ctx2d.putImageData(img, 0, 0);
        blitCount++;
      }
    }
    raf = requestAnimationFrame(tick);
  };
  raf = requestAnimationFrame(tick);

  return {
    receiveEthernet(frameBytes) {
      // A Mac's network card hears nothing until its driver opens. An Ethernet interrupt during
      // early startup can make Basilisk II write through a bad pointer and crash, so drop frames
      // until the Mac sends its first one: an AARP probe (Inside AppleTalk, 2nd Ed., Ch. 2).
      if (!alive || !guestHasSentFrame) return;
      if (!etherWriter.push(frameBytes)) return;
      raiseEtherIrq();
    },
    getEthernetMac() {
      return etherMac;
    },
    getStats() {
      return {
        alive,
        paused,
        screenW,
        screenH,
        blitCount,
        etherMac,
      };
    },
    getDiskBytes() {
      return new Uint8Array(diskSAB).slice();
    },
    getPramBytes() {
      return new Uint8Array(pramSAB).slice();
    },
    sendMouseMove(x, y) {
      enqueueInput({ type: 'mousemove', x, y });
    },
    sendMouseButton(down, x, y) {
      if (typeof x === 'number' && typeof y === 'number') {
        enqueueInput({ type: 'mousemove', x, y });
      }
      enqueueInput({ type: down ? 'mousedown' : 'mouseup' });
    },
    sendKey(code, down) {
      const mkc = toMacKeyCode(code);
      if (mkc !== null) enqueueInput({ type: down ? 'keydown' : 'keyup', mkc });
    },
    pause() {
      paused = true;
      Atomics.store(control, INPUT.paused, 1);
    },
    resume() {
      paused = false;
      Atomics.store(control, INPUT.paused, 0);
      Atomics.notify(control, INPUT.paused);
    },
    async destroy() {
      alive = false;
      cancelAnimationFrame(raf);
      if (inputFlushTimer) clearTimeout(inputFlushTimer);
      canvas.removeEventListener('pointermove', onPointerMove);
      canvas.removeEventListener('pointerdown', onPointerDown);
      canvas.removeEventListener('pointerup', onPointerUp);
      canvas.removeEventListener('pointercancel', onPointerUp);
      canvas.removeEventListener('contextmenu', onContextMenu);
      window.removeEventListener('keydown', onKeyDown);
      window.removeEventListener('keyup', onKeyUp, true);
      window.removeEventListener('blur', releaseHeldKeys);
      Atomics.store(control, INPUT.stopFlag, 1);
      Atomics.store(control, INPUT.paused, 0);
      Atomics.notify(control, INPUT.paused);
      Atomics.notify(control, INPUT.lock);
      Atomics.store(control, INPUT.running, 0);
      Atomics.notify(control, INPUT.running);
      audio.stop();
      worker.terminate();
    },
  };
}
