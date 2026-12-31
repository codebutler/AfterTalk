// aftertalk-host.mjs
// Window-hosted WebGL2 + WebAssembly driver for `AfterTalkGUI.wasm` connected to
// the shared in-browser L2EthernetSwitch via `aftertalk_eth_tx` / `aftertalk_eth_rx`.

import { createWasiShim } from './wasi-shim.js';
import { WebGL2ImGuiRenderer } from './webgl-imgui.js';
import { FileSystemAccessBridge, createVirtualDirectoryHandle } from './fs-access-bridge.mjs';
import { WebAudioANABridge } from './webaudio-ana.mjs';
import { installWebMCPBridge } from './webmcp-bridge.mjs';
import { isWebSerialSupported } from './webserial-bridge.mjs';
import { buildInitialAfterTalkDefaultsPlist, DESKTOP_LAYOUT_CONSTANTS } from './ui/desktop-layout.mjs';

const WASI_USER_DEFAULTS_PLIST_PATH = '/home/aftertalk/.config/aftertalk/user_defaults_wasi.plist';

const encoder = new TextEncoder();
const decoder = new TextDecoder();

// Exact Dear ImGui v1.93.1 ImGuiKey enum values (`imgui.h`)
const KEY_MAP = {
  Tab: 512, ArrowLeft: 513, ArrowRight: 514, ArrowUp: 515, ArrowDown: 516,
  PageUp: 517, PageDown: 518, Home: 519, End: 520, Insert: 521, Delete: 522,
  Backspace: 523, Space: 524, Enter: 525, Escape: 526,
  ControlLeft: 527, ShiftLeft: 528, AltLeft: 529, MetaLeft: 530,
  ControlRight: 531, ShiftRight: 532, AltRight: 533, MetaRight: 534,
  ContextMenu: 535,
  Digit0: 536, Digit1: 537, Digit2: 538, Digit3: 539, Digit4: 540,
  Digit5: 541, Digit6: 542, Digit7: 543, Digit8: 544, Digit9: 545,
  KeyA: 546, KeyB: 547, KeyC: 548, KeyD: 549, KeyE: 550, KeyF: 551, KeyG: 552,
  KeyH: 553, KeyI: 554, KeyJ: 555, KeyK: 556, KeyL: 557, KeyM: 558, KeyN: 559,
  KeyO: 560, KeyP: 561, KeyQ: 562, KeyR: 563, KeyS: 564, KeyT: 565, KeyU: 566,
  KeyV: 567, KeyW: 568, KeyX: 569, KeyY: 570, KeyZ: 571,
  F1: 572, F2: 573, F3: 574, F4: 575, F5: 576, F6: 577,
  F7: 578, F8: 579, F9: 580, F10: 581, F11: 582, F12: 583,
  Quote: 596, Comma: 597, Minus: 598, Period: 599, Slash: 600,
  Semicolon: 601, Equal: 602, BracketLeft: 603, Backslash: 604,
  BracketRight: 605, Backquote: 606, NumpadEnter: 627,
};

const CURSOR_CSS = [
  'default', 'text', 'move', 'ns-resize', 'ew-resize',
  'nesw-resize', 'nwse-resize', 'pointer', 'not-allowed',
];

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
        out[i] = bitsPerSample === 8
          ? (bytes[idx] - 128) / 128.0
          : dv.getInt16(idx, true) / 32768.0;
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
      try { this.activeSource.stop(); } catch {}
      try { this.activeSource.disconnect(); } catch {}
      this.activeSource = null;
    }
  }
}

async function decodeIconToRGBA(url) {
  const res = await fetch(url);
  if (!res.ok) throw new Error(`HTTP ${res.status} for ${url}`);
  const blob = await res.blob();
  const bmp = await createImageBitmap(blob);
  const w = bmp.width;
  const h = bmp.height;
  const oc = typeof OffscreenCanvas !== 'undefined'
    ? new OffscreenCanvas(w, h)
    : Object.assign(document.createElement('canvas'), { width: w, height: h });
  const ctx = oc.getContext('2d');
  ctx.clearRect(0, 0, w, h);
  ctx.drawImage(bmp, 0, 0);
  bmp.close?.();
  const imgData = ctx.getImageData(0, 0, w, h);
  return { width: w, height: h, rgba: new Uint8Array(imgData.data.buffer) };
}

async function fetchAssets(assetRoot, setStatus) {
  setStatus?.('Loading Charcoal & Geneva fonts and Classic Mac icons...');
  const [charcoalRes, genevaRes, manifestRes] = await Promise.all([
    fetch(`${assetRoot}Fonts/Charcoal.ttf`),
    fetch(`${assetRoot}Fonts/Geneva.ttf`),
    fetch(`${assetRoot}icons-manifest.json`),
  ]);
  if (!charcoalRes.ok || !genevaRes.ok || !manifestRes.ok) {
    throw new Error('Failed to load bundled AfterTalk font or icon assets.');
  }
  const [charcoalBytes, genevaBytes, iconNames] = await Promise.all([
    charcoalRes.arrayBuffer().then((b) => new Uint8Array(b)),
    genevaRes.arrayBuffer().then((b) => new Uint8Array(b)),
    manifestRes.json(),
  ]);
  const icons = await Promise.all(
    iconNames.map(async (name) => ({
      name,
      ...(await decodeIconToRGBA(`${assetRoot}Icons/${name}.png`)),
    })),
  );
  return {
    fonts: [
      { path: 'Fonts/Charcoal.ttf', bytes: charcoalBytes },
      { path: 'Fonts/Geneva.ttf', bytes: genevaBytes },
    ],
    icons,
  };
}

// --- Composable `aftertalk_gui` Feature Import Registrars ---

function createCoreGuiImports({ renderer, audioPlayer, persistence, getMemory, getExports, readUTF8, withWasmBytes }) {
  return {
    wasi_imgui_create_texture(pixelsPtr, width, height, nearest) {
      const slice = new Uint8Array(getMemory().buffer, pixelsPtr, width * height * 4);
      return renderer.createTexture(slice, width, height, nearest !== 0);
    },
    wasi_imgui_update_texture(texId, pixelsPtr, fullW, fullH, rx, ry, rw, rh) {
      const slice = new Uint8Array(getMemory().buffer, pixelsPtr, fullW * fullH * 4);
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
      const copy = new Uint8Array(getMemory().buffer, samplesPtr, byteLen).slice();
      audioPlayer.playPCM(copy, sampleRate, channels, bitsPerSample);
    },
    wasi_gui_stop_audio() {
      audioPlayer.stop();
    },
    wasi_gui_download_file(namePtr, nameLen, dataPtr, dataLen) {
      const filename = readUTF8(namePtr, nameLen) || 'download.bin';
      const bytes = new Uint8Array(getMemory().buffer, dataPtr, dataLen).slice();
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
        getExports()?.wasi_gui_file_picker_complete?.(id);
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
                getExports()?.wasi_gui_file_picker_add_file?.(id, nPtr, nLen, dPtr, dLen);
              });
            });
          }
        } catch (err) {
          console.warn('[AfterTalk] Failed to read picked file:', err);
        } finally {
          getExports()?.wasi_gui_file_picker_complete?.(id);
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
        ? new Uint8Array(getMemory().buffer, dataPtr, dataLen).slice()
        : new Uint8Array(0);
      const fail = () => {
        getExports()?.wasi_gui_complete_image_decode?.(id, 0, 0, 0, 0);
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
            getExports()?.wasi_gui_complete_image_decode?.(id, w, h, rPtr, rLen);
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
        const val = persistence ? persistence.getStorage(key) : localStorage.getItem(key);
        if (val === null || val === undefined) return -1;
        const encoded = encoder.encode(String(val));
        const n = Math.min(outCap, encoded.length);
        new Uint8Array(getMemory().buffer, outPtr, n).set(encoded.subarray(0, n));
        return n;
      } catch {
        return -1;
      }
    },
    wasi_gui_storage_set(keyPtr, keyLen, valPtr, valLen) {
      const key = readUTF8(keyPtr, keyLen);
      const val = readUTF8(valPtr, valLen);
      try {
        if (persistence) persistence.setStorage(key, val);
        else localStorage.setItem(key, val);
      } catch {}
    },
    wasi_gui_log(level, ptr, len) {
      const msg = readUTF8(ptr, len);
      // Route Swift protocol/session logs to warn/log so console.error stays strictly for
      // genuine browser/JS/WebGL/WASM errors.
      if (level >= 3) console.warn('[AfterTalk]', msg);
      else console.log('[AfterTalk]', msg);
    },
  };
}

