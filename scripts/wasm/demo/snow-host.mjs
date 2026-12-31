// snow-host.mjs
// Main-thread host for a Snow Classic Mac emulator window (e.g., Macintosh SE/30
// running System 6.0.8 with DaynaPORT SCSI/Link Ethernet bridged into L2EthernetSwitch).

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

/**
 * Readdresses an EtherTalk Phase 2 zone multicast to the cable-wide AppleTalk broadcast
 * address (`09:00:07:ff:ff:ff`); any other frame is returned unchanged.
 *
 * Works around a Snow bug. AfterTalk's router sends NBP `LkUp`s to the zone multicast
 * `09:00:07:00:00:00`..`:fc` (Inside AppleTalk, 2nd Ed., Ch. 3 p. 3-10, Fig. 3-4). The guest's
 * DaynaPORT driver v1.2.2 (System file `DRVR` 62 `.ENET0`, code at 0x1662) subscribes with one
 * SCSI command 0x0D carrying every group, 6 bytes each: `09:00:07:ff:ff:ff`, then the zone's.
 * Snow joins only the first, so lookups never reached the guest and it was missing from
 * AfterTalk's Network Map. Remove this once Snow honors the whole list.
 *
 * This widens only the link-level address. The NBP tuple still names its zone, and nodes
 * must already ignore lookups for other zones (Ch. 8 p. 8-10, "Zone multicasting").
 *
 * @param {Uint8Array} frame Raw Ethernet frame (never modified)
 * @returns {Uint8Array}
 */
export function widenZoneMulticast(frame) {
  // Only the last byte varies: the zone-name checksum modulo 253 (0x00..0xfc).
  const isZoneMulticast =
    frame.byteLength >= 14
    && frame[0] === 0x09 && frame[1] === 0x00 && frame[2] === 0x07
    && frame[3] === 0x00 && frame[4] === 0x00 && frame[5] <= 0xfc;
  if (!isZoneMulticast) return frame;
  const widened = frame.slice();
  widened.fill(0xff, 3, 6);
  return widened;
}

