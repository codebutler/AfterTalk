// admin-cbor.mjs
// Minimal RFC 8949 CBOR encoder/decoder for the Browser Admin GUI control plane
// matching `Sources/AfterTalkDaemon/CBORCodec.swift` (Major Types 0–7, raw Uint8Array bytes).

const textEncoder = new TextEncoder();
const textDecoder = new TextDecoder('utf-8', { fatal: true });

function pushHead(out, major, arg) {
  const prefix = major << 5;
  if (arg <= 23) {
    out.push(prefix | arg);
  } else if (arg <= 0xff) {
    out.push(prefix | 24, arg);
  } else if (arg <= 0xffff) {
    out.push(prefix | 25, (arg >> 8) & 0xff, arg & 0xff);
  } else if (arg <= 0xffffffff) {
    out.push(prefix | 26, (arg >>> 24) & 0xff, (arg >>> 16) & 0xff, (arg >>> 8) & 0xff, arg & 0xff);
  } else {
    const hi = Math.floor(arg / 0x100000000);
    const lo = arg >>> 0;
    out.push(
      prefix | 27,
      (hi >>> 24) & 0xff, (hi >>> 16) & 0xff, (hi >>> 8) & 0xff, hi & 0xff,
      (lo >>> 24) & 0xff, (lo >>> 16) & 0xff, (lo >>> 8) & 0xff, lo & 0xff
    );
  }
}

function encodeInto(value, out) {
  if (value === null || value === undefined) {
    out.push(0xf6);
    return;
  }
  if (typeof value === 'boolean') {
    out.push(value ? 0xf5 : 0xf4);
    return;
  }
  if (typeof value === 'number') {
    if (Number.isInteger(value) && Number.isSafeInteger(value)) {
      if (value >= 0) {
        pushHead(out, 0, value);
      } else {
        pushHead(out, 1, -1 - value);
      }
      return;
    }
    const buf = new ArrayBuffer(8);
    new DataView(buf).setFloat64(0, value, false);
    out.push(0xfb, ...new Uint8Array(buf));
    return;
  }
  if (value instanceof Uint8Array) {
    pushHead(out, 2, value.length);
    for (let i = 0; i < value.length; i++) out.push(value[i]);
    return;
  }
  if (typeof value === 'string') {
    const utf8 = textEncoder.encode(value);
    pushHead(out, 3, utf8.length);
    for (let i = 0; i < utf8.length; i++) out.push(utf8[i]);
    return;
  }
  if (Array.isArray(value)) {
    pushHead(out, 4, value.length);
    for (const item of value) encodeInto(item, out);
    return;
  }
  if (typeof value === 'object') {
    const entries = Object.entries(value).map(([k, v]) => [cborEncode(k), v]);
    entries.sort((a, b) => {
      const len = Math.min(a[0].length, b[0].length);
      for (let i = 0; i < len; i++) {
        if (a[0][i] !== b[0][i]) return a[0][i] - b[0][i];
      }
      return a[0].length - b[0].length;
    });
    pushHead(out, 5, entries.length);
    for (const [kBytes, v] of entries) {
      for (let i = 0; i < kBytes.length; i++) out.push(kBytes[i]);
      encodeInto(v, out);
    }
  }
}

export function cborEncode(value) {
  const out = [];
  encodeInto(value, out);
  return new Uint8Array(out);
}

export function cborDecode(bytes) {
  const u8 = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes);
  const view = new DataView(u8.buffer, u8.byteOffset, u8.byteLength);
  let pos = 0;

  function readArg(ai) {
    if (ai <= 23) return ai;
    if (ai === 24) return u8[pos++];
    if (ai === 25) { const v = view.getUint16(pos, false); pos += 2; return v; }
    if (ai === 26) { const v = view.getUint32(pos, false); pos += 4; return v; }
    if (ai === 27) {
      const hi = view.getUint32(pos, false);
      const lo = view.getUint32(pos + 4, false);
      pos += 8;
      return hi * 0x100000000 + lo;
    }
    throw new Error(`Unsupported CBOR additional info ${ai}`);
  }

  function readItem() {
    if (pos >= u8.length) throw new Error('Unexpected end of CBOR input');
    const b = u8[pos++];
    const major = b >> 5;
    const ai = b & 0x1f;
    if (major === 7) {
      if (ai === 20) return false;
      if (ai === 21) return true;
      if (ai === 22 || ai === 23) return null;
      if (ai === 26) { const f = view.getFloat32(pos, false); pos += 4; return f; }
      if (ai === 27) { const d = view.getFloat64(pos, false); pos += 8; return d; }
      throw new Error(`Unsupported CBOR simple/float ${ai}`);
    }
    const arg = readArg(ai);
    if (major === 0) return arg;
    if (major === 1) return -1 - arg;
    if (major === 2) {
      const slice = u8.slice(pos, pos + arg);
      pos += arg;
      return slice;
    }
    if (major === 3) {
      const slice = u8.slice(pos, pos + arg);
      pos += arg;
      return textDecoder.decode(slice);
    }
    if (major === 4) {
      const arr = [];
      for (let i = 0; i < arg; i++) arr.push(readItem());
      return arr;
    }
    if (major === 5) {
      const obj = {};
      for (let i = 0; i < arg; i++) {
        const k = readItem();
        obj[k] = readItem();
      }
      return obj;
    }
    if (major === 6) {
      return readItem(); // unwrap tag (e.g. Tag 1 epoch timestamp)
    }
    throw new Error(`Unknown CBOR major type ${major}`);
  }

  return readItem();
}

export function encodeControlFrame(envelope) {
  const payload = cborEncode(envelope);
  const frame = new Uint8Array(1 + payload.length);
  frame[0] = 0x01;
  frame.set(payload, 1);
  return frame;
}

export function decodeControlFrame(frame) {
  if (!frame || frame.length < 2 || frame[0] !== 0x01) {
    throw new Error('Expected 0x01 CBOR control frame');
  }
  return cborDecode(frame.subarray(1));
}