function createEtherTalkImports({ onEthTx, getMemory, onWakeRenderer }) {
  return {
    aftertalk_eth_tx(framePtr, frameLen) {
      if (!framePtr || frameLen < 14 || !onEthTx) return;
      // Copy out of WASM linear memory and dispatch asynchronously so the switch
      // never re-enters WASM synchronously inside an import call.
      const copy = new Uint8Array(getMemory().buffer, framePtr, frameLen).slice();
      onWakeRenderer?.();
      queueMicrotask(() => onEthTx(copy));
    },
  };
}

function createFSAccessImports({ fsBridge, getMemory, getExports, readUTF8, withWasmBytes }) {
  return {
    wasi_fs_is_supported() {
      return fsBridge.supported ? 1 : 0;
    },
    wasi_fs_request(reqId, opPtr, opLen, jsonPtr, jsonLen, payloadPtr, payloadLen) {
      const op = readUTF8(opPtr, opLen);
      const jsonStr = readUTF8(jsonPtr, jsonLen);
      const payload = (payloadPtr && payloadLen > 0)
        ? new Uint8Array(getMemory().buffer, payloadPtr, payloadLen).slice()
        : new Uint8Array(0);
      let params = {};
      if (jsonStr) {
        try { params = JSON.parse(jsonStr); } catch { params = {}; }
      }

      const complete = (statusCode, respJsonObj, respPayload) => {
        const exp = getExports();
        if (typeof exp?.wasi_fs_complete !== 'function') return;
        const jsonBytes = encoder.encode(JSON.stringify(respJsonObj || {}));
        const binBytes = respPayload instanceof Uint8Array ? respPayload : new Uint8Array(0);
        withWasmBytes(jsonBytes, (jPtr, jLen) => {
          if (binBytes.byteLength > 0) {
            withWasmBytes(binBytes, (pPtr, pLen) => {
              exp.wasi_fs_complete(reqId >>> 0, statusCode, jPtr, jLen, pPtr, pLen);
            });
          } else {
            exp.wasi_fs_complete(reqId >>> 0, statusCode, jPtr, jLen, 0, 0);
          }
        });
      };

      // Invoke `dispatchWasmRequest` immediately so `window.showDirectoryPicker()` runs
      // within Chromium's transient user activation stack; Promise `.then`/`.catch`
      // guarantees `wasi_fs_complete` never re-enters WASM synchronously.
      let promise;
      try {
        promise = fsBridge.dispatchWasmRequest(op, params, payload);
      } catch (syncErr) {
        promise = Promise.reject(syncErr);
      }
      promise.then(
        (res) => complete(0, res?.json || {}, res?.payload || new Uint8Array(0)),
        (err) => complete(1, { code: err?.code || 'MISC', message: String(err?.message || err) }, new Uint8Array(0)),
      );
    },
  };
}

function createAnaAudioImports({ anaAudioBridge, getMemory }) {
  return {
    aftertalk_ana_audio_start_capture(requestId, sampleRateHz, frameSamples) {
      return anaAudioBridge.startCapture(requestId, sampleRateHz, frameSamples);
    },
    aftertalk_ana_audio_stop_capture() {
      anaAudioBridge.stopCapture();
    },
    aftertalk_ana_audio_start_playback(sampleRateHz) {
      return anaAudioBridge.startPlayback(sampleRateHz);
    },
    aftertalk_ana_audio_tx_pcm(pcmPtr, byteLen, sampleRateHz) {
      if (!pcmPtr || byteLen <= 0) return;
      const copy = new Uint8Array(getMemory().buffer, pcmPtr, byteLen).slice();
      anaAudioBridge.enqueuePlaybackPCM(copy, sampleRateHz);
    },
    aftertalk_ana_audio_stop_playback() {
      anaAudioBridge.stopPlayback();
    },
  };
}

