// wisp.mjs
// Pure-JavaScript Wisp v1 & v2 outbound TCP/UDP uplink client and UDP conntrack
// for AfterTalk's in-browser virtual TCP/IP stack (`scripts/wasm/demo/vnet/`).
//
// Attribution: Ported cleanly from Yore's `sdk/system/vnet/internal/wan/wisp-client.ts`,
// `udp.ts`, and `providers.ts` (framing originally adapted from v86 BSD-2-Clause
// `src/browser/wisp_network.js`, © 2012 The v86 contributors).
//
// Wire specification:
// - Wisp v1: https://github.com/MercuryWorkshop/wisp-protocol
// - Wisp v2: https://github.com/MercuryWorkshop/wisp-protocol/tree/v2
//
// Every Wisp binary WebSocket frame is:
//   [type u8][streamId u32-le][payload...]
//     CONNECT  0x01  [streamType u8 (TCP=0x01, UDP=0x02)][port u16-le][hostname utf-8]
//     DATA     0x02  [payload bytes]
//     CONTINUE 0x03  [bufferRemaining u32-le] (server -> client flow control)
//     CLOSE    0x04  [reason u8]
//     PROTOEXT 0x05  [major u8][minor u8][extensions...] (v2 INFO on stream 0)
//
// Pure & headless-testable: WebSocket is touched only inside `browserWebSocket`
// when a live client is created without an injected `connect` factory.

import { formatIpv4 } from './codecs.mjs';

const textEncoder = new TextEncoder();
const textDecoder = new TextDecoder();

export const WISP_TYPE = Object.freeze({
  CONNECT: 0x01,
  DATA: 0x02,
  CONTINUE: 0x03,
  CLOSE: 0x04,
  PROTOEXT: 0x05,
});

export const WISP_STREAM_TYPE = Object.freeze({
  TCP: 0x01,
  UDP: 0x02,
});

export const WISP_EXT = Object.freeze({
  UDP: 0x01,
  PASSWORD: 0x02,
  MOTD: 0x04,
});

export const WISP_CLOSE = Object.freeze({
  VOLUNTARY: 0x02,
  NETWORK_ERROR: 0x03,
});

/** Built-in public demo relay presets (matching Yore's providers.ts). */
export const WISP_PRESETS = Object.freeze({
  mercury: {
    id: 'mercury',
    label: 'Mercury (demo)',
    url: 'wss://wisp.mercurywork.shop/',
    wispVersion: 1,
    udp: true,
  },
  anura: {
    id: 'anura',
    label: 'Anura (demo)',
    url: 'wss://anura.pro/',
    wispVersion: 1,
    udp: false,
  },
});

/** Default Wisp relay preset enabled on `/demo/` unless opted out via `?wisp=off` or `?nowisp=1`. */
export const DEFAULT_WISP_PRESET = 'mercury';

/**
 * Resolves the initial Wisp uplink boot configuration from URL query parameters.
 *
 * Rules:
 * - `?nowisp=1` (or `true`/`yes`/`on`) -> disabled (`{ enabled: false }`)
 * - `?wisp=off` or `?wisp=0` (or `false`/`no`/`none`) -> disabled (`{ enabled: false }`)
 * - `?wisp=<url-or-preset>` -> enabled using that explicit URL or preset
 * - Otherwise (default `/demo/` load) -> enabled using `DEFAULT_WISP_PRESET` (`mercury`)
 *
 * @param {string|URLSearchParams} [search='']
 * @returns {{ enabled: boolean, url: string|null, wispVersion: 1|2 }}
 */
