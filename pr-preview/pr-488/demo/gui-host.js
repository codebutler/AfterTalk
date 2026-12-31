// main.js
// Thin browser host driving the compiled Swift + C++ Dear ImGui + Mac OS 9 Platinum
// `AfterTalkGUI.wasm` module via WebGL2, Web Audio API, DOM input, clipboard, localStorage,
// and file drag-and-drop. Zero HTML/CSS UI faking — 100% real ImDrawData rendering!

import { createWasiShim } from './wasi-shim.js';
import { WebGL2ImGuiRenderer } from './webgl-imgui.js';

const encoder = new TextEncoder();
const decoder = new TextDecoder();

// Exact Dear ImGui v1.93.1 ImGuiKey enum values (`imgui.h`)
const KEY_MAP = {
  Tab: 512,
  ArrowLeft: 513,
  ArrowRight: 514,
  ArrowUp: 515,
  ArrowDown: 516,
  PageUp: 517,
  PageDown: 518,
  Home: 519,
  End: 520,
  Insert: 521,
  Delete: 522,
  Backspace: 523,
  Space: 524,
  Enter: 525,
  Escape: 526,
  ControlLeft: 527,
  ShiftLeft: 528,
  AltLeft: 529,
  MetaLeft: 530,
  ControlRight: 531,
  ShiftRight: 532,
  AltRight: 533,
  MetaRight: 534,
  ContextMenu: 535,
  Digit0: 536, Digit1: 537, Digit2: 538, Digit3: 539, Digit4: 540,
  Digit5: 541, Digit6: 542, Digit7: 543, Digit8: 544, Digit9: 545,
  KeyA: 546, KeyB: 547, KeyC: 548, KeyD: 549, KeyE: 550, KeyF: 551, KeyG: 552,
  KeyH: 553, KeyI: 554, KeyJ: 555, KeyK: 556, KeyL: 557, KeyM: 558, KeyN: 559,
  KeyO: 560, KeyP: 561, KeyQ: 562, KeyR: 563, KeyS: 564, KeyT: 565, KeyU: 566,
  KeyV: 567, KeyW: 568, KeyX: 569, KeyY: 570, KeyZ: 571,
  F1: 572, F2: 573, F3: 574, F4: 575, F5: 576, F6: 577,
  F7: 578, F8: 579, F9: 580, F10: 581, F11: 582, F12: 583,
  Quote: 596,
  Comma: 597,
  Minus: 598,
  Period: 599,
  Slash: 600,
  Semicolon: 601,
  Equal: 602,
  BracketLeft: 603,
  Backslash: 604,
  BracketRight: 605,
  Backquote: 606,
  NumpadEnter: 627,
};

const CURSOR_CSS = [
  'default',      // ImGuiMouseCursor_Arrow = 0
  'text',         // ImGuiMouseCursor_TextInput = 1
  'move',         // ImGuiMouseCursor_ResizeAll = 2
  'ns-resize',    // ImGuiMouseCursor_ResizeNS = 3
  'ew-resize',    // ImGuiMouseCursor_ResizeEW = 4
  'nesw-resize',  // ImGuiMouseCursor_ResizeNESW = 5
  'nwse-resize',  // ImGuiMouseCursor_ResizeNWSE = 6
  'pointer',      // ImGuiMouseCursor_Hand = 7
  'not-allowed',  // ImGuiMouseCursor_NotAllowed = 8
];

// MARK: - Web Audio API Classic Mac 'snd ' PCM Player

class BrowserAudioPlayer {
  constructor() {
    this.ctx = null;
    this.activeSource = null;
  }

  _ensureContext() {
    if (!this.ctx) {
      const AudioCtx = window.AudioContext || window.webkitAudioContext;
      if (AudioCtx) this.ctx = new AudioCtx();
    }
    if (this.ctx && this.ctx.state === 'suspended') {
      this.ctx.resume().catch(() => {});
    }
    return this.ctx;
  }

  playPCM(bytes, sampleRate, channels, bitsPerSample) {
    this.stop();
    const ctx = this._ensureContext();
    if (!ctx || bytes.length === 0) return;

    const bytesPerSample = Math.max(1, bitsPerSample >> 3);
    const frameCount = Math.floor(bytes.length / (bytesPerSample * channels));
    if (frameCount <= 0) return;

    const audioBuf = ctx.createBuffer(channels, frameCount, Math.max(4000, Math.min(96000, sampleRate)));
    const dv = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);

    for (let ch = 0; ch < channels; ch++) {
      const out = audioBuf.getChannelData(ch);
      for (let i = 0; i < frameCount; i++) {
        const idx = (i * channels + ch) * bytesPerSample;
        if (bitsPerSample === 8) {
          out[i] = (bytes[idx] - 128) / 128.0;
        } else {
          out[i] = dv.getInt16(idx, true) / 32768.0;
        }
      }
    }

    const src = ctx.createBufferSource();
    src.buffer = audioBuf;
    src.connect(ctx.destination);
    src.start();
    this.activeSource = src;
  }

  stop() {
    if (this.activeSource) {
      try { this.activeSource.stop(); } catch (_) {}
      try { this.activeSource.disconnect(); } catch (_) {}
      this.activeSource = null;
    }
  }
}