function createVNetImports({ vnetRouter, getMemory, getExports, readUTF8, withWasmBytes }) {
  return {
    aftertalk_vnet_tcp_listen(port) {
      if (!vnetRouter) return -1;
      const listenerId = vnetRouter.listenTcp(port, (conn) => {
        conn.onData = (bytes) => {
          const exp = getExports();
          if (!exp?.aftertalk_vnet_on_tcp_data) return;
          const copy = bytes.slice();
          queueMicrotask(() => {
            withWasmBytes(copy, (dPtr, dLen) => {
              exp.aftertalk_vnet_on_tcp_data(conn.id, dPtr, dLen);
            });
          });
        };
        conn.onClose = (isError) => {
          const exp = getExports();
          if (!exp?.aftertalk_vnet_on_tcp_close) return;
          queueMicrotask(() => {
            exp.aftertalk_vnet_on_tcp_close(conn.id, isError ? 1 : 0);
          });
        };
        const exp = getExports();
        if (exp?.aftertalk_vnet_on_tcp_accept) {
          const hostBytes = encoder.encode(conn.remoteIpStr || '10.0.2.x');
          const rPort = conn.remotePort || 0;
          queueMicrotask(() => {
            withWasmBytes(hostBytes, (hPtr, hLen) => {
              exp.aftertalk_vnet_on_tcp_accept(listenerId, conn.id, hPtr, hLen, rPort);
            });
          });
        }
      });
      return listenerId;
    },
    aftertalk_vnet_tcp_unlisten(listenerId) {
      vnetRouter?.unlistenTcp(listenerId);
    },
    aftertalk_vnet_tcp_connect(hostPtr, hostLen, port) {
      if (!vnetRouter) return -1;
      const host = readUTF8(hostPtr, hostLen);
      let connId = -1;
      connId = vnetRouter.connectTcp(host, port, {
        onConnect: (ok) => {
          const exp = getExports();
          if (!exp?.aftertalk_vnet_on_tcp_connected) return;
          const id = connId;
          queueMicrotask(() => exp.aftertalk_vnet_on_tcp_connected(id, ok ? 1 : 0));
        },
        onData: (bytes) => {
          const exp = getExports();
          if (!exp?.aftertalk_vnet_on_tcp_data) return;
          const id = connId;
          const copy = bytes.slice();
          queueMicrotask(() => {
            withWasmBytes(copy, (dPtr, dLen) => {
              exp.aftertalk_vnet_on_tcp_data(id, dPtr, dLen);
            });
          });
        },
        onClose: (isError) => {
          const exp = getExports();
          if (!exp?.aftertalk_vnet_on_tcp_close) return;
          const id = connId;
          queueMicrotask(() => exp.aftertalk_vnet_on_tcp_close(id, isError ? 1 : 0));
        },
      });
      return connId;
    },
    aftertalk_vnet_tcp_send(connId, dataPtr, dataLen) {
      if (!vnetRouter || !dataPtr || dataLen <= 0) return -1;
      const copy = new Uint8Array(getMemory().buffer, dataPtr, dataLen).slice();
      queueMicrotask(() => vnetRouter.sendTcp(connId, copy));
      return dataLen;
    },
    aftertalk_vnet_tcp_close(connId) {
      if (!vnetRouter) return;
      queueMicrotask(() => vnetRouter.closeTcp(connId));
    },
    aftertalk_vnet_udp_open(port, mcastPtr, mcastLen) {
      if (!vnetRouter) return -1;
      const rawGroups = readUTF8(mcastPtr, mcastLen);
      const multicastGroups = rawGroups ? rawGroups.split(',').map((s) => s.trim()).filter(Boolean) : [];
      let sockId = -1;
      sockId = vnetRouter.openUdp({
        port,
        multicastGroups,
        onDatagram: ({ srcIp, srcPort, data }) => {
          const exp = getExports();
          if (!exp?.aftertalk_vnet_on_udp_data) return;
          const id = sockId;
          const hostBytes = encoder.encode(srcIp || '0.0.0.0');
          const copy = data.slice();
          queueMicrotask(() => {
            withWasmBytes(hostBytes, (hPtr, hLen) => {
              withWasmBytes(copy, (dPtr, dLen) => {
                exp.aftertalk_vnet_on_udp_data(id, hPtr, hLen, srcPort || 0, dPtr, dLen);
              });
            });
          });
        },
      });
      return sockId;
    },
    aftertalk_vnet_udp_send(sockId, hostPtr, hostLen, port, dataPtr, dataLen) {
      if (!vnetRouter) return -1;
      const host = readUTF8(hostPtr, hostLen);
      const copy = dataPtr && dataLen > 0 ? new Uint8Array(getMemory().buffer, dataPtr, dataLen).slice() : new Uint8Array(0);
      queueMicrotask(() => vnetRouter.sendUdp(sockId, host, port, copy));
      return copy.byteLength;
    },
    aftertalk_vnet_udp_close(sockId) {
      vnetRouter?.closeUdp(sockId);
    },
    aftertalk_vnet_macip_register(ipPtr, ipLen) {
      if (!vnetRouter) return -1;
      const ip = readUTF8(ipPtr, ipLen);
      const ok = vnetRouter.registerMacIPHost(ip, (rawIpPacket) => {
        const exp = getExports();
        if (!exp?.aftertalk_vnet_on_macip_rx) return;
        const copy = rawIpPacket.slice();
        queueMicrotask(() => {
          withWasmBytes(copy, (pPtr, pLen) => {
            exp.aftertalk_vnet_on_macip_rx(pPtr, pLen);
          });
        });
      });
      return ok ? 0 : -1;
    },
    aftertalk_vnet_macip_unregister(ipPtr, ipLen) {
      if (!vnetRouter) return;
      const ip = readUTF8(ipPtr, ipLen);
      vnetRouter.unregisterMacIPHost(ip);
    },
    aftertalk_vnet_macip_tx(pktPtr, pktLen) {
      if (!vnetRouter || !pktPtr || pktLen < 20) return -1;
      const copy = new Uint8Array(getMemory().buffer, pktPtr, pktLen).slice();
      queueMicrotask(() => vnetRouter.injectRawIPv4(copy));
      return pktLen;
    },
    aftertalk_vnet_http_fetch(reqId, methodPtr, methodLen, urlPtr, urlLen, typePtr, typeLen, bodyPtr, bodyLen) {
      const method = readUTF8(methodPtr, methodLen) || 'GET';
      const url = readUTF8(urlPtr, urlLen);
      if (!url) return -1;
      const init = { method, mode: 'cors', credentials: 'omit' };
      // fetch() refuses a body on GET and HEAD.
      if (bodyLen > 0 && method !== 'GET' && method !== 'HEAD') {
        init.body = new Uint8Array(getMemory().buffer, bodyPtr, bodyLen).slice();
        const contentType = readUTF8(typePtr, typeLen);
        if (contentType) init.headers = { 'Content-Type': contentType };
      }
      (async () => {
        try {
          const res = await fetch(url, init);
          const ct = res.headers.get('content-type') || 'text/html; charset=utf-8';
          const body = await readBodyUpTo(res, MAX_FETCH_BODY_BYTES);
          const ctBytes = encoder.encode(ct);
          const errBytes = new Uint8Array(0);
          withWasmBytes(ctBytes, (cPtr, cLen) => {
            withWasmBytes(body, (bPtr, bLen) => {
              withWasmBytes(errBytes, (ePtr, eLen) => {
                getExports()?.aftertalk_vnet_on_http_fetch_done?.(reqId, res.status, cPtr, cLen, bPtr, bLen, ePtr, eLen);
              });
            });
          });
        } catch (err) {
          const ctBytes = encoder.encode('text/plain');
          const empty = new Uint8Array(0);
          const errBytes = encoder.encode(String(err?.message || err || 'Fetch failed'));
          withWasmBytes(ctBytes, (cPtr, cLen) => {
            withWasmBytes(empty, (bPtr, bLen) => {
              withWasmBytes(errBytes, (ePtr, eLen) => {
                getExports()?.aftertalk_vnet_on_http_fetch_done?.(reqId, 502, cPtr, cLen, bPtr, bLen, ePtr, eLen);
              });
            });
          });
        }
      })();
      return 0;
    },
  };
}

/** Same limit as `BrowserProxyExchange.maxBodyBytes`. */
export const MAX_FETCH_BODY_BYTES = 16 * 1024 * 1024;

/** Reads the body of a `Response`, and stops the download when it has more than `limit` bytes. */
export async function readBodyUpTo(response, limit) {
  if (!response.body) return new Uint8Array(0);
  const reader = response.body.getReader();
  const chunks = [];
  let total = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    total += value.byteLength;
    if (total > limit) {
      reader.cancel().catch(() => {});
      throw new Error(`The page or file is larger than ${Math.floor(limit / (1024 * 1024))} MB.`);
    }
    chunks.push(value);
  }
  const body = new Uint8Array(total);
  let offset = 0;
  for (const chunk of chunks) {
    body.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return body;
}

function createP2PImports({ p2pBridge, getMemory, readUTF8 }) {
  return {
    aftertalk_p2p_start(cfgPtr, cfgLen) {
      if (!p2pBridge) return;
      const raw = readUTF8(cfgPtr, cfgLen);
      let cfg = {};
      try { cfg = raw ? JSON.parse(raw) : {}; } catch { cfg = {}; }
      queueMicrotask(() => p2pBridge.start(cfg));
    },
    aftertalk_p2p_update_config(cfgPtr, cfgLen) {
      if (!p2pBridge) return;
      const raw = readUTF8(cfgPtr, cfgLen);
      let cfg = {};
      try { cfg = raw ? JSON.parse(raw) : {}; } catch { cfg = {}; }
      queueMicrotask(() => p2pBridge.updateConfig(cfg));
    },
    aftertalk_p2p_stop() {
      if (!p2pBridge) return;
      queueMicrotask(() => p2pBridge.stop());
    },
    aftertalk_p2p_action(actionPtr, actionLen) {
      if (!p2pBridge) return;
      const raw = readUTF8(actionPtr, actionLen);
      let action = null;
      try { action = raw ? JSON.parse(raw) : null; } catch { action = null; }
      if (!action) return;
      queueMicrotask(() => {
        p2pBridge.handleAction(action).catch((err) => {
          console.warn('[AfterTalk P2P] Action error:', err);
        });
      });
    },
    aftertalk_p2p_accept_signal(codePtr, codeLen) {
      if (!p2pBridge) return;
      const code = readUTF8(codePtr, codeLen);
      queueMicrotask(() => {
        p2pBridge.acceptWebRTCSignal(code).catch((err) => {
          console.warn('[AfterTalk P2P] Signal error:', err);
        });
      });
    },
    aftertalk_p2p_send_ddp(peerIdPtr, peerIdLen, dataPtr, dataLen) {
      if (!p2pBridge || !dataPtr || dataLen < 13) return;
      const peerId = readUTF8(peerIdPtr, peerIdLen);
      if (!peerId) return;
      const copy = new Uint8Array(getMemory().buffer, dataPtr, dataLen).slice();
      queueMicrotask(() => p2pBridge.sendPeerDDP(peerId, copy));
    },
    aftertalk_p2p_send_ctrl(peerIdPtr, peerIdLen, dataPtr, dataLen) {
      if (!p2pBridge || !dataPtr || dataLen <= 0) return;
      const peerId = readUTF8(peerIdPtr, peerIdLen);
      if (!peerId) return;
      const copy = new Uint8Array(getMemory().buffer, dataPtr, dataLen).slice();
      queueMicrotask(() => p2pBridge.sendPeerControl(peerId, copy));
    },
  };
}