export function resolveWispBootConfig(search = '') {
  const params = search instanceof URLSearchParams ? search : new URLSearchParams(String(search || ''));
  const wispVersion = Number(params.get('wispVersion') || 0) === 2 ? 2 : 1;

  const noWispRaw = (params.get('nowisp') || '').trim();
  if (/^(1|true|yes|on)$/i.test(noWispRaw)) {
    return { enabled: false, url: null, wispVersion: 1 };
  }

  const wispRaw = params.get('wisp');
  if (wispRaw !== null) {
    const trimmed = wispRaw.trim();
    if (/^(off|0|false|no|none)$/i.test(trimmed)) {
      return { enabled: false, url: null, wispVersion: 1 };
    }
    if (trimmed.length > 0) {
      return { enabled: true, url: trimmed, wispVersion };
    }
  }

  return { enabled: true, url: DEFAULT_WISP_PRESET, wispVersion };
}

const DEFAULT_INITIAL_BUFFER = 128;
const DEFAULT_RECONNECT_MS = 10_000;
const DEFAULT_UDP_IDLE_MS = 30_000;
const WISP_V2_SUBPROTOCOL = 'wisp-v2';

// ---------------------------------------------------------------------------
// URL validation & preset resolution
// ---------------------------------------------------------------------------

/**
 * Validates and normalizes a Wisp relay URL (or built-in preset name such as
 * `"mercury"` or `"anura"`). Accepts `ws://`, `wss://`, `wisp://`, `wisps://`,
 * and upgrades `http(s)://` to `ws(s)://`.
 *
 * @param {string} raw
 * @returns {{ ok: true, url: string, preset?: object } | { ok: false, error: string }}
 */