function createSnowAudioBridge() {
  const channel = new MessageChannel();
  let ctx = null;
  let sampleRate = 22255;
  let sampleBits = 32;
  let channels = 1;
  let nextTime = 0;
  let closed = false;

  channel.port2.onmessage = (ev) => {
    if (closed || !ev.data) return;
    if (ev.data.type === 'open') {
      if (ev.data.freq) sampleRate = ev.data.freq;
      if (ev.data.format === 8 || ev.data.format === 16 || ev.data.format === 32) {
        sampleBits = ev.data.format;
      }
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
      let audioBuf;
      if (sampleBits === 32) {
        const frames = Math.floor(bytes.length / (4 * channels));
        if (frames <= 0) return;
        audioBuf = ctx.createBuffer(channels, frames, sampleRate);
        const dv = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
        for (let ch = 0; ch < channels; ch++) {
          const out = audioBuf.getChannelData(ch);
          for (let i = 0; i < frames; i++) {
            out[i] = dv.getFloat32((i * channels + ch) * 4, true);
          }
        }
      } else if (sampleBits === 16) {
        const frames = Math.floor(bytes.length / (2 * channels));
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
        const frames = bytes.length;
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
 * Starts a Snow Classic Mac instance rendering onto `canvas` and wired
 * into raw DaynaPORT SCSI/Link Ethernet callbacks (`onNetSend` / `receiveEthernet`).
 */
export async function startSnowMachine({
  engineUrl,
  canvas,
  romBytes,
  extraRoms = [],
  pramBytes = null,
  diskBytes,
  extraDisks = [],
  floppies = [],
  gestaltId = 9,
  ramsize = 8 * 1024 * 1024,
  ethernetScsiId = 3,
  screenW: prefW = 512,
  screenH: prefH = 342,
  maxW = 1024,
  maxH = 768,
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
  const pramSAB = new SharedArrayBuffer(256);
  if (pramBytes && pramBytes.byteLength <= 256) {
    new Uint8Array(pramSAB).set(pramBytes);
  }

  const audio = createSnowAudioBridge();
  const pixelBuf = new Uint8ClampedArray(framebufferByteLength(maxW, maxH));

  const worker = new Worker(new URL('./snow-worker.mjs', import.meta.url), {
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
      onError?.(new Error(m.message || 'Snow worker error'));
    } else if (m.type === 'disk-activity') {
      onDiskActivity?.();
    } else if (m.type === 'net-send') {
      onNetSend?.(m.frame);
    } else if (m.type === 'ether-init') {
      etherMac = m.mac;
      onEtherInit?.(m.mac);
    } else if (m.type === 'clip-out' && m.text) {
      navigator.clipboard?.writeText(m.text).catch(() => {});
    }
  };

  worker.onerror = (ev) => {
    onError?.(new Error(ev.message || 'Snow worker failed'));
  };

  const romCopy = romBytes.buffer.slice(romBytes.byteOffset, romBytes.byteOffset + romBytes.byteLength);
  const pramCopy = pramBytes
    ? pramBytes.buffer.slice(pramBytes.byteOffset, pramBytes.byteOffset + pramBytes.byteLength)
    : null;
  const extraRomPayload = extraRoms.map((r) => ({
    name: r.name,
    bytes: r.bytes.buffer.slice(r.bytes.byteOffset, r.bytes.byteOffset + r.bytes.byteLength),
  }));
  const extraDiskPayload = extraDisks.map((d) => ({
    name: d.name,
    bytes: d.bytes.buffer.slice(d.bytes.byteOffset, d.bytes.byteOffset + d.bytes.byteLength),
  }));
  const floppyPayload = floppies.map((f) => ({
    name: f.name,
    bytes: f.bytes.buffer.slice(f.bytes.byteOffset, f.bytes.byteOffset + f.bytes.byteLength),
  }));

  worker.postMessage(
    {
      type: 'init',
      engineUrl: new URL(engineUrl, document.baseURI).href,
      romBytes: romCopy,
      extraRoms: extraRomPayload,
      pramBytes: pramCopy,
      pramSAB,
      diskSAB,
      dirtyBitmapSAB,
      framebufferSAB,
      controlSAB,
      etherSAB,
      audioPort: audio.port,
      gestaltId,
      ramsize,
      ethernetScsiId,
      extraDisks: extraDiskPayload,
      floppies: floppyPayload,
      etherSeedValue,
    },
    [
      romCopy,
      ...(pramCopy ? [pramCopy] : []),
      audio.port,
      ...extraRomPayload.map((r) => r.bytes),
      ...extraDiskPayload.map((d) => d.bytes),
      ...floppyPayload.map((f) => f.bytes),
    ],
  );

  // Coalesced input queue using Infinite Mac cyclical lock protocol.
  const inputQueue = [];
  let inputFlushTimer = 0;
  let lastSentX = -1;
  let lastSentY = -1;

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

  // Keys that the Mac believes are down. Their key-up can go to another window or be lost altogether.
  const heldKeys = new Set();
  const releaseHeldKeys = () => {
    for (const mkc of heldKeys) enqueueInput({ type: 'keyup', mkc });
    heldKeys.clear();
  };

  const onKeyDown = (e) => {
    if (paused || !isFocused()) return;
    const mkc = toMacKeyCode(e.code);
    if (mkc === null) return;
    e.preventDefault();
    heldKeys.add(mkc);
    enqueueInput({ type: 'keydown', mkc });
  };

  const onKeyUp = (e) => {
    const mkc = toMacKeyCode(e.code);
    if (mkc === null || !heldKeys.delete(mkc)) return;
    if (isFocused()) e.preventDefault();
    enqueueInput({ type: 'keyup', mkc });
  };

  canvas.addEventListener('pointermove', onPointerMove);
  canvas.addEventListener('pointerdown', onPointerDown);
  canvas.addEventListener('pointerup', onPointerUp);
  canvas.addEventListener('pointercancel', onPointerUp);
  canvas.addEventListener('contextmenu', onContextMenu);
  window.addEventListener('keydown', onKeyDown);
  window.addEventListener('keyup', onKeyUp);
  window.addEventListener('blur', releaseHeldKeys);

  const tick = () => {
    if (!alive) return;
    if (!paused) {
      // Request the next frame from Snow's ChannelRenderer
      Atomics.store(control, INPUT.frameRequest, 1);
      if (screenW > 0 && screenH > 0 && Atomics.exchange(control, INPUT.frameReady, 0)) {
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
      if (!alive) return;
      etherWriter.push(widenZoneMulticast(frameBytes));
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
      window.removeEventListener('keyup', onKeyUp);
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