function createPrintImports({ onPrintJobReceived, onPrintJobOpen, getMemory, readUTF8 }) {
  return {
    aftertalk_print_job_received(metaPtr, metaLen, dataPtr, dataLen) {
      if (!onPrintJobReceived) return;
      const metaText = readUTF8(metaPtr, metaLen);
      const dataCopy = dataPtr && dataLen > 0
        ? new Uint8Array(getMemory().buffer, dataPtr, dataLen).slice()
        : new Uint8Array(0);
      let meta = {};
      try {
        meta = metaText ? JSON.parse(metaText) : {};
      } catch (err) {
        console.warn('[AfterTalk] Invalid print job metadata JSON:', err);
      }
      queueMicrotask(() => onPrintJobReceived(meta, dataCopy));
    },
    aftertalk_print_job_open(jobIDPtr, jobIDLen, download) {
      if (!onPrintJobOpen) return;
      const jobID = readUTF8(jobIDPtr, jobIDLen);
      if (!jobID) return;
      queueMicrotask(() => onPrintJobOpen(jobID, { download: download !== 0 }));
    },
  };
}

function createYoreFSImports({ onYoreFSMount, onYoreFSUnmount, onYoreFSReveal, getExports, readUTF8, withWasmBytes }) {
  return {
    aftertalk_yorefs_mount(reqId, jsonPtr, jsonLen) {
      const id = reqId >>> 0;
      const jsonStr = readUTF8(jsonPtr, jsonLen);
      let req = {};
      try {
        req = jsonStr ? JSON.parse(jsonStr) : {};
      } catch {
        req = {};
      }
      if (!onYoreFSMount) {
        queueMicrotask(() => {
          const msgBytes = encoder.encode('Volumes cannot be mounted here.');
          withWasmBytes(msgBytes, (mPtr, mLen) => {
            getExports()?.aftertalk_yorefs_mount_complete?.(id, 0, mPtr, mLen);
          });
        });
        return;
      }
      queueMicrotask(() => {
        Promise.resolve()
          .then(() => onYoreFSMount(id, req))
          .catch((err) => {
            const msgBytes = encoder.encode(String(err?.message || err));
            withWasmBytes(msgBytes, (mPtr, mLen) => {
              getExports()?.aftertalk_yorefs_mount_complete?.(id, 0, mPtr, mLen);
            });
          });
      });
    },
    aftertalk_yorefs_unmount(pathPtr, pathLen) {
      const mountPath = readUTF8(pathPtr, pathLen);
      if (!mountPath || !onYoreFSUnmount) return;
      queueMicrotask(() => {
        Promise.resolve(onYoreFSUnmount(mountPath)).catch((err) => {
          console.warn('[AfterTalk YoreFS] Unmount error:', err);
        });
      });
    },
    aftertalk_yorefs_reveal(pathPtr, pathLen) {
      const mountPath = readUTF8(pathPtr, pathLen);
      if (!mountPath || !onYoreFSReveal) return;
      queueMicrotask(() => {
        Promise.resolve(onYoreFSReveal(mountPath)).catch((err) => {
          console.warn('[AfterTalk YoreFS] Reveal error:', err);
        });
      });
    },
  };
}

function createVfsXattrImports({ wasi, getMemory, readUTF8 }) {
  return {
    aftertalk_vfs_getxattr(pathPtr, pathLen, namePtr, nameLen, outPtr, outCap) {
      if (!wasi || outCap < 0) return -1;
      const path = readUTF8(pathPtr, pathLen);
      const name = readUTF8(namePtr, nameLen);
      if (!path || !name) return -1;
      const val = wasi.getXattr(path, name);
      if (val === null) return -1;
      if (outCap === 0) return val.byteLength;
      if (!outPtr) return -1;
      const n = Math.min(outCap, val.byteLength);
      if (n > 0) {
        new Uint8Array(getMemory().buffer, outPtr, n).set(val.subarray(0, n));
      }
      return n;
    },
    aftertalk_vfs_setxattr(pathPtr, pathLen, namePtr, nameLen, valPtr, valLen) {
      if (!wasi || valLen < 0) return -1;
      const path = readUTF8(pathPtr, pathLen);
      const name = readUTF8(namePtr, nameLen);
      if (!path || !name) return -1;
      const bytes = (valPtr && valLen > 0)
        ? new Uint8Array(getMemory().buffer, valPtr, valLen).slice()
        : new Uint8Array(0);
      return wasi.setXattr(path, name, bytes) ? 0 : -1;
    },
    aftertalk_vfs_removexattr(pathPtr, pathLen, namePtr, nameLen) {
      if (!wasi) return -1;
      const path = readUTF8(pathPtr, pathLen);
      const name = readUTF8(namePtr, nameLen);
      if (!path || !name) return -1;
      return wasi.removeXattr(path, name) ? 0 : -1;
    },
    aftertalk_vfs_listxattr(pathPtr, pathLen, outPtr, outCap) {
      if (!wasi || outCap < 0) return -1;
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
      new Uint8Array(getMemory().buffer, outPtr, n).set(flat.subarray(0, n));
      return n;
    },
  };
}

function createWebSerialImports({ webSerial, getMemory, getExports, withWasmBytes }) {
  return {
    aftertalk_serial_is_supported() {
      return (webSerial ? webSerial.isSupported() : isWebSerialSupported()) ? 1 : 0;
    },
    aftertalk_serial_open(baudRate, hardwareFlowControl) {
      if (!webSerial || !webSerial.isSupported()) return 0;
      const sendResult = (ok, text) => {
        const exp = getExports();
        if (typeof exp?.aftertalk_serial_open_result !== 'function') return;
        const msgBytes = encoder.encode(String(text || ''));
        withWasmBytes(msgBytes, (ptr, len) => {
          exp.aftertalk_serial_open_result(ok ? 1 : 0, ptr, len);
        });
      };
      // Invoke `openArap` immediately so `navigator.serial.requestPort()` executes
      // within Chromium's transient user-gesture activation from the Start click.
      Promise.resolve()
        .then(() => webSerial.openArap({
          baudRate: baudRate > 0 ? baudRate : 57600,
          hardwareFlowControl: hardwareFlowControl !== 0,
        }))
        .then((opened) => sendResult(true, opened?.label || `WebSerial (${baudRate} bps)`))
        .catch((err) => sendResult(false, err?.message || 'WebSerial port selection cancelled.'));
      return 1;
    },
    aftertalk_serial_tx(dataPtr, dataLen) {
      if (!dataPtr || dataLen <= 0 || !webSerial) return;
      const copy = new Uint8Array(getMemory().buffer, dataPtr, dataLen).slice();
      queueMicrotask(() => {
        webSerial.writeArap(copy).catch(() => {});
      });
    },
    aftertalk_serial_close() {
      if (!webSerial) return;
      queueMicrotask(() => {
        webSerial.closeArap('Closed by AfterTalk').catch(() => {});
      });
    },
    aftertalk_tashtalk_open(baudRate) {
      if (!webSerial || !webSerial.isSupported()) return 0;
      const sendResult = (ok, text) => {
        const exp = getExports();
        if (typeof exp?.aftertalk_tashtalk_open_result !== 'function') return;
        const msgBytes = encoder.encode(String(text || ''));
        withWasmBytes(msgBytes, (ptr, len) => {
          exp.aftertalk_tashtalk_open_result(ok ? 1 : 0, ptr, len);
        });
      };
      Promise.resolve()
        .then(() => webSerial.openTashTalk({
          baudRate: baudRate > 0 ? baudRate : 1000000,
        }))
        .then((opened) => sendResult(true, opened?.label || 'TashTalk WebSerial'))
        .catch((err) => sendResult(false, err?.message || 'TashTalk WebSerial selection cancelled.'));
      return 1;
    },
    aftertalk_tashtalk_close() {
      if (!webSerial) return;
      queueMicrotask(() => {
        webSerial.closeTashTalk('Closed by AfterTalk').catch(() => {});
      });
    },
  };
}