// MARK: - Parallel PNG Icon & Font Asset Loader

async function decodeIconToRGBA(url) {
  const res = await fetch(url);
  if (!res.ok) throw new Error(`HTTP ${res.status} for ${url}`);
  const blob = await res.blob();
  const bmp = await createImageBitmap(blob);
  const w = bmp.width;
  const h = bmp.height;

  let ctx;
  if (typeof OffscreenCanvas !== 'undefined') {
    const oc = new OffscreenCanvas(w, h);
    ctx = oc.getContext('2d');
  } else {
    const c = document.createElement('canvas');
    c.width = w;
    c.height = h;
    ctx = c.getContext('2d');
  }
  ctx.clearRect(0, 0, w, h);
  ctx.drawImage(bmp, 0, 0);
  bmp.close?.();
  const imgData = ctx.getImageData(0, 0, w, h);
  return { width: w, height: h, rgba: new Uint8Array(imgData.data.buffer) };
}

async function fetchAssets(setStatus, assetBase = '.') {
  setStatus('Loading Charcoal & Geneva fonts and Classic Mac icons...');
  const [charcoalRes, genevaRes, manifestRes] = await Promise.all([
    fetch(`${assetBase}/assets/Fonts/Charcoal.ttf`),
    fetch(`${assetBase}/assets/Fonts/Geneva.ttf`),
    fetch(`${assetBase}/assets/icons-manifest.json`),
  ]);
  if (!charcoalRes.ok || !genevaRes.ok || !manifestRes.ok) {
    throw new Error('Failed to load bundled AfterTalk font or icon assets.');
  }

  const [charcoalBytes, genevaBytes, iconNames] = await Promise.all([
    charcoalRes.arrayBuffer().then((b) => new Uint8Array(b)),
    genevaRes.arrayBuffer().then((b) => new Uint8Array(b)),
    manifestRes.json(),
  ]);

  const decodedIcons = await Promise.all(
    iconNames.map(async (name) => {
      const decoded = await decodeIconToRGBA(`${assetBase}/assets/Icons/${name}.png`);
      return { name, ...decoded };
    })
  );

  return {
    fonts: [
      { path: 'Fonts/Charcoal.ttf', bytes: charcoalBytes },
      { path: 'Fonts/Geneva.ttf', bytes: genevaBytes },
    ],
    icons: decodedIcons,
  };
}

// MARK: - Boot & Main Loop