export function validateWispUrl(raw) {
  const text = typeof raw === 'string' ? raw.trim() : '';
  if (!text) {
    return { ok: false, error: 'Enter a Wisp relay URL (ws:// or wss://) or preset name.' };
  }
  const preset = WISP_PRESETS[text.toLowerCase()];
  if (preset) {
    return { ok: true, url: preset.url, preset };
  }
  const normalizedScheme = text
    .replace(/^wisps:\/\//i, 'wss://')
    .replace(/^wisp:\/\//i, 'ws://');
  let parsed;
  try {
    parsed = new URL(normalizedScheme);
  } catch {
    return { ok: false, error: `"${text}" is not a valid Wisp relay URL.` };
  }
  if (parsed.protocol === 'http:') parsed.protocol = 'ws:';
  else if (parsed.protocol === 'https:') parsed.protocol = 'wss:';
  if (parsed.protocol !== 'ws:' && parsed.protocol !== 'wss:') {
    return { ok: false, error: `Wisp relay URL must use ws:// or wss:// (got "${parsed.protocol}//").` };
  }
  return { ok: true, url: parsed.href };
}

// ---------------------------------------------------------------------------
// Pure Wisp v1 & v2 Frame Codecs
// ---------------------------------------------------------------------------

/**
 * Encodes a Wisp `CONNECT` (0x01) frame:
 * `[0x01][streamId u32-le][streamType u8][port u16-le][hostname utf-8]`.
 */
export function encodeConnect(streamId, streamType, host, port) {
  const hostBytes = textEncoder.encode(host);
  const frame = new Uint8Array(8 + hostBytes.byteLength);
  const view = new DataView(frame.buffer);
  view.setUint8(0, WISP_TYPE.CONNECT);
  view.setUint32(1, streamId >>> 0, true);
  view.setUint8(5, streamType & 0xff);
  view.setUint16(6, port & 0xffff, true);
  frame.set(hostBytes, 8);
  return frame;
}

/**
 * Encodes a Wisp `DATA` (0x02) frame: `[0x02][streamId u32-le][data...]`.
 */
export function encodeData(streamId, data) {
  const bytes = data instanceof Uint8Array ? data : new Uint8Array(data);
  const frame = new Uint8Array(5 + bytes.byteLength);
  const view = new DataView(frame.buffer);
  view.setUint8(0, WISP_TYPE.DATA);
  view.setUint32(1, streamId >>> 0, true);
  frame.set(bytes, 5);
  return frame;
}

/**
 * Encodes a Wisp `CONTINUE` (0x03) flow-control frame:
 * `[0x03][streamId u32-le][bufferRemaining u32-le]`.
 */
export function encodeContinue(streamId, bufferRemaining) {
  const frame = new Uint8Array(9);
  const view = new DataView(frame.buffer);
  view.setUint8(0, WISP_TYPE.CONTINUE);
  view.setUint32(1, streamId >>> 0, true);
  view.setUint32(5, bufferRemaining >>> 0, true);
  return frame;
}

/**
 * Encodes a Wisp `CLOSE` (0x04) frame: `[0x04][streamId u32-le][reason u8]`.
 */
export function encodeClose(streamId, reason = WISP_CLOSE.VOLUNTARY) {
  const frame = new Uint8Array(6);
  const view = new DataView(frame.buffer);
  view.setUint8(0, WISP_TYPE.CLOSE);
  view.setUint32(1, streamId >>> 0, true);
  view.setUint8(5, reason & 0xff);
  return frame;
}

/**
 * Encodes a Wisp v2 `INFO` (`PROTOEXT` 0x05) packet on stream 0:
 * `[0x05][0 u32-le][major u8][minor u8]([extId u8][extLen u32-le][payload...])*`.
 *
 * @param {number} major
 * @param {number} minor
 * @param {Array<{ id: number, payload: Uint8Array }>} extensions
 */
export function encodeInfo(major, minor, extensions = []) {
  let extLen = 0;
  for (const e of extensions) extLen += 5 + e.payload.byteLength;
  const frame = new Uint8Array(7 + extLen);
  const view = new DataView(frame.buffer);
  view.setUint8(0, WISP_TYPE.PROTOEXT);
  view.setUint32(1, 0, true);
  view.setUint8(5, major & 0xff);
  view.setUint8(6, minor & 0xff);
  let off = 7;
  for (const e of extensions) {
    view.setUint8(off, e.id & 0xff);
    view.setUint32(off + 1, e.payload.byteLength >>> 0, true);
    frame.set(e.payload, off + 5);
    off += 5 + e.payload.byteLength;
  }
  return frame;
}

/**
 * Parses a Wisp v2 `INFO` (`PROTOEXT` 0x05) frame. Truncated trailing extension
 * entries are ignored defensively.
 * @param {Uint8Array} frame
 */
export function parseInfo(frame) {
  if (!(frame instanceof Uint8Array) || frame.byteLength < 7) {
    return { major: 0, minor: 0, extensions: [] };
  }
  const view = new DataView(frame.buffer, frame.byteOffset, frame.byteLength);
  const major = view.getUint8(5);
  const minor = view.getUint8(6);
  const extensions = [];
  let off = 7;
  while (off + 5 <= frame.byteLength) {
    const id = view.getUint8(off);
    const len = view.getUint32(off + 1, true);
    if (off + 5 + len > frame.byteLength) break;
    extensions.push({ id, payload: frame.subarray(off + 5, off + 5 + len) });
    off += 5 + len;
  }
  return { major, minor, extensions };
}

/**
 * Encodes Wisp v2 Password Auth extension payload: `[userLen u8][user][pass]`.
 */
export function encodePasswordAuth(username, password) {
  const user = textEncoder.encode(username);
  const pass = textEncoder.encode(password);
  const uLen = Math.min(255, user.byteLength);
  const payload = new Uint8Array(1 + uLen + pass.byteLength);
  payload[0] = uLen;
  payload.set(user.subarray(0, uLen), 1);
  payload.set(pass, 1 + uLen);
  return payload;
}

/**
 * Parses one incoming Wisp binary frame (`CONNECT`, `DATA`, `CONTINUE`, `CLOSE`, or `PROTOEXT`).
 * @param {Uint8Array} frame
 */
export function parseWispFrame(frame) {
  if (!(frame instanceof Uint8Array) || frame.byteLength < 5) {
    return null;
  }
  const view = new DataView(frame.buffer, frame.byteOffset, frame.byteLength);
  const type = view.getUint8(0);
  const streamId = view.getUint32(1, true);
  const out = { type, streamId };

  if (type === WISP_TYPE.CONNECT && frame.byteLength >= 8) {
    out.streamType = view.getUint8(5);
    out.port = view.getUint16(6, true);
    out.host = textDecoder.decode(frame.subarray(8));
  } else if (type === WISP_TYPE.DATA) {
    out.data = frame.subarray(5);
  } else if (type === WISP_TYPE.CONTINUE && frame.byteLength >= 9) {
    out.bufferRemaining = view.getUint32(5, true);
  } else if (type === WISP_TYPE.CLOSE && frame.byteLength >= 6) {
    out.reason = view.getUint8(5);
  } else if (type === WISP_TYPE.PROTOEXT && frame.byteLength >= 7) {
    out.info = parseInfo(frame);
  }
  return out;
}

// ---------------------------------------------------------------------------
// Multiplexed Wisp v1/v2 Client
// ---------------------------------------------------------------------------

const defaultTimers = {
  set: (fn, ms) => setTimeout(fn, ms),
  clear: (h) => clearTimeout(h),
};

function browserWebSocket(url, subprotocols) {
  const wsUrl = url.replace(/^wisp:\/\//i, 'ws://').replace(/^wisps:\/\//i, 'wss://');
  const ws = subprotocols?.length ? new WebSocket(wsUrl, subprotocols) : new WebSocket(wsUrl);
  ws.binaryType = 'arraybuffer';
  const sock = {
    get binaryType() { return ws.binaryType; },
    set binaryType(v) { ws.binaryType = v; },
    send: (data) => {
      try { ws.send(data); } catch {}
    },
    close: () => {
      try { ws.close(); } catch {}
    },
    onopen: null,
    onmessage: null,
    onclose: null,
    onerror: null,
  };
  ws.onopen = () => sock.onopen?.();
  ws.onmessage = (ev) => {
    if (ev.data instanceof ArrayBuffer) {
      sock.onmessage?.({ data: ev.data });
    } else if (ev.data instanceof Blob) {
      ev.data.arrayBuffer().then((buf) => sock.onmessage?.({ data: buf })).catch(() => {});
    }
  };
  ws.onclose = () => sock.onclose?.();
  ws.onerror = () => sock.onerror?.();
  return sock;
}

class WispStreamHandle {
  constructor(client, streamId, streamType, congestion) {
    this._client = client;
    this.streamId = streamId;
    this.streamType = streamType;
    this.congestion = congestion;
    this.queue = [];
    this.closed = false;
    this.onData = null;
    this.onClose = null;
    this._onSent = null;
  }

  send(data) {
    this._client._sendData(this, data);
  }

  /** Calls `callback` once the relay has granted credit for all queued data and it was sent. */
  whenSent(callback) {
    if (this.closed) return;
    if (this.queue.length === 0) callback();
    else this._onSent = callback;
  }

  /** Closes the stream after its queued data. */
  closeWhenSent() {
    this.whenSent(() => this.close());
  }

  /** Closes the stream at once and drops queued data. */
  close(reason = WISP_CLOSE.VOLUNTARY) {
    this._client._closeStream(this, reason);
  }
}

/**
 * Wisp v1/v2 WebSocket client multiplexing TCP & UDP streams over a single
 * WebSocket connection with per-stream `CONTINUE` flow control and reconnect.
 */
export class WispClient {
  /**
   * @param {object} opts
   * @param {string} opts.url
   * @param {(url: string, subprotocols?: string[]) => object} [opts.connect]
   * @param {1|2} [opts.wispVersion=1]
   * @param {{ username: string, password: string }|null} [opts.auth=null]
   * @param {number} [opts.initialBuffer=128]
   * @param {number} [opts.reconnectMs=10000]
   * @param {{ set: Function, clear: Function }} [opts.timers]
   * @param {(ready: boolean) => void} [opts.onReady]
   * @param {(state: 'connecting'|'connected'|'unavailable') => void} [opts.onStateChange]
   */
  constructor(opts) {
    this.url = opts.url;
    this._connectFn = opts.connect ?? browserWebSocket;
    this.wispVersion = opts.wispVersion === 2 ? 2 : 1;
    this.auth = opts.auth ?? null;
    this.initialBuffer = opts.initialBuffer ?? DEFAULT_INITIAL_BUFFER;
    this.reconnectMs = opts.reconnectMs ?? DEFAULT_RECONNECT_MS;
    this._timers = opts.timers ?? defaultTimers;
    this._onReadyCb = opts.onReady ?? null;
    this._onStateChangeCb = opts.onStateChange ?? null;

    this._socket = null;
    this._ready = false;
    this._state = 'connecting';
    this._failedAttempts = 0;
    this._handshakeDone = false;
    this._negotiated = null;
    this._motd = null;
    this._outbox = [];
    /** @type {Map<number, WispStreamHandle>} */
    this._streams = new Map();
    this._lastStreamId = 1; // stream 0 is reserved for control/INFO/CONTINUE
    this._reconnectTimer = null;
    this._destroyed = false;

    this._registerSocket();
  }

  get connected() {
    return this._ready;
  }

  get connectionState() {
    return this._state;
  }

  get protocolVersion() {
    return this._negotiated;
  }

  get serverMotd() {
    return this._motd;
  }

  get activeStreams() {
    return this._streams.size;
  }

  /**
   * Opens a new multiplexed Wisp TCP or UDP stream to `host:port`.
   * @param {'tcp'|'udp'} streamType
   * @param {string} host
   * @param {number} port
   */
  open(streamType, host, port) {
    const id = this._lastStreamId++;
    const typeByte = streamType === 'udp' ? WISP_STREAM_TYPE.UDP : WISP_STREAM_TYPE.TCP;
    const stream = new WispStreamHandle(this, id, typeByte, this.initialBuffer);
    this._streams.set(id, stream);
    this._rawSend(encodeConnect(id, typeByte, host, port));
    return stream;
  }

  destroy() {
    this._destroyed = true;
    if (this._reconnectTimer !== null) {
      this._timers.clear(this._reconnectTimer);
      this._reconnectTimer = null;
    }
    if (this._socket) {
      this._socket.onopen = null;
      this._socket.onmessage = null;
      this._socket.onclose = null;
      this._socket.onerror = null;
      try { this._socket.close(); } catch {}
      this._socket = null;
    }
    const wasReady = this._ready;
    this._ready = false;
    if (wasReady) this._onReadyCb?.(false);
    for (const stream of this._streams.values()) {
      if (!stream.closed) {
        stream.closed = true;
        stream.onClose?.(WISP_CLOSE.VOLUNTARY);
      }
    }
    this._streams.clear();
    this._outbox = [];
  }

  _sendData(stream, data) {
    if (stream.closed) return;
    const bytes = data instanceof Uint8Array ? data : new Uint8Array(data);
    if (stream.streamType === WISP_STREAM_TYPE.UDP) {
      // Flow control is for TCP streams only: a relay sends no CONTINUE for UDP (Wisp protocol v1,
      // "CONTINUE"), so counting credit would stop the flow for good.
      this._rawSend(encodeData(stream.streamId, bytes));
    } else if (stream.congestion > 0 && stream.queue.length === 0) {
      stream.congestion--;
      this._rawSend(encodeData(stream.streamId, bytes));
    } else {
      stream.queue.push(bytes.slice());
    }
  }

  _closeStream(stream, reason) {
    if (stream.closed) return;
    stream.closed = true;
    this._rawSend(encodeClose(stream.streamId, reason));
    this._streams.delete(stream.streamId);
  }

  _flushStream(stream) {
    while (stream.queue.length > 0 && stream.congestion > 0) {
      stream.congestion--;
      this._rawSend(encodeData(stream.streamId, stream.queue.shift()));
    }
    if (stream.queue.length === 0 && stream._onSent) {
      const callback = stream._onSent;
      stream._onSent = null;
      callback();
    }
  }

  _setState(next) {
    if (this._state === next) return;
    this._state = next;
    try { this._onStateChangeCb?.(next); } catch {}
  }

  _registerSocket() {
    this._ready = false;
    this._handshakeDone = false;
    this._negotiated = null;
    if (this._failedAttempts === 0) {
      this._setState('connecting');
    }

    // Avoid opening doomed WebSockets when the browser explicitly reports offline.
    if (this._connectFn === browserWebSocket
        && typeof navigator !== 'undefined'
        && navigator.onLine === false) {
      this._onSocketClosed();
      return;
    }

    const subprotocols = this.wispVersion === 2 ? [WISP_V2_SUBPROTOCOL] : undefined;
    let sock;
    try {
      sock = this._connectFn(this.url, subprotocols);
    } catch {
      this._onSocketClosed();
      return;
    }
    sock.binaryType = 'arraybuffer';
    this._socket = sock;

    sock.onopen = () => {
      if (this.wispVersion === 2) {
        // Wait for server INFO (v2) or stream-0 CONTINUE (v1 fallback)
        return;
      }
      this._negotiated = 1;
      this._markReady();
    };
    sock.onmessage = (ev) => {
      const bytes = ev.data instanceof Uint8Array ? ev.data : new Uint8Array(ev.data);
      this._onFrame(bytes);
    };
    sock.onclose = () => this._onSocketClosed();
    sock.onerror = () => {};
  }

  _markReady() {
    if (this._ready) return;
    this._ready = true;
    this._failedAttempts = 0;
    this._handshakeDone = true;
    this._setState('connected');
    const queued = this._outbox;
    this._outbox = [];
    for (const frame of queued) {
      this._socket?.send(frame);
    }
    this._onReadyCb?.(true);
  }

  _handleServerInfo(frame) {
    const info = parseInfo(frame);
    this._negotiated = 2;
    let authRequired = false;
    for (const ext of info.extensions) {
      if (ext.id === WISP_EXT.PASSWORD && ext.payload.byteLength >= 1) {
        authRequired = ext.payload[0] === 1;
      } else if (ext.id === WISP_EXT.MOTD) {
        this._motd = textDecoder.decode(ext.payload);
      }
    }

    const exts = [{ id: WISP_EXT.UDP, payload: new Uint8Array(0) }];
    if (authRequired || this.auth) {
      if (!this.auth) {
        // Server demands password auth but no credentials were supplied
        this._socket?.close();
        return;
      }
      exts.push({
        id: WISP_EXT.PASSWORD,
        payload: encodePasswordAuth(this.auth.username, this.auth.password),
      });
    }
    this._socket?.send(encodeInfo(2, 0, exts));
  }

  _onSocketClosed() {
    const wasReady = this._ready;
    this._ready = false;
    this._socket = null;
    if (!wasReady) {
      this._failedAttempts++;
    }
    this._setState('unavailable');
    if (wasReady) this._onReadyCb?.(false);

    for (const stream of this._streams.values()) {
      if (!stream.closed) {
        stream.closed = true;
        stream.onClose?.(WISP_CLOSE.NETWORK_ERROR);
      }
    }
    this._streams.clear();
    this._outbox = [];

    if (!this._destroyed && this.reconnectMs > 0) {
      const backoffFactor = Math.pow(2, Math.min(3, Math.max(0, this._failedAttempts - 1)));
      const delayMs = Math.min(60_000, this.reconnectMs * backoffFactor);
      this._reconnectTimer = this._timers.set(() => {
        this._reconnectTimer = null;
        if (!this._destroyed) this._registerSocket();
      }, delayMs);
    }
  }

  _rawSend(frame) {
    if (this._ready && this._socket) {
      this._socket.send(frame);
    } else {
      this._outbox.push(frame);
    }
  }

  _onFrame(frame) {
    const msg = parseWispFrame(frame);
    if (!msg) return;

    if (msg.type === WISP_TYPE.PROTOEXT) {
      if (msg.streamId === 0 && !this._handshakeDone) {
        this._handleServerInfo(frame);
      }
      return;
    }

    if (msg.type === WISP_TYPE.DATA) {
      const stream = this._streams.get(msg.streamId);
      stream?.onData?.(msg.data ?? new Uint8Array(0));
      return;
    }

    if (msg.type === WISP_TYPE.CONTINUE) {
      if (msg.streamId === 0) {
        if (typeof msg.bufferRemaining === 'number') {
          this.initialBuffer = msg.bufferRemaining;
        }
        if (!this._handshakeDone) {
          this._negotiated = this._negotiated ?? 1;
          this._markReady();
        }
      } else {
        const stream = this._streams.get(msg.streamId);
        if (stream) {
          stream.congestion = msg.bufferRemaining ?? stream.congestion;
          this._flushStream(stream);
        }
      }
      return;
    }

    if (msg.type === WISP_TYPE.CLOSE) {
      if (msg.streamId === 0) {
        this._socket?.close();
        return;
      }
      const stream = this._streams.get(msg.streamId);
      if (stream && !stream.closed) {
        stream.closed = true;
        stream.onClose?.(msg.reason ?? WISP_CLOSE.VOLUNTARY);
      }
      this._streams.delete(msg.streamId);
    }
  }
}

// ---------------------------------------------------------------------------
// UDP Conntrack over Wisp (adapted from Yore `sdk/system/vnet/internal/wan/udp.ts`)
// ---------------------------------------------------------------------------

/**
 * Maps guest 4-tuple UDP flows (`guestIp:guestPort -> remoteIp:remotePort`)
 * onto multiplexed Wisp UDP streams with deterministic idle reaping.
 */
export class WispUdpConntrack {
  /**
   * @param {object} deps
   * @param {(host: string, port: number) => WispStreamHandle} deps.openUdpStream
   * @param {(flowInfo: object, replyBytes: Uint8Array) => void} deps.deliverReply
   * @param {() => number} [deps.now]
   * @param {number} [deps.idleMs=30000]
   */
  constructor(deps) {
    this._openUdpStream = deps.openUdpStream;
    this._deliverReply = deps.deliverReply;
    this._now = deps.now ?? (() => Date.now());
    this.idleMs = deps.idleMs ?? DEFAULT_UDP_IDLE_MS;
    /** @type {Map<string, { key: string, stream: WispStreamHandle, flow: object, lastSeen: number }>} */
    this._flows = new Map();
  }

  get size() {
    return this._flows.size;
  }

  handle(flowInfo) {
    const srcStr = typeof flowInfo.srcIp === 'string' ? flowInfo.srcIp : formatIpv4(flowInfo.srcIp);
    const dstStr = typeof flowInfo.dstIp === 'string' ? flowInfo.dstIp : formatIpv4(flowInfo.dstIp);
    const key = `${srcStr}:${flowInfo.srcPort}->${dstStr}:${flowInfo.dstPort}`;
    let entry = this._flows.get(key);
    if (!entry) {
      const stream = this._openUdpStream(dstStr, flowInfo.dstPort);
      entry = { key, stream, flow: flowInfo, lastSeen: this._now() };
      stream.onData = (replyBytes) => {
        const cur = this._flows.get(key);
        if (!cur) return;
        cur.lastSeen = this._now();
        this._deliverReply(cur.flow, replyBytes);
      };
      stream.onClose = () => {
        this._flows.delete(key);
      };
      this._flows.set(key, entry);
    }
    entry.lastSeen = this._now();
    entry.stream.send(flowInfo.data);
  }

  reap() {
    const cutoff = this._now() - this.idleMs;
    for (const [key, entry] of this._flows.entries()) {
      if (entry.lastSeen <= cutoff) {
        entry.stream.close();
        this._flows.delete(key);
      }
    }
  }

  clear() {
    for (const entry of this._flows.values()) {
      entry.stream.close();
    }
    this._flows.clear();
  }
}