function createRemoteAdminImports({ onAdminConnectLAN, onAdminConnectP2P, onAdminBrowsePath, onAdminDisconnect, readUTF8 }) {
  return {
    aftertalk_admin_connect_lan(urlPtr, urlLen, fpPtr, fpLen, keyPtr, keyLen) {
      if (typeof onAdminConnectLAN === 'function') {
        const url = readUTF8(urlPtr, urlLen);
        const tlsFingerprint = readUTF8(fpPtr, fpLen);
        const adminKey = readUTF8(keyPtr, keyLen);
        return onAdminConnectLAN({ url, tlsFingerprint, adminKey }) ? 1 : 0;
      }
      return 0;
    },
    aftertalk_admin_connect_p2p(keyPtr, keyLen, peerPtr, peerLen) {
      if (typeof onAdminConnectP2P === 'function') {
        const adminKey = readUTF8(keyPtr, keyLen);
        const daemonPeerID = readUTF8(peerPtr, peerLen);
        return onAdminConnectP2P({ adminKey, daemonPeerID }) ? 1 : 0;
      }
      return 0;
    },
    aftertalk_admin_browse_path(pathPtr, pathLen) {
      if (typeof onAdminBrowsePath === 'function') {
        const pathStr = readUTF8(pathPtr, pathLen);
        return onAdminBrowsePath(pathStr) ? 1 : 0;
      }
      return 0;
    },
    aftertalk_admin_disconnect() {
      if (typeof onAdminDisconnect === 'function') {
        onAdminDisconnect();
      }
    },
  };
}

/**
 * Boots `AfterTalkGUI.wasm` inside `container`/`canvas` (optionally as a full-viewport
 * transparent desktop overlay with hit-tested pointer pass-through) and connects its
 * virtual EtherTalk Phase 2 NIC (`aftertalk_eth_tx` / `aftertalk_eth_rx`) to the switch.
 */