async function boot() {
  const canvas = document.getElementById('aftertalk-canvas');
  const overlay = document.getElementById('loading-overlay');
  const statusEl = document.getElementById('loading-status');
  const dropHint = document.getElementById('drop-overlay');
  const setStatus = (msg) => { if (statusEl) statusEl.textContent = msg; };

  const renderer = new WebGL2ImGuiRenderer(canvas);
  const audioPlayer = new BrowserAudioPlayer();
  const wasi = createWasiShim();

  let exports = null;
  // Declared before `wasi_gui_init` runs, because Swift can call `wakeRenderer` during startup.
  let rafId = 0;
  let inTick = false;
  let memory = null;

  function readUTF8(ptr, len) {
    if (!ptr || len <= 0) return '';
    return decoder.decode(new Uint8Array(memory.buffer, ptr, len));
  }

  function withWasmBytes(bytes, fn) {
    const ptr = exports.wasi_gui_alloc(Math.max(1, bytes.byteLength));
    try {
      if (bytes.byteLength > 0) {
        new Uint8Array(memory.buffer, ptr, bytes.byteLength).set(bytes);
      }
      return fn(ptr, bytes.byteLength);
    } finally {
      exports.wasi_gui_free(ptr);
    }
  }

  const aftertalkGuiImports = {
    wasi_imgui_create_texture(pixelsPtr, width, height, nearest) {
      const slice = new Uint8Array(memory.buffer, pixelsPtr, width * height * 4);
      return renderer.createTexture(slice, width, height, nearest !== 0);
    },
    wasi_imgui_update_texture(texId, pixelsPtr, fullW, fullH, rx, ry, rw, rh) {
      const slice = new Uint8Array(memory.buffer, pixelsPtr, fullW * fullH * 4);
      renderer.updateTexture(texId, slice, fullW, fullH, rx, ry, rw, rh);
    },
    wasi_imgui_destroy_texture(texId) {
      renderer.destroyTexture(texId);
    },
    wasi_imgui_set_clipboard(ptr, len) {
      const text = readUTF8(ptr, len);
      navigator.clipboard?.writeText(text).catch(() => {});
    },
    wasi_gui_play_pcm_audio(samplesPtr, byteLen, sampleRate, channels, bitsPerSample) {
      if (!samplesPtr || byteLen <= 0) return;
      const copy = new Uint8Array(memory.buffer, samplesPtr, byteLen).slice();
      audioPlayer.playPCM(copy, sampleRate, channels, bitsPerSample);
    },
    wasi_gui_stop_audio() {
      audioPlayer.stop();
    },
    wasi_gui_download_file(namePtr, nameLen, dataPtr, dataLen) {
      const filename = readUTF8(namePtr, nameLen) || 'download.bin';
      const bytes = new Uint8Array(memory.buffer, dataPtr, dataLen).slice();
      const blob = new Blob([bytes], { type: 'application/octet-stream' });
      const url = URL.createObjectURL(blob);
      const a = document.createElement('a');
      a.href = url;
      a.download = filename;
      document.body.appendChild(a);
      a.click();
      a.remove();
      setTimeout(() => URL.revokeObjectURL(url), 5000);
    },
    wasi_gui_pick_files(reqId, multiple) {
      const id = reqId >>> 0;
      const input = document.createElement('input');
      input.type = 'file';
      input.multiple = multiple !== 0;
      input.style.position = 'fixed';
      input.style.left = '-9999px';
      input.style.top = '-9999px';
      input.style.opacity = '0';
      input.style.pointerEvents = 'none';
      document.body.appendChild(input);

      let settled = false;
      const cleanup = () => {
        input.remove();
      };
      const finish = () => {
        if (settled) return;
        settled = true;
        cleanup();
        exports?.wasi_gui_file_picker_complete?.(id);
      };

      input.addEventListener('change', async () => {
        if (settled) return;
        settled = true;
        const files = Array.from(input.files || []);
        cleanup();
        try {
          for (const file of files) {
            const nameBytes = encoder.encode(file.name || 'file.bin');
            const dataBytes = new Uint8Array(await file.arrayBuffer());
            withWasmBytes(nameBytes, (nPtr, nLen) => {
              withWasmBytes(dataBytes, (dPtr, dLen) => {
                exports?.wasi_gui_file_picker_add_file?.(id, nPtr, nLen, dPtr, dLen);
              });
            });
          }
        } catch (err) {
          console.warn('[AfterTalk] Failed to read picked file:', err);
        } finally {
          exports?.wasi_gui_file_picker_complete?.(id);
        }
      }, { once: true });

      input.addEventListener('cancel', () => {
        finish();
      }, { once: true });

      try {
        input.click();
      } catch (err) {
        console.warn('[AfterTalk] Browser file picker error:', err);
        queueMicrotask(finish);
      }
    },
    wasi_gui_decode_image(reqId, dataPtr, dataLen) {
      const id = reqId >>> 0;
      const bytes = (dataPtr && dataLen > 0)
        ? new Uint8Array(memory.buffer, dataPtr, dataLen).slice()
        : new Uint8Array(0);
      const fail = () => {
        exports?.wasi_gui_complete_image_decode?.(id, 0, 0, 0, 0);
      };
      if (bytes.byteLength === 0 || typeof createImageBitmap !== 'function') {
        queueMicrotask(fail);
        return;
      }
      (async () => {
        let bmp = null;
        try {
          const blob = new Blob([bytes]);
          bmp = await createImageBitmap(blob);
          const maxDim = 4096;
          let w = bmp.width | 0;
          let h = bmp.height | 0;
          if (w <= 0 || h <= 0) {
            fail();
            return;
          }
          if (w > maxDim || h > maxDim) {
            const scale = Math.min(maxDim / w, maxDim / h);
            w = Math.max(1, Math.round(w * scale));
            h = Math.max(1, Math.round(h * scale));
          }
          const oc = typeof OffscreenCanvas !== 'undefined'
            ? new OffscreenCanvas(w, h)
            : Object.assign(document.createElement('canvas'), { width: w, height: h });
          const ctx = oc.getContext('2d');
          if (!ctx) {
            fail();
            return;
          }
          ctx.clearRect(0, 0, w, h);
          ctx.drawImage(bmp, 0, 0, w, h);
          const imgData = ctx.getImageData(0, 0, w, h);
          const rgba = new Uint8Array(imgData.data.buffer, imgData.data.byteOffset, imgData.data.byteLength);
          withWasmBytes(rgba, (rPtr, rLen) => {
            exports?.wasi_gui_complete_image_decode?.(id, w, h, rPtr, rLen);
          });
        } catch {
          fail();
        } finally {
          bmp?.close?.();
        }
      })();
    },
    wasi_gui_open_url(ptr, len) {
      const url = readUTF8(ptr, len);
      if (url && /^https?:\/\//i.test(url)) {
        window.open(url, '_blank', 'noopener,noreferrer');
      }
    },
    wasi_gui_storage_get(keyPtr, keyLen, outPtr, outCap) {
      const key = readUTF8(keyPtr, keyLen);
      try {
        const val = localStorage.getItem(key);
        if (val === null) return -1;
        const encoded = encoder.encode(val);
        const n = Math.min(outCap, encoded.length);
        new Uint8Array(memory.buffer, outPtr, n).set(encoded.subarray(0, n));
        return n;
      } catch (_) {
        return -1;
      }
    },
    wasi_gui_storage_set(keyPtr, keyLen, valPtr, valLen) {
      const key = readUTF8(keyPtr, keyLen);
      const val = readUTF8(valPtr, valLen);
      try {
        localStorage.setItem(key, val);
      } catch (_) {}
    },
    wasi_gui_log(level, ptr, len) {
      const msg = readUTF8(ptr, len);
      if (level >= 4) console.error('[AfterTalk]', msg);
      else if (level === 3) console.warn('[AfterTalk]', msg);
      else console.log('[AfterTalk]', msg);
    },
    aftertalk_eth_tx(_framePtr, _frameLen) {
      // Standalone GUI mode has no external virtual Ethernet peers; frames drop cleanly.
      wakeRenderer();
    },
    wasi_fs_is_supported() {
      return 0;
    },
    wasi_fs_request(reqId) {
      queueMicrotask(() => {
        if (typeof exports?.wasi_fs_complete !== 'function') return;
        const msg = encoder.encode(JSON.stringify({
          code: 'UNSUPPORTED',
          message: 'File System Access API sharing is available in the virtual LAN demo.',
        }));
        withWasmBytes(msg, (jPtr, jLen) => {
          exports.wasi_fs_complete(reqId >>> 0, 1, jPtr, jLen, 0, 0);
        });
      });
    },
    aftertalk_ana_audio_start_capture(requestId, _sampleRateHz, _frameSamples) {
      queueMicrotask(() => {
        if (!exports?.aftertalk_ana_audio_capture_state) return;
        const msg = encoder.encode('Live microphone capture is available in the virtual LAN demo.');
        withWasmBytes(msg, (ptr, len) => {
          exports.aftertalk_ana_audio_capture_state(requestId, 0, ptr, len);
        });
      });
      return 0;
    },
    aftertalk_ana_audio_stop_capture() {},
    aftertalk_ana_audio_start_playback(_sampleRateHz) { return -1; },
    aftertalk_ana_audio_tx_pcm(_pcmPtr, _byteLen, _sampleRateHz) {},
    aftertalk_ana_audio_stop_playback() {},
    aftertalk_vnet_tcp_listen() { return -1; },
    aftertalk_vnet_tcp_unlisten() {},
    aftertalk_vnet_tcp_connect() { return -1; },
    aftertalk_vnet_tcp_send() { return -1; },
    aftertalk_vnet_tcp_close() {},
    aftertalk_vnet_udp_open() { return -1; },
    aftertalk_vnet_udp_send() { return -1; },
    aftertalk_vnet_udp_close() {},
    aftertalk_vnet_macip_register() { return -1; },
    aftertalk_vnet_macip_unregister() {},
    aftertalk_vnet_macip_tx() { return -1; },
    aftertalk_vnet_http_fetch() { return -1; },
    aftertalk_p2p_start() {},
    aftertalk_p2p_update_config() {},
    aftertalk_p2p_stop() {},
    aftertalk_p2p_action() {},
    aftertalk_p2p_accept_signal() {},
    aftertalk_print_job_received(_metaPtr, _metaLen, _dataPtr, _dataLen) {
      // Standalone GUI mode does not host the virtual LAN print PDF worker.
    },
    aftertalk_print_job_open(_jobIDPtr, _jobIDLen, _download) {
      // Standalone GUI mode no-op.
    },
    aftertalk_yorefs_mount(reqId, _jsonPtr, _jsonLen) {
      const id = reqId >>> 0;
      queueMicrotask(() => {
        if (typeof exports?.aftertalk_yorefs_mount_complete !== 'function') return;
        const msg = encoder.encode('YoreFS volume mounting is available in the virtual LAN demo.');
        withWasmBytes(msg, (mPtr, mLen) => {
          exports.aftertalk_yorefs_mount_complete(id, 0, mPtr, mLen);
        });
      });
    },
    aftertalk_yorefs_unmount(_pathPtr, _pathLen) {
      // Standalone GUI mode no-op.
    },
    aftertalk_yorefs_reveal(_pathPtr, _pathLen) {
      // Standalone GUI mode no-op.
    },
    aftertalk_serial_is_supported() {
      return 0;
    },
    aftertalk_serial_open(_baudRate, _hardwareFlowControl) {
      return 0;
    },
    aftertalk_serial_tx(_dataPtr, _dataLen) {},
    aftertalk_serial_close() {},
    aftertalk_tashtalk_open(_baudRate) {
      return 0;
    },
    aftertalk_tashtalk_close() {},
    aftertalk_vfs_getxattr(pathPtr, pathLen, namePtr, nameLen, outPtr, outCap) {
      if (outCap < 0) return -1;
      const path = readUTF8(pathPtr, pathLen);
      const name = readUTF8(namePtr, nameLen);
      if (!path || !name) return -1;
      const val = wasi.getXattr(path, name);
      if (val === null) return -1;
      if (outCap === 0) return val.byteLength;
      if (!outPtr) return -1;
      const n = Math.min(outCap, val.byteLength);
      if (n > 0) {
        new Uint8Array(memory.buffer, outPtr, n).set(val.subarray(0, n));
      }
      return n;
    },
    aftertalk_vfs_setxattr(pathPtr, pathLen, namePtr, nameLen, valPtr, valLen) {
      if (valLen < 0) return -1;
      const path = readUTF8(pathPtr, pathLen);
      const name = readUTF8(namePtr, nameLen);
      if (!path || !name) return -1;
      const bytes = (valPtr && valLen > 0)
        ? new Uint8Array(memory.buffer, valPtr, valLen).slice()
        : new Uint8Array(0);
      return wasi.setXattr(path, name, bytes) ? 0 : -1;
    },
    aftertalk_vfs_removexattr(pathPtr, pathLen, namePtr, nameLen) {
      const path = readUTF8(pathPtr, pathLen);
      const name = readUTF8(namePtr, nameLen);
      if (!path || !name) return -1;
      return wasi.removeXattr(path, name) ? 0 : -1;
    },
    aftertalk_vfs_listxattr(pathPtr, pathLen, outPtr, outCap) {
      if (outCap < 0) return -1;
      const path = readUTF8(pathPtr, pathLen);
      if (!path) return -1;
      const names = wasi.listXattr(path);
      if (names === null) return -1;
      if (names.length === 0) return 0;
      const encoded = names.map((n) => encoder.encode(n));
      let total = 0;
      for (const b of encoded) total += b.byteLength + 1;
      if (outCap === 0) return total;
      if (!outPtr) return -1;
      const flat = new Uint8Array(total);
      let off = 0;
      for (const b of encoded) {
        flat.set(b, off);
        off += b.byteLength;
        flat[off++] = 0;
      }
      const n = Math.min(outCap, total);
      new Uint8Array(memory.buffer, outPtr, n).set(flat.subarray(0, n));
      return n;
    },
    aftertalk_p2p_send_ddp(peerIdPtr, peerIdLen, dataPtr, dataLen) {
      if (typeof bootCfg.onP2PSendDDP === 'function' && dataPtr && dataLen > 0) {
        const peerId = readUTF8(peerIdPtr, peerIdLen);
        const bytes = new Uint8Array(memory.buffer, dataPtr, dataLen).slice();
        return bootCfg.onP2PSendDDP(peerId, bytes) ? 1 : 0;
      }
      return 0;
    },
    aftertalk_p2p_send_ctrl(peerIdPtr, peerIdLen, dataPtr, dataLen) {
      if (typeof bootCfg.onP2PSendCtrl === 'function' && dataPtr && dataLen > 0) {
        const peerId = readUTF8(peerIdPtr, peerIdLen);
        const bytes = new Uint8Array(memory.buffer, dataPtr, dataLen).slice();
        return bootCfg.onP2PSendCtrl(peerId, bytes) ? 1 : 0;
      }
      return 0;
    },
    aftertalk_admin_connect_lan(urlPtr, urlLen, fpPtr, fpLen, keyPtr, keyLen) {
      if (typeof bootCfg.onAdminConnectLAN === 'function') {
        const url = readUTF8(urlPtr, urlLen);
        const fp = readUTF8(fpPtr, fpLen);
        const key = readUTF8(keyPtr, keyLen);
        return bootCfg.onAdminConnectLAN({ url, tlsFingerprint: fp, adminKey: key }) ? 1 : 0;
      }
      return 0;
    },
    aftertalk_admin_connect_p2p(keyPtr, keyLen, peerPtr, peerLen) {
      if (typeof bootCfg.onAdminConnectP2P === 'function') {
        const adminKey = readUTF8(keyPtr, keyLen);
        const daemonPeerID = readUTF8(peerPtr, peerLen);
        return bootCfg.onAdminConnectP2P({ adminKey, daemonPeerID }) ? 1 : 0;
      }
      return 0;
    },
    aftertalk_admin_browse_path(pathPtr, pathLen) {
      if (typeof bootCfg.onAdminBrowsePath === 'function') {
        const pathStr = readUTF8(pathPtr, pathLen);
        return bootCfg.onAdminBrowsePath(pathStr) ? 1 : 0;
      }
      return 0;
    },
    aftertalk_admin_disconnect() {
      if (typeof bootCfg.onAdminDisconnect === 'function') {
        bootCfg.onAdminDisconnect();
      }
    },
  };

  const bootCfg = window.__AFTERTALK_BOOT_CONFIG__ || {};
  const assetBase = (bootCfg.assetBase || '.').replace(/\/+$/, '');
  const wasmURL = bootCfg.wasmURL || `${assetBase}/AfterTalkGUI.wasm`;

  setStatus('Downloading & compiling AfterTalk WebAssembly module...');
  const [assets, wasmResponse] = await Promise.all([
    fetchAssets(setStatus, assetBase),
    fetch(wasmURL),
  ]);
  if (!wasmResponse.ok) {
    throw new Error(`Failed to fetch AfterTalkGUI.wasm (HTTP ${wasmResponse.status})`);
  }

  setStatus('Instantiating Swift + Dear ImGui + Platinum runtime...');
  const importObject = {
    wasi_snapshot_preview1: wasi.imports,
    aftertalk_gui: aftertalkGuiImports,
  };

  let instantiated;
  if (typeof WebAssembly.instantiateStreaming === 'function') {
    try {
      instantiated = await WebAssembly.instantiateStreaming(wasmResponse.clone(), importObject);
    } catch (_) {
      const bytes = await wasmResponse.arrayBuffer();
      instantiated = await WebAssembly.instantiate(bytes, importObject);
    }
  } else {
    const bytes = await wasmResponse.arrayBuffer();
    instantiated = await WebAssembly.instantiate(bytes, importObject);
  }

  exports = instantiated.instance.exports;
  memory = exports.memory;
  wasi.setMemory(memory);

  // Initialize WASI reactor runtime
  if (typeof exports._initialize === 'function') {
    exports._initialize();
  }

  // Register Charcoal/Geneva TTF fonts & pre-decoded 32x32/16x16 Classic Mac RGBA icons
  for (const font of assets.fonts) {
    const pathBytes = encoder.encode(font.path);
    withWasmBytes(pathBytes, (pPtr, pLen) => {
      withWasmBytes(font.bytes, (dPtr, dLen) => {
        exports.wasi_gui_register_asset(pPtr, pLen, dPtr, dLen);
      });
    });
  }
  for (const icon of assets.icons) {
    const nameBytes = encoder.encode(icon.name);
    withWasmBytes(nameBytes, (nPtr, nLen) => {
      withWasmBytes(icon.rgba, (rPtr, rLen) => {
        exports.wasi_gui_register_icon_rgba(nPtr, nLen, icon.width, icon.height, rPtr, rLen);
      });
    });
  }

  // Size canvas cleanly to HiDPI viewport
  let logicalWidth = Math.max(320, window.innerWidth);
  let logicalHeight = Math.max(240, window.innerHeight);
  let dpr = Math.max(1, Math.min(3, window.devicePixelRatio || 1));

  function syncCanvasSize() {
    logicalWidth = Math.max(320, window.innerWidth);
    logicalHeight = Math.max(240, window.innerHeight);
    dpr = Math.max(1, Math.min(3, window.devicePixelRatio || 1));
    canvas.width = Math.round(logicalWidth * dpr);
    canvas.height = Math.round(logicalHeight * dpr);
    canvas.style.width = `${logicalWidth}px`;
    canvas.style.height = `${logicalHeight}px`;
  }
  syncCanvasSize();
  window.addEventListener('resize', syncCanvasSize);

  const darkQuery = window.matchMedia?.('(prefers-color-scheme: dark)');
  const isMacOS = /Mac|iPhone|iPad/i.test(navigator.platform || navigator.userAgent);
  if (bootCfg.adminMode && typeof exports.wasi_gui_set_admin_mode === 'function') {
    exports.wasi_gui_set_admin_mode(1);
    if (bootCfg.initialAdminKey && typeof exports.wasi_gui_set_admin_prefill_key === 'function') {
      const keyBytes = encoder.encode(String(bootCfg.initialAdminKey));
      withWasmBytes(keyBytes, (kPtr, kLen) => exports.wasi_gui_set_admin_prefill_key(kPtr, kLen));
    }
  }
  exports.wasi_gui_init(logicalWidth, logicalHeight, dpr, darkQuery?.matches ? 1 : 0, isMacOS ? 1 : 0);

  darkQuery?.addEventListener?.('change', (e) => {
    exports.wasi_gui_set_dark_mode(e.matches ? 1 : 0);
  });

  // MARK: - DOM Input Bridge (Mouse, Wheel, Keyboard, Clipboard, Focus, Drag & Drop)

  function updateModifiers(e) {
    exports.wasi_gui_mod(e.ctrlKey ? 1 : 0, e.shiftKey ? 1 : 0, e.altKey ? 1 : 0, e.metaKey ? 1 : 0);
  }

  function mapMouseButton(btn) {
    if (btn === 0) return 0; // Left
    if (btn === 2) return 1; // Right
    if (btn === 1) return 2; // Middle
    return -1;
  }

  canvas.addEventListener('pointermove', (e) => {
    const rect = canvas.getBoundingClientRect();
    exports.wasi_gui_mouse_pos(e.clientX - rect.left, e.clientY - rect.top);
  });

  canvas.addEventListener('pointerdown', (e) => {
    canvas.focus({ preventScroll: true });
    const rect = canvas.getBoundingClientRect();
    exports.wasi_gui_mouse_pos(e.clientX - rect.left, e.clientY - rect.top);
    updateModifiers(e);
    const b = mapMouseButton(e.button);
    if (b >= 0) {
      canvas.setPointerCapture?.(e.pointerId);
      exports.wasi_gui_mouse_button(b, 1);
    }
  });

  window.addEventListener('pointerup', (e) => {
    updateModifiers(e);
    const b = mapMouseButton(e.button);
    if (b >= 0) {
      exports.wasi_gui_mouse_button(b, 0);
    }
  });

  canvas.addEventListener('contextmenu', (e) => e.preventDefault());

  canvas.addEventListener('wheel', (e) => {
    e.preventDefault();
    updateModifiers(e);
    const scale = e.deltaMode === 1 ? 1.0 : (1.0 / 32.0);
    exports.wasi_gui_mouse_wheel(-e.deltaX * scale, -e.deltaY * scale);
  }, { passive: false });

  window.addEventListener('keydown', async (e) => {
    updateModifiers(e);

    // Sync browser clipboard before ImGui processes Cmd/Ctrl+V paste
    if ((e.metaKey || e.ctrlKey) && e.code === 'KeyV' && navigator.clipboard?.readText) {
      try {
        const clip = await navigator.clipboard.readText();
        const bytes = encoder.encode(clip);
        withWasmBytes(bytes, (ptr, len) => exports.wasi_gui_set_clipboard_cache(ptr, len));
      } catch (_) {}
    }

    const imguiKey = KEY_MAP[e.code];
    if (imguiKey) {
      exports.wasi_gui_key(imguiKey, 1);
    }
    if (!e.ctrlKey && !e.metaKey && !e.altKey && e.key && e.key.length === 1) {
      const bytes = encoder.encode(e.key);
      withWasmBytes(bytes, (ptr, len) => exports.wasi_gui_text(ptr, len));
    }
    if (['Tab', 'Backspace', 'ArrowUp', 'ArrowDown', 'ArrowLeft', 'ArrowRight', 'Space'].includes(e.code)) {
      e.preventDefault();
    }
  });

  window.addEventListener('keyup', (e) => {
    updateModifiers(e);
    const imguiKey = KEY_MAP[e.code];
    if (imguiKey) {
      exports.wasi_gui_key(imguiKey, 0);
    }
  });

  window.addEventListener('focus', () => exports.wasi_gui_set_focused(1));
  window.addEventListener('blur', () => exports.wasi_gui_set_focused(0));

  // Drag & Drop files onto canvas (.dsk, .img, .sit, .hqx, .bin, or any file)
  function canvasLocalCoords(e) {
    const rect = canvas.getBoundingClientRect();
    return {
      x: Math.max(0, e.clientX - rect.left),
      y: Math.max(0, e.clientY - rect.top),
    };
  }

  function deliverDroppedFile(name, bytes, coords = null) {
    const nameBytes = encoder.encode(name);
    withWasmBytes(nameBytes, (nPtr, nLen) => {
      withWasmBytes(bytes, (dPtr, dLen) => {
        if (coords && typeof exports.wasi_gui_drop_file_at === 'function') {
          exports.wasi_gui_drop_file_at(nPtr, nLen, dPtr, dLen, coords.x, coords.y);
        } else {
          exports.wasi_gui_drop_file(nPtr, nLen, dPtr, dLen);
        }
      });
    });
  }

  let dragDepth = 0;
  window.addEventListener('dragenter', (e) => {
    e.preventDefault();
    dragDepth++;
    if (dropHint) dropHint.classList.add('visible');
    if (typeof exports.wasi_gui_drag_hover === 'function') {
      const pt = canvasLocalCoords(e);
      exports.wasi_gui_drag_hover(1, pt.x, pt.y);
    }
  });
  window.addEventListener('dragover', (e) => {
    e.preventDefault();
    if (typeof exports.wasi_gui_drag_hover === 'function') {
      const pt = canvasLocalCoords(e);
      exports.wasi_gui_drag_hover(1, pt.x, pt.y);
    }
  });
  window.addEventListener('dragleave', (e) => {
    e.preventDefault();
    dragDepth = Math.max(0, dragDepth - 1);
    if (dragDepth === 0) {
      if (dropHint) dropHint.classList.remove('visible');
      if (typeof exports.wasi_gui_drag_hover === 'function') {
        exports.wasi_gui_drag_hover(0, 0, 0);
      }
    }
  });
  window.addEventListener('drop', async (e) => {
    e.preventDefault();
    dragDepth = 0;
    if (dropHint) dropHint.classList.remove('visible');
    const pt = canvasLocalCoords(e);
    if (typeof exports.wasi_gui_drag_hover === 'function') {
      exports.wasi_gui_drag_hover(0, 0, 0);
    }
    const files = e.dataTransfer?.files;
    if (!files || files.length === 0) return;
    for (const file of files) {
      const buf = new Uint8Array(await file.arrayBuffer());
      deliverDroppedFile(file.name, buf, pt);
    }
  });

  // Hide loading splash & start 60 FPS WebGL2 loop
  if (overlay) overlay.classList.add('hidden');

  let lastTime = performance.now();
  let frameCount = 0;
  let lastCursor = -1;
  let lastDarkMode = null;

  function wakeRenderer() {
    if (!inTick && !rafId) {
      rafId = requestAnimationFrame(tick);
    }
  }

  function tick(now) {
    rafId = 0;
    inTick = true;
    try {
      const dt = Math.min(0.1, Math.max(0.001, (now - lastTime) / 1000.0));
      lastTime = now;

      const headerPtr = exports.wasi_gui_frame(dt, logicalWidth, logicalHeight, dpr);
      const meta = renderer.renderFrame(memory.buffer, headerPtr);
      if (meta) {
        if (meta.mouseCursor !== lastCursor) {
          lastCursor = meta.mouseCursor;
          canvas.style.cursor = CURSOR_CSS[lastCursor] || 'default';
        }
        lastDarkMode = meta.isDarkMode;
      }
      frameCount++;
    } finally {
      inTick = false;
    }
    if (!rafId) {
      rafId = requestAnimationFrame(tick);
    }
  }

  // Expose clean inspection/control API for power users & automated browser verification
  window.afterTalkGUI = {
    isReady: true,
    needsAnimationFrame() {
      return Boolean(exports?.wasi_gui_needs_animation_frame?.());
    },
    setAppearanceMode(mode) {
      const code = mode === 'light' ? 1 : mode === 'dark' ? 2 : 0;
      exports.wasi_gui_set_appearance_mode(code);
      wakeRenderer();
    },
    setAdminPrefillKey(key) {
      if (typeof exports?.wasi_gui_set_admin_prefill_key !== 'function') return;
      const bytes = encoder.encode(String(key || ''));
      withWasmBytes(bytes, (ptr, len) => exports.wasi_gui_set_admin_prefill_key(ptr, len));
      wakeRenderer();
    },
    adminConnectKey(key) {
      if (typeof exports?.wasi_gui_admin_connect_key !== 'function') return false;
      const bytes = encoder.encode(String(key || ''));
      const ok = withWasmBytes(bytes, (ptr, len) => exports.wasi_gui_admin_connect_key(ptr, len)) !== 0;
      wakeRenderer();
      return ok;
    },
    isAdminConnected() {
      return Boolean(exports?.wasi_gui_admin_is_connected?.());
    },
    setAdminAdvancedLAN(open) {
      if (typeof exports?.wasi_gui_admin_set_advanced_lan !== 'function') return;
      exports.wasi_gui_admin_set_advanced_lan(open ? 1 : 0);
      wakeRenderer();
    },
    setAdminLANDraft(url, tlsFingerprint = '') {
      if (typeof exports?.wasi_gui_admin_set_lan_draft !== 'function') return;
      const uBytes = encoder.encode(String(url || ''));
      const fBytes = encoder.encode(String(tlsFingerprint || ''));
      withWasmBytes(uBytes, (uPtr, uLen) =>
        withWasmBytes(fBytes, (fPtr, fLen) => exports.wasi_gui_admin_set_lan_draft(uPtr, uLen, fPtr, fLen)),
      );
      wakeRenderer();
    },
    adminConnectLAN() {
      if (typeof exports?.wasi_gui_admin_connect_lan !== 'function') return false;
      const ok = exports.wasi_gui_admin_connect_lan() !== 0;
      wakeRenderer();
      return ok;
    },
    applyAdminLiveSession(sessionObj) {
      if (typeof exports?.wasi_gui_admin_apply_live_session !== 'function') return false;
      const bytes = encoder.encode(JSON.stringify(sessionObj || {}));
      const ok = withWasmBytes(bytes, (ptr, len) => exports.wasi_gui_admin_apply_live_session(ptr, len)) !== 0;
      wakeRenderer();
      return ok;
    },
    applyAdminDirectoryListing(listingObj) {
      if (typeof exports?.wasi_gui_admin_apply_directory_listing !== 'function') return false;
      const bytes = encoder.encode(JSON.stringify(listingObj || {}));
      const ok = withWasmBytes(bytes, (ptr, len) => exports.wasi_gui_admin_apply_directory_listing(ptr, len)) !== 0;
      wakeRenderer();
      return ok;
    },
    openAdminSettings(paneIndex = 0) {
      if (typeof exports?.wasi_gui_admin_open_settings !== 'function') return;
      exports.wasi_gui_admin_open_settings(Number(paneIndex) || 0);
      wakeRenderer();
    },
    openAdminFolderBrowser() {
      if (typeof exports?.wasi_gui_admin_open_folder_browser !== 'function') return;
      exports.wasi_gui_admin_open_folder_browser();
      wakeRenderer();
    },
    setAdminError(message) {
      if (typeof exports?.wasi_gui_admin_set_error !== 'function') return;
      const bytes = encoder.encode(String(message || ''));
      withWasmBytes(bytes, (ptr, len) => exports.wasi_gui_admin_set_error(ptr, len));
      wakeRenderer();
    },
    adminDisconnect() {
      if (typeof exports?.wasi_gui_admin_disconnect !== 'function') return;
      exports.wasi_gui_admin_disconnect();
      wakeRenderer();
    },
    dropFile(name, bytes) {
      deliverDroppedFile(name, bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes));
    },
    openMountedVolume({ host = '', volume = '', user = '', password = '', mountPoint = '' } = {}) {
      if (typeof exports?.wasi_gui_open_mounted_volume !== 'function') return false;
      const effectiveVolume = String(
        volume || (mountPoint ? String(mountPoint).split('/').filter(Boolean).pop() : '') || '',
      );
      const hostBytes = encoder.encode(String(host || ''));
      const volBytes = encoder.encode(effectiveVolume);
      const userBytes = encoder.encode(String(user || ''));
      const passBytes = encoder.encode(String(password || ''));
      return withWasmBytes(hostBytes, (hPtr, hLen) =>
        withWasmBytes(volBytes, (vPtr, vLen) =>
          withWasmBytes(userBytes, (uPtr, uLen) =>
            withWasmBytes(passBytes, (pPtr, pLen) =>
              exports.wasi_gui_open_mounted_volume(
                hPtr,
                hLen,
                vPtr,
                vLen,
                uPtr,
                uLen,
                pPtr,
                pLen,
              ) !== 0,
            ),
          ),
        ),
      );
    },
    getStats() {
      return {
        frameCount,
        logicalWidth,
        logicalHeight,
        dpr,
        isDarkMode: lastDarkMode,
        ...renderer.stats,
      };
    },
  };

  if (typeof bootCfg.onReady === 'function') {
    bootCfg.onReady({ exports, memory, afterTalkGUI: window.afterTalkGUI });
  }
  wakeRenderer();
}

boot().catch((err) => {
  console.error('[AfterTalk WebAssembly Boot Error]', err);
  const statusEl = document.getElementById('loading-status');
  const titleEl = document.getElementById('loading-title');
  if (titleEl) titleEl.textContent = 'AfterTalk Failed to Start';
  if (statusEl) statusEl.textContent = String(err?.message || err);
});