export async function startAfterTalkHost({
  canvas,
  container,
  wasmUrl = './AfterTalkGUI.wasm',
  assetRoot = './assets/',
  lanMode = true,
  autoStartP2P = true,
  transparent = true,
  persistence = null,
  fsAccessBridge = null,
  vnetRouter = null,
  p2pBridge = null,
  webSerial = null,
  onEthTx,
  onPrintJobReceived,
  onPrintJobOpen,
  onAdminConnectLAN,
  onAdminConnectP2P,
  onAdminBrowsePath,
  onAdminDisconnect,
  onYoreFSMount,
  onYoreFSUnmount,
  onYoreFSReveal,
  onStatus,
  isFocused = () => true,
  onFocusRequest,
  enableWebMCP = true,
  initialAfterTalkSize = null,
}) {
  const renderer = new WebGL2ImGuiRenderer(canvas, { transparent });
  const audioPlayer = new BrowserAudioPlayer();
  const wasi = createWasiShim();
  const fsBridge = fsAccessBridge || new FileSystemAccessBridge();

  // Hydrate persisted WASI VFS (UserDefaults plist, P2P NodeIdentity, TrustStore,
  // SavedServerStore, AfterTalk Shared volume) BEFORE instantiating AfterTalkGUI.wasm.
  if (persistence) {
    onStatus?.('Restoring saved AfterTalk data...');
    await persistence.hydrateVfs(wasi);
  }

  // On a fresh profile with no persisted UserDefaults plist yet, seed a responsive
  // initial AfterTalk window size so the 3-window auto-boot layout fits cleanly
  // without overlapping System 7.5.5 or System 6.0.8 on shorter/narrower screens.
  if (
    initialAfterTalkSize
    && !wasi.readFile(WASI_USER_DEFAULTS_PLIST_PATH)
    && (
      initialAfterTalkSize.w !== DESKTOP_LAYOUT_CONSTANTS.AFTERTALK_DEFAULT_W
      || initialAfterTalkSize.h !== DESKTOP_LAYOUT_CONSTANTS.AFTERTALK_DEFAULT_H
    )
  ) {
    try {
      const plistXml = buildInitialAfterTalkDefaultsPlist(initialAfterTalkSize);
      wasi.writeFile(WASI_USER_DEFAULTS_PLIST_PATH, encoder.encode(plistXml));
    } catch {
      // Non-fatal: live window-rect layout will still avoid overlap.
    }
  }

  if (persistence) {
    wasi.setMutationObserver((ev) => persistence.recordVfsMutation(ev));
  }

  let exports = null;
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

  const anaAudioBridge = new WebAudioANABridge({
    onCapturePCM(pcmBytes) {
      if (!exports?.aftertalk_ana_audio_rx_pcm || !pcmBytes?.byteLength) return;
      withWasmBytes(pcmBytes, (ptr, len) => {
        exports.aftertalk_ana_audio_rx_pcm(ptr, len);
      });
    },
    onCaptureState(requestId, state, errMsg) {
      if (!exports?.aftertalk_ana_audio_capture_state) return;
      const msgBytes = errMsg ? encoder.encode(errMsg) : new Uint8Array(0);
      if (msgBytes.byteLength > 0) {
        withWasmBytes(msgBytes, (ptr, len) => {
          exports.aftertalk_ana_audio_capture_state(requestId, state, ptr, len);
        });
      } else {
        exports.aftertalk_ana_audio_capture_state(requestId, state, 0, 0);
      }
    },
  });

  let wakeRendererFn = null;

  const importCtx = {
    renderer,
    audioPlayer,
    persistence,
    wasi,
    fsBridge,
    anaAudioBridge,
    vnetRouter,
    p2pBridge,
    webSerial,
    onEthTx,
    onPrintJobReceived,
    onPrintJobOpen,
    onYoreFSMount,
    onYoreFSUnmount,
    onYoreFSReveal,
    onAdminConnectLAN,
    onAdminConnectP2P,
    onAdminBrowsePath,
    onAdminDisconnect,
    onWakeRenderer: () => wakeRendererFn?.(),
    getMemory: () => memory,
    getExports: () => exports,
    readUTF8,
    withWasmBytes,
  };

  const aftertalkGuiImports = Object.assign(
    {},
    createCoreGuiImports(importCtx),
    createEtherTalkImports(importCtx),
    createFSAccessImports(importCtx),
    createAnaAudioImports(importCtx),
    createVNetImports(importCtx),
    createP2PImports(importCtx),
    createPrintImports(importCtx),
    createYoreFSImports(importCtx),
    createWebSerialImports(importCtx),
    createVfsXattrImports(importCtx),
    createRemoteAdminImports(importCtx),
  );

  onStatus?.('Downloading & compiling AfterTalk WebAssembly module...');
  const [assets, wasmResponse] = await Promise.all([
    fetchAssets(assetRoot, onStatus),
    fetch(wasmUrl),
  ]);
  if (!wasmResponse.ok) {
    throw new Error(`Failed to fetch ${wasmUrl} (HTTP ${wasmResponse.status})`);
  }

  onStatus?.('Instantiating Swift + Dear ImGui + EtherTalk Phase 2 stack...');
  const importObject = {
    wasi_snapshot_preview1: wasi.imports,
    aftertalk_gui: aftertalkGuiImports,
  };

  let instantiated;
  if (typeof WebAssembly.instantiateStreaming === 'function') {
    try {
      instantiated = await WebAssembly.instantiateStreaming(wasmResponse.clone(), importObject);
    } catch {
      instantiated = await WebAssembly.instantiate(await wasmResponse.arrayBuffer(), importObject);
    }
  } else {
    instantiated = await WebAssembly.instantiate(await wasmResponse.arrayBuffer(), importObject);
  }

  exports = instantiated.instance.exports;
  memory = exports.memory;
  wasi.setMemory(memory);

  if (typeof exports._initialize === 'function') {
    exports._initialize();
  }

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

  if (typeof exports.wasi_gui_set_lan_mode === 'function') {
    exports.wasi_gui_set_lan_mode(lanMode ? 1 : 0);
  }
  if (typeof exports.wasi_gui_set_p2p_autostart === 'function') {
    exports.wasi_gui_set_p2p_autostart(autoStartP2P ? 1 : 0);
  }
  if (p2pBridge?.identity && typeof exports.aftertalk_p2p_set_identity === 'function') {
    // The keys stay with the page, which signs and encrypts.
    const idPayload = encoder.encode(JSON.stringify({ peerID: p2pBridge.identity.peerID }));
    withWasmBytes(idPayload, (ptr, len) => {
      exports.aftertalk_p2p_set_identity(ptr, len);
    });
  }

  // Push browser P2P state & inbox updates into WASI `P2PManager`.
  function pushP2PSnapshot(snap) {
    if (!exports?.aftertalk_p2p_on_state_json || !snap) return;
    const jsonBytes = encoder.encode(JSON.stringify(snap));
    queueMicrotask(() => {
      withWasmBytes(jsonBytes, (ptr, len) => {
        exports.aftertalk_p2p_on_state_json(ptr, len);
      });
    });
  }
  function pushP2PInboxMessage(msg) {
    if (!exports?.aftertalk_p2p_on_inbox_json || !msg) return;
    const jsonBytes = encoder.encode(JSON.stringify(msg));
    queueMicrotask(() => {
      withWasmBytes(jsonBytes, (ptr, len) => {
        exports.aftertalk_p2p_on_inbox_json(ptr, len);
      });
    });
  }
  if (p2pBridge) {
    if (
      typeof exports.aftertalk_p2p_on_ddp_rx === 'function'
      && typeof exports.aftertalk_p2p_on_ctrl_rx === 'function'
      && typeof p2pBridge.enableRoutedLinkMode === 'function'
    ) {
      p2pBridge.enableRoutedLinkMode({
        onPeerDDP: (peerId, bytes) => {
          if (!bytes || bytes.byteLength < 13) return;
          const idBytes = encoder.encode(String(peerId || ''));
          const copy = bytes.slice();
          queueMicrotask(() => {
            withWasmBytes(idBytes, (iPtr, iLen) => {
              withWasmBytes(copy, (dPtr, dLen) => {
                exports.aftertalk_p2p_on_ddp_rx(iPtr, iLen, dPtr, dLen);
              });
            });
            wakeRendererFn?.();
          });
        },
        onPeerControl: (peerId, bytes) => {
          if (!bytes || bytes.byteLength === 0) return;
          const idBytes = encoder.encode(String(peerId || ''));
          const copy = bytes.slice();
          queueMicrotask(() => {
            withWasmBytes(idBytes, (iPtr, iLen) => {
              withWasmBytes(copy, (dPtr, dLen) => {
                exports.aftertalk_p2p_on_ctrl_rx(iPtr, iLen, dPtr, dLen);
              });
            });
            wakeRendererFn?.();
          });
        },
      });
    }
    const prevHandler = p2pBridge.onEvent;
    p2pBridge.onEvent = (ev) => {
      prevHandler?.(ev);
      pushP2PSnapshot(ev?.snapshot ?? p2pBridge.snapshot());
      if (ev?.type === 'peer_connected') {
        queueMicrotask(() => exports.aftertalk_trigger_nbp_refresh?.());
      }
    };
    const prevInbox = p2pBridge.onInboxMessage;
    p2pBridge.onInboxMessage = (msg) => {
      prevInbox?.(msg);
      pushP2PInboxMessage(msg);
    };
  }

  let logicalWidth = 720;
  let logicalHeight = 560;
  let dpr = Math.max(1, Math.min(3, window.devicePixelRatio || 1));

  function syncCanvasSize() {
    const rect = container.getBoundingClientRect();
    logicalWidth = Math.max(320, Math.round(rect.width) || 720);
    logicalHeight = Math.max(240, Math.round(rect.height) || 560);
    dpr = Math.max(1, Math.min(3, window.devicePixelRatio || 1));
    canvas.width = Math.round(logicalWidth * dpr);
    canvas.height = Math.round(logicalHeight * dpr);
    canvas.style.width = `${logicalWidth}px`;
    canvas.style.height = `${logicalHeight}px`;
  }
  syncCanvasSize();
  const resizeObserver = new ResizeObserver(syncCanvasSize);
  resizeObserver.observe(container);

  const darkQuery = window.matchMedia?.('(prefers-color-scheme: dark)');
  const isMacOS = /Mac|iPhone|iPad/i.test(navigator.platform || navigator.userAgent);
  exports.wasi_gui_init(logicalWidth, logicalHeight, dpr, darkQuery?.matches ? 1 : 0, isMacOS ? 1 : 0);

  // Seamless pointer hit-testing & pass-through for transparent desktop overlay mode.
  // Empty transparent pixels get `pointer-events: none` so clicks/hovers pass natively
  // through to Classic Mac emulator windows and desktop icons underneath.
  const updateModifiers = (e) => {
    exports.wasi_gui_mod(e.ctrlKey ? 1 : 0, e.shiftKey ? 1 : 0, e.altKey ? 1 : 0, e.metaKey ? 1 : 0);
  };
  const mapMouseButton = (btn) => (btn === 0 ? 0 : btn === 2 ? 1 : btn === 1 ? 2 : -1);

  let isPointerDownOnCanvas = false;
  let lastPointerEvents = transparent ? 'none' : 'auto';
  canvas.style.pointerEvents = lastPointerEvents;

  function hitTestLocal(x, y) {
    if (!transparent) return true;
    if (isPointerDownOnCanvas) return true;
    if (x < 0 || y < 0 || x > logicalWidth || y > logicalHeight) return false;
    return typeof exports.aftertalk_hit_test === 'function'
      ? exports.aftertalk_hit_test(x, y) !== 0
      : true;
  }

  function syncPointerPassThrough(clientX, clientY, target) {
    const rect = canvas.getBoundingClientRect();
    const x = clientX - rect.left;
    const y = clientY - rect.top;

    if (isPointerDownOnCanvas) {
      if (lastPointerEvents !== 'auto') {
        lastPointerEvents = 'auto';
        canvas.style.pointerEvents = 'auto';
      }
      exports.wasi_gui_mouse_pos(x, y);
      return true;
    }

    const hit = hitTestLocal(x, y);
    const desired = hit ? 'auto' : 'none';
    if (desired !== lastPointerEvents) {
      lastPointerEvents = desired;
      canvas.style.pointerEvents = desired;
    }

    // Only forward hover coordinates to ImGui when pointer is over the canvas itself
    // (or uncovered stage space hitting an AfterTalk window), never when covered by
    // any DOM surface (emulator/terminal windows, taskbar, popovers, menus, banners, modals).
    const coveredByChrome = target && typeof target.closest === 'function'
      && Boolean(target.closest('[data-dom-surface]'));
    if (hit && !coveredByChrome) {
      exports.wasi_gui_mouse_pos(x, y);
    } else {
      exports.wasi_gui_mouse_pos(-10000, -10000);
    }
    return hit;
  }

  window.addEventListener('pointermove', (e) => {
    syncPointerPassThrough(e.clientX, e.clientY, e.target);
  });

  canvas.addEventListener('pointerdown', (e) => {
    const rect = canvas.getBoundingClientRect();
    const x = e.clientX - rect.left;
    const y = e.clientY - rect.top;
    if (transparent && !hitTestLocal(x, y)) {
      // Defensive pass-through if a click lands on transparent pixels before a move event.
      lastPointerEvents = 'none';
      canvas.style.pointerEvents = 'none';
      return;
    }
    onFocusRequest?.();
    canvas.focus({ preventScroll: true });
    exports.wasi_gui_mouse_pos(x, y);
    updateModifiers(e);
    const b = mapMouseButton(e.button);
    if (b >= 0) {
      isPointerDownOnCanvas = true;
      canvas.setPointerCapture?.(e.pointerId);
      exports.wasi_gui_mouse_button(b, 1);
    }
  });

  window.addEventListener('pointerup', (e) => {
    if (!isPointerDownOnCanvas && transparent) return;
    updateModifiers(e);
    const b = mapMouseButton(e.button);
    if (b >= 0) exports.wasi_gui_mouse_button(b, 0);
    isPointerDownOnCanvas = false;
    syncPointerPassThrough(e.clientX, e.clientY, e.target);
  });

  window.addEventListener('pointercancel', () => {
    if (!isPointerDownOnCanvas) return;
    isPointerDownOnCanvas = false;
    exports.wasi_gui_mouse_button(0, 0);
  });

  canvas.addEventListener('contextmenu', (e) => e.preventDefault());

  canvas.addEventListener('wheel', (e) => {
    e.preventDefault();
    updateModifiers(e);
    const scale = e.deltaMode === 1 ? 1.0 : (1.0 / 32.0);
    exports.wasi_gui_mouse_wheel(-e.deltaX * scale, -e.deltaY * scale);
  }, { passive: false });

  const isDomTextInputFocused = (e) => {
    const el = document.activeElement || e?.target;
    if (!el || typeof el.closest !== 'function') return false;
    const domSurface = el.closest('[data-dom-surface]');
    if (domSurface && domSurface.dataset.domSurface !== 'taskbar') return true;
    const tag = el.tagName;
    return tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT' || Boolean(el.isContentEditable);
  };

  window.addEventListener('keydown', async (e) => {
    if (!isFocused() || isDomTextInputFocused(e)) return;
    updateModifiers(e);
    if ((e.metaKey || e.ctrlKey) && e.code === 'KeyV' && navigator.clipboard?.readText) {
      try {
        const clip = await navigator.clipboard.readText();
        const bytes = encoder.encode(clip);
        withWasmBytes(bytes, (ptr, len) => exports.wasi_gui_set_clipboard_cache(ptr, len));
      } catch {}
    }
    const imguiKey = KEY_MAP[e.code];
    if (imguiKey) exports.wasi_gui_key(imguiKey, 1);
    if (!e.ctrlKey && !e.metaKey && !e.altKey && e.key && e.key.length === 1) {
      const bytes = encoder.encode(e.key);
      withWasmBytes(bytes, (ptr, len) => exports.wasi_gui_text(ptr, len));
    }
    if (['Tab', 'Backspace', 'ArrowUp', 'ArrowDown', 'ArrowLeft', 'ArrowRight', 'Space'].includes(e.code)) {
      e.preventDefault();
    }
  });

  window.addEventListener('keyup', (e) => {
    if (!isFocused() || isDomTextInputFocused(e)) return;
    updateModifiers(e);
    const imguiKey = KEY_MAP[e.code];
    if (imguiKey) exports.wasi_gui_key(imguiKey, 0);
  });

  // Render loop
  let lastTime = performance.now();
  let frameCount = 0;
  let lastCursor = -1;
  let lastDarkMode = null;
  let stopped = false;
  let rafId = 0;
  let inTick = false;

  function wakeRenderer() {
    if (!stopped && !inTick && !rafId) {
      rafId = requestAnimationFrame(tick);
    }
  }
  wakeRendererFn = wakeRenderer;

  function tick(now) {
    rafId = 0;
    if (stopped) return;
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
    if (!stopped && !rafId) {
      rafId = requestAnimationFrame(tick);
    }
  }
  wakeRenderer();

  const host = {
    needsAnimationFrame() {
      return Boolean(exports?.wasi_gui_needs_animation_frame?.());
    },
    receiveEthernet(frame) {
      if (!exports?.aftertalk_eth_rx || !frame || frame.byteLength < 14) return;
      withWasmBytes(frame, (ptr, len) => {
        exports.aftertalk_eth_rx(ptr, len);
      });
      wakeRenderer();
    },
    observePeerEthernet(frame) {
      if (!exports?.aftertalk_eth_rx || !frame || frame.byteLength < 14) return;
      withWasmBytes(frame, (ptr, len) => {
        exports.aftertalk_eth_rx(ptr, len);
      });
      if (exports?.wasi_gui_needs_animation_frame?.()) {
        wakeRenderer();
      }
    },
    receiveSerial(bytes) {
      if (!exports?.aftertalk_serial_rx || !bytes || bytes.byteLength === 0) return;
      const data = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes);
      withWasmBytes(data, (ptr, len) => {
        exports.aftertalk_serial_rx(ptr, len);
      });
    },
    notifySerialDisconnected(reason = 'Serial port disconnected.') {
      if (typeof exports?.aftertalk_serial_disconnected !== 'function') return;
      const bytes = encoder.encode(String(reason || ''));
      withWasmBytes(bytes, (ptr, len) => {
        exports.aftertalk_serial_disconnected(ptr, len);
      });
    },
    syncTashTalkStatus(st) {
      if (typeof exports?.aftertalk_serial_set_tashtalk_status !== 'function' || !st) return;
      const labelBytes = encoder.encode(String(st.tashtalkLabel || ''));
      withWasmBytes(labelBytes, (ptr, len) => {
        exports.aftertalk_serial_set_tashtalk_status(
          st.tashtalkPortOpen ? 1 : 0,
          Math.min(0x7fffffff, st.tashtalkRxBytes || 0),
          Math.min(0x7fffffff, st.tashtalkTxBytes || 0),
          Math.min(0x7fffffff, st.tashtalkFramesRx || 0),
          Math.min(0x7fffffff, st.tashtalkFramesTx || 0),
          ptr,
          len,
        );
      });
    },
    openARAPSettings() {
      exports.aftertalk_open_arap_settings?.();
    },
    setSystemDarkMode(isDark) {
      exports.wasi_gui_set_dark_mode?.(isDark ? 1 : 0);
    },
    setAppearanceMode(mode) {
      const code = mode === 'light' ? 1 : mode === 'dark' ? 2 : 0;
      exports.wasi_gui_set_appearance_mode(code);
    },
    flushPersistence() {
      exports.aftertalk_flush_persistence?.();
    },
    shutdownForHandoff() {
      stopped = true;
      if (rafId) {
        cancelAnimationFrame(rafId);
        rafId = 0;
      }
      try { resizeObserver.disconnect(); } catch {}
      try { audioPlayer.stop(); } catch {}
      try { anaAudioBridge.stopAll(); } catch {}
      try { exports.aftertalk_demo_shutdown?.(); } catch {}
    },
    getVfsPaths() {
      return wasi.listPaths();
    },
    get wasi() {
      return wasi;
    },
    syncYoreFSMounts(mounts) {
      if (typeof exports?.aftertalk_yorefs_sync_mounts !== 'function') return;
      const payload = (mounts || []).map((m) => ({
        path: String(m.path || ''),
        volume: String(m.volume || ''),
        server: String(m.server || ''),
        address: String(m.address || ''),
        sourceURL: String(m.sourceURL || m.path || ''),
        readOnly: Boolean(m.readOnly),
        totalBytes: Number(m.totalBytes || 0),
        freeBytes: Number(m.freeBytes || 0),
        hasRegisteredCredentials: Boolean(m.meta?.hasRegisteredCredentials),
      }));
      const jsonBytes = encoder.encode(JSON.stringify(payload));
      withWasmBytes(jsonBytes, (ptr, len) => {
        exports.aftertalk_yorefs_sync_mounts(ptr, len);
      });
    },
    completeYoreFSMount(reqId, succeeded, message = '') {
      if (typeof exports?.aftertalk_yorefs_mount_complete !== 'function') return;
      const msgBytes = encoder.encode(String(message || ''));
      withWasmBytes(msgBytes, (ptr, len) => {
        exports.aftertalk_yorefs_mount_complete(reqId >>> 0, succeeded ? 1 : 0, ptr, len);
      });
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
    setFocused(focused) {
      exports.wasi_gui_set_focused(focused ? 1 : 0);
    },
    triggerNBPRefresh() {
      exports.aftertalk_trigger_nbp_refresh?.();
    },
    triggerDiscoveryRefresh() {
      exports.aftertalk_trigger_nbp_refresh?.();
    },
    openChooser() {
      exports.aftertalk_open_chooser?.();
    },
    openPrinters() {
      exports.aftertalk_open_printers?.();
    },
    openLaserWriterUtility() {
      exports.aftertalk_open_laserwriter_utility?.();
    },
    reportPrintJobStatus(jobID, status, pdfByteCount, detail, filename) {
      if (typeof exports.aftertalk_print_job_status !== 'function') return;
      const idBytes = encoder.encode(String(jobID || ''));
      const detailBytes = encoder.encode(String(detail || ''));
      const nameBytes = encoder.encode(String(filename || ''));
      withWasmBytes(idBytes, (idPtr, idLen) => {
        withWasmBytes(detailBytes, (dPtr, dLen) => {
          withWasmBytes(nameBytes, (fPtr, fLen) => {
            exports.aftertalk_print_job_status(
              idPtr,
              idLen,
              Number(status) | 0,
              Number(pdfByteCount) | 0,
              dPtr,
              dLen,
              fPtr,
              fLen,
            );
          });
        });
      });
    },
    openMCPActivity() {
      exports.aftertalk_open_mcp_activity?.();
    },
    listMCPTools() {
      if (typeof exports.aftertalk_mcp_tools_json !== 'function') return [];
      const needed = exports.aftertalk_mcp_tools_json(0, 0);
      if (needed <= 0) return [];
      const ptr = exports.wasi_gui_alloc(needed);
      try {
        const n = exports.aftertalk_mcp_tools_json(ptr, needed);
        if (n <= 0) return [];
        return JSON.parse(readUTF8(ptr, n));
      } catch {
        return [];
      } finally {
        exports.wasi_gui_free(ptr);
      }
    },
    setWebMCPBrowserStatus({ available, registeredCount, apiVariant = '' }) {
      if (typeof exports.aftertalk_mcp_set_browser_status !== 'function') return;
      const variantBytes = encoder.encode(String(apiVariant || ''));
      withWasmBytes(variantBytes, (vPtr, vLen) => {
        exports.aftertalk_mcp_set_browser_status(
          available ? 1 : 0,
          Number(registeredCount) || 0,
          vPtr,
          vLen,
        );
      });
    },
    callMCPTool(name, args = {}, { clientName = 'WebMCP', timeoutMs = 30000 } = {}) {
      if (typeof exports.aftertalk_mcp_call_start !== 'function'
          || typeof exports.aftertalk_mcp_call_poll !== 'function') {
        return Promise.resolve({
          content: [{ type: 'text', text: JSON.stringify({ error: 'WASI MCP bridge exports unavailable.' }) }],
          isError: true,
        });
      }
      const nameBytes = encoder.encode(String(name || ''));
      const argsBytes = encoder.encode(JSON.stringify(args ?? {}));
      const clientBytes = encoder.encode(String(clientName || 'WebMCP'));
      const callId = withWasmBytes(nameBytes, (nPtr, nLen) =>
        withWasmBytes(argsBytes, (aPtr, aLen) =>
          withWasmBytes(clientBytes, (cPtr, cLen) =>
            exports.aftertalk_mcp_call_start(nPtr, nLen, aPtr, aLen, cPtr, cLen),
          ),
        ),
      );
      if (callId <= 0) {
        return Promise.resolve({
          content: [{ type: 'text', text: JSON.stringify({ error: `Failed to start MCP tool '${name}'.` }) }],
          isError: true,
        });
      }

      const deadline = performance.now() + Math.max(500, timeoutMs);
      return new Promise((resolve) => {
        function pollOnce() {
          const byteLen = exports.aftertalk_mcp_call_poll(callId, 0, 0);
          if (byteLen > 0) {
            const outPtr = exports.wasi_gui_alloc(byteLen);
            try {
              const written = exports.aftertalk_mcp_call_poll(callId, outPtr, byteLen);
              if (written > 0) {
                resolve(JSON.parse(readUTF8(outPtr, written)));
              } else {
                resolve({
                  content: [{ type: 'text', text: JSON.stringify({ error: `Failed to read MCP result (${written}).` }) }],
                  isError: true,
                });
              }
            } catch (err) {
              resolve({
                content: [{ type: 'text', text: JSON.stringify({ error: String(err?.message || err) }) }],
                isError: true,
              });
            } finally {
              exports.wasi_gui_free(outPtr);
            }
            return;
          }
          if (byteLen < 0) {
            resolve({
              content: [{ type: 'text', text: JSON.stringify({ error: `Unknown MCP call id ${callId}.` }) }],
              isError: true,
            });
            return;
          }
          if (performance.now() >= deadline) {
            exports.aftertalk_mcp_call_abandon?.(callId);
            resolve({
              content: [{ type: 'text', text: JSON.stringify({ error: `MCP tool '${name}' timed out after ${timeoutMs}ms.` }) }],
              isError: true,
            });
            return;
          }
          setTimeout(pollOnce, 16);
        }
        pollOnce();
      });
    },
    getTrayMenu() {
      if (typeof exports.wasi_tray_get_menu_json !== 'function') {
        return { tooltip: 'AfterTalk', items: [] };
      }
      const cap = 65536;
      const ptr = exports.wasi_gui_alloc(cap);
      try {
        const n = exports.wasi_tray_get_menu_json(ptr, cap);
        if (n <= 0) return { tooltip: 'AfterTalk', items: [] };
        return JSON.parse(readUTF8(ptr, n));
      } catch {
        return { tooltip: 'AfterTalk', items: [] };
      } finally {
        exports.wasi_gui_free(ptr);
      }
    },
    invokeTrayItem(id) {
      if (typeof exports.wasi_tray_invoke_item !== 'function') return false;
      return exports.wasi_tray_invoke_item(Number(id) || 0) !== 0;
    },
    hitTest(x, y) {
      return typeof exports.aftertalk_hit_test === 'function'
        ? exports.aftertalk_hit_test(x, y) !== 0
        : false;
    },
    getWindowRects() {
      if (typeof exports.aftertalk_window_rects_json !== 'function') return [];
      const cap = 8192;
      const ptr = exports.wasi_gui_alloc(cap);
      try {
        const n = exports.aftertalk_window_rects_json(ptr, cap);
        if (n <= 0) return [];
        return JSON.parse(readUTF8(ptr, n));
      } catch {
        return [];
      } finally {
        exports.wasi_gui_free(ptr);
      }
    },
    /** `point` is where on the page the file was dropped, to find the window there. */
    dropFile(name, bytes, point = null) {
      const nameBytes = encoder.encode(name);
      const dataBytes = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes);
      withWasmBytes(nameBytes, (nPtr, nLen) => {
        withWasmBytes(dataBytes, (dPtr, dLen) => {
          if (point && typeof exports.wasi_gui_drop_file_at === 'function') {
            const rect = canvas.getBoundingClientRect();
            exports.wasi_gui_drop_file_at(nPtr, nLen, dPtr, dLen, point.x - rect.left, point.y - rect.top);
          } else {
            exports.wasi_gui_drop_file(nPtr, nLen, dPtr, dLen);
          }
        });
      });
    },
    serviceAction(serviceName, start = true, openWindow = 0) {
      if (typeof exports?.aftertalk_demo_service_action !== 'function') return false;
      const bytes = encoder.encode(String(serviceName || ''));
      return withWasmBytes(bytes, (ptr, len) => {
        return exports.aftertalk_demo_service_action(ptr, len, start ? 1 : 0, Number(openWindow) || 0) !== 0;
      });
    },
    requestP2PDirectoryPeer(peerID, note = '') {
      if (typeof exports?.aftertalk_p2p_request_directory_peer !== 'function') return false;
      const idBytes = encoder.encode(String(peerID || ''));
      const noteBytes = encoder.encode(String(note || ''));
      return withWasmBytes(idBytes, (idPtr, idLen) => {
        return withWasmBytes(noteBytes, (nPtr, nLen) => {
          return exports.aftertalk_p2p_request_directory_peer(idPtr, idLen, nPtr, nLen) !== 0;
        });
      });
    },
    getStatus() {
      if (typeof exports.aftertalk_demo_status_json !== 'function') return null;
      // The status can grow between two calls, so ask again with some room when it did not fit.
      for (let cap = 65536, attempt = 0; attempt < 3; attempt++) {
        const ptr = exports.wasi_gui_alloc(cap);
        try {
          const n = exports.aftertalk_demo_status_json(ptr, cap);
          if (n > 0) return JSON.parse(readUTF8(ptr, n));
          if (n >= -1) return null;
          cap = -n + 65536;
        } catch {
          return null;
        } finally {
          exports.wasi_gui_free(ptr);
        }
      }
      return null;
    },
    getAnaAudioStats() {
      return anaAudioBridge.getStats();
    },
    stopAnaAudio() {
      anaAudioBridge.stopAll();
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
    get fsBridge() {
      return fsBridge;
    },
    createVirtualDirectoryHandle,
    webmcp: null,
  };

  if (enableWebMCP) {
    host.webmcp = installWebMCPBridge({
      host,
      onLog: (msg) => console.log('[AfterTalk WebMCP]', msg),
    });
  }

  return host;
}
