// resource-fork.js
// Pure-JS spec-compliant binary codecs for Classic Mac OS formats:
// 1. Classic Mac Resource Fork Parser & Builder
//    (Inside Macintosh: More Macintosh Toolbox, Chapter 1, Figures 1-12 to 1-16)
// 2. MacRoman character encoding/decoding table (0x00..0xFF)
// 3. MacBinary I / II / III header parser & encoder (128-byte header + forks)
// 4. Classic Mac resource decoders: ICN#, icl8, STR / STR#, TEXT, vers, snd , PICT
//
// All parsing uses explicit byte-offset DataView binary readers (zero regexes).

// MARK: - MacRoman High-Byte Table (0x80..0xFF)

const MAC_ROMAN_HIGH = [
  "Ä","Å","Ç","É","Ñ","Ö","Ü","á","à","â","ä","ã","å","ç","é","è",
  "ê","ë","í","ì","î","ï","ñ","ó","ò","ô","ö","õ","ú","ù","û","ü",
  "†","°","¢","£","§","•","¶","ß","®","©","™","´","¨","≠","Æ","Ø",
  "∞","±","≤","≥","¥","µ","∂","∑","∏","π","∫","ª","º","Ω","æ","ø",
  "¿","¡","¬","√","ƒ","≈","∆","«","»","…","\u00a0","À","Ã","Õ","Œ","œ",
  "–","—","“","”","‘","’","÷","◊","ÿ","Ÿ","⁄","€","‹","›","ﬁ","ﬂ",
  "‡","·","‚","„","‰","Â","Ê","Á","Ë","È","Í","Î","Ï","Ì","Ó","Ô",
  "\uf8ff","Ò","Ú","Û","Ù","ı","ˆ","˜","¯","˘","˙","˚","¸","˝","˛","ˇ",
];

const UNICODE_TO_MAC_ROMAN = new Map();
for (let i = 0; i < MAC_ROMAN_HIGH.length; i++) {
  UNICODE_TO_MAC_ROMAN.set(MAC_ROMAN_HIGH[i], 0x80 + i);
}

/** Decode a MacRoman byte slice into a JS string. */
export function decodeMacRoman(bytes) {
  let out = "";
  for (let i = 0; i < bytes.length; i++) {
    const b = bytes[i];
    out += b < 0x80 ? String.fromCharCode(b) : MAC_ROMAN_HIGH[b - 0x80];
  }
  return out;
}

/** Encode a JS string into MacRoman bytes (substituting '?' for non-MacRoman scalars). */
export function encodeMacRoman(str) {
  const out = [];
  for (const ch of str) {
    const code = ch.charCodeAt(0);
    if (code < 0x80) {
      out.push(code);
    } else if (UNICODE_TO_MAC_ROMAN.has(ch)) {
      out.push(UNICODE_TO_MAC_ROMAN.get(ch));
    } else {
      out.push(0x3f);
    }
  }
  return new Uint8Array(out);
}

/** Decode a 4-byte HFS FourCharCode from FinderInfo or Resource Type. */
export function fourCC(bytes, offset = 0) {
  if (!bytes || offset + 4 > bytes.length) return "????";
  return decodeMacRoman(bytes.subarray(offset, offset + 4));
}

// MARK: - Classic Mac Resource Fork Parser (Inside Macintosh: More Macintosh Toolbox Ch. 1)

/**
 * Parse a Classic Mac resource fork binary buffer into structured resource entries.
 *
 * Wire layout (big-endian):
 * - Header (16 bytes at 0): dataOffset (u32), mapOffset (u32), dataLength (u32), mapLength (u32)
 * - Resource Data Area (at dataOffset): sequence of [length: u32][data: length bytes]
 * - Resource Map (at mapOffset): 24 bytes reserved/attrs + typeListOffset (u16) + nameListOffset (u16)
 *   - Type List (at mapOffset + typeListOffset): (typeCount - 1: u16), then typeCount × 8-byte entries
 *   - Reference List (at mapOffset + typeListOffset + refListOffset): 12-byte entries per resource
 *   - Name List (at mapOffset + nameListOffset): Pascal strings
 */
export function parseResourceFork(bytes) {
  if (!(bytes instanceof Uint8Array) || bytes.length < 16) return null;
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);

  const dataOffset = view.getUint32(0, false);
  const mapOffset = view.getUint32(4, false);
  const dataLength = view.getUint32(8, false);
  const mapLength = view.getUint32(12, false);

  if (
    dataOffset > bytes.length ||
    dataLength > bytes.length - dataOffset ||
    mapOffset > bytes.length ||
    mapLength < 30 ||
    mapLength > bytes.length - mapOffset
  ) {
    return null;
  }

  const dataEnd = dataOffset + dataLength;
  const mapEnd = mapOffset + mapLength;
  const typeListOffset = view.getUint16(mapOffset + 24, false);
  const nameListOffset = view.getUint16(mapOffset + 26, false);

  if (typeListOffset > mapLength - 2) return null;

  const rawTypeCount = view.getUint16(mapOffset + typeListOffset, false);
  if (rawTypeCount === 0xffff) return []; // Valid empty resource fork
  const typeCount = rawTypeCount + 1;
  if (typeCount > 4096) return null;

  const resources = [];
  const typeListStart = mapOffset + typeListOffset + 2;

  for (let t = 0; t < typeCount; t++) {
    const te = typeListStart + t * 8;
    if (te + 8 > mapEnd) break;

    const type = fourCC(bytes, te);
    const count = view.getUint16(te + 4, false) + 1;
    const refOffset = view.getUint16(te + 6, false);
    const refListStart = mapOffset + typeListOffset + refOffset;
    if (refListStart < mapOffset || refListStart > mapEnd) continue;

    for (let r = 0; r < count; r++) {
      const re = refListStart + r * 12;
      if (re + 12 > mapEnd) break;

      const id = view.getInt16(re, false);
      const nameOffset = view.getUint16(re + 2, false);
      const attrAndOffset = view.getUint32(re + 4, false);
      const attributes = (attrAndOffset >>> 24) & 0xff;
      const relDataOffset = attrAndOffset & 0x00ffffff;

      let name = null;
      if (nameOffset !== 0xffff) {
        const namePos = mapOffset + nameListOffset + nameOffset;
        if (namePos >= mapOffset && namePos < mapEnd) {
          const nameLen = bytes[namePos];
          if (namePos + 1 + nameLen <= mapEnd) {
            name = decodeMacRoman(bytes.subarray(namePos + 1, namePos + 1 + nameLen));
          }
        }
      }

      const absDataOffset = dataOffset + relDataOffset;
      if (absDataOffset < dataOffset || absDataOffset + 4 > dataEnd) continue;
      const resLen = view.getUint32(absDataOffset, false);
      const resStart = absDataOffset + 4;
      if (resStart + resLen > dataEnd) continue;

      resources.push({
        type,
        id,
        name,
        attributes,
        data: bytes.slice(resStart, resStart + resLen),
      });
    }
  }

  return resources;
}

/**
 * Build a valid Classic Mac Resource Fork binary from an array of
 * `{ type, id, name, data }` descriptors (used by Demo / Two-Station volumes).
 */
export function buildResourceFork(entries) {
  const byType = new Map();
  for (const e of entries) {
    if (!byType.has(e.type)) byType.set(e.type, []);
    byType.get(e.type).push(e);
  }

  // 1. Resource Data Area starts at canonical offset 256 (0x100).
  const dataOffset = 256;
  const dataChunks = [];
  let dataCursor = 0;
  const placed = new Map();

  for (const [type, list] of byType.entries()) {
    const items = [];
    for (const item of list) {
      const payload = item.data instanceof Uint8Array ? item.data : new Uint8Array(item.data);
      const chunk = new Uint8Array(4 + payload.length);
      new DataView(chunk.buffer).setUint32(0, payload.length, false);
      chunk.set(payload, 4);
      dataChunks.push(chunk);
      items.push({ ...item, relDataOffset: dataCursor });
      dataCursor += chunk.length;
    }
    placed.set(type, items);
  }

  const dataLength = dataCursor;
  const mapOffset = dataOffset + dataLength;

  // 2. Resource Map layout
  const typeCount = placed.size;
  const typeListOffset = 28;
  const typeListBytes = 2 + typeCount * 8;
  let totalRefs = 0;
  for (const list of placed.values()) totalRefs += list.length;
  const refListBytes = totalRefs * 12;

  const nameChunks = [];
  let nameCursor = 0;
  const refEntries = [];
  const typeEntries = [];

  let currentRefOffset = typeListBytes;
  for (const [type, list] of placed.entries()) {
    typeEntries.push({ type, count: list.length, refOffset: currentRefOffset });
    currentRefOffset += list.length * 12;
    for (const item of list) {
      let nameOffset = 0xffff;
      if (item.name && item.name.length > 0) {
        const enc = encodeMacRoman(item.name).subarray(0, 255);
        const pstr = new Uint8Array(1 + enc.length);
        pstr[0] = enc.length;
        pstr.set(enc, 1);
        nameOffset = nameCursor;
        nameChunks.push(pstr);
        nameCursor += pstr.length;
      }
      refEntries.push({
        id: item.id,
        nameOffset,
        relDataOffset: item.relDataOffset,
      });
    }
  }

  const nameListOffset = typeListOffset + typeListBytes + refListBytes;
  const mapLength = nameListOffset + nameCursor;

  const out = new Uint8Array(mapOffset + mapLength);
  const view = new DataView(out.buffer);

  // Header (16 bytes at 0)
  view.setUint32(0, dataOffset, false);
  view.setUint32(4, mapOffset, false);
  view.setUint32(8, dataLength, false);
  view.setUint32(12, mapLength, false);

  // Data area
  let cursor = dataOffset;
  for (const chunk of dataChunks) {
    out.set(chunk, cursor);
    cursor += chunk.length;
  }

  // Map header copy + offsets
  out.set(out.subarray(0, 16), mapOffset);
  view.setUint16(mapOffset + 24, typeListOffset, false);
  view.setUint16(mapOffset + 26, nameListOffset, false);

  // Type list
  let pos = mapOffset + typeListOffset;
  view.setUint16(pos, typeCount === 0 ? 0xffff : typeCount - 1, false);
  pos += 2;
  for (const te of typeEntries) {
    const tBytes = encodeMacRoman(te.type);
    for (let i = 0; i < 4; i++) out[pos + i] = tBytes[i] ?? 0x20;
    view.setUint16(pos + 4, te.count - 1, false);
    view.setUint16(pos + 6, te.refOffset, false);
    pos += 8;
  }

  // Reference list
  for (const re of refEntries) {
    view.setInt16(pos, re.id, false);
    view.setUint16(pos + 2, re.nameOffset, false);
    view.setUint32(pos + 4, re.relDataOffset & 0x00ffffff, false);
    view.setUint32(pos + 8, 0, false);
    pos += 12;
  }

  // Name list
  let namePos = mapOffset + nameListOffset;
  for (const nc of nameChunks) {
    out.set(nc, namePos);
    namePos += nc.length;
  }

  return out;
}

// MARK: - MacBinary II/III Decoder (128-byte Header)

function crc16CCITT(bytes) {
  let crc = 0;
  for (let i = 0; i < bytes.length; i++) {
    crc ^= bytes[i] << 8;
    for (let b = 0; b < 8; b++) {
      crc = (crc & 0x8000) !== 0 ? ((crc << 1) ^ 0x1021) & 0xffff : (crc << 1) & 0xffff;
    }
  }
  return crc;
}

/**
 * Attempt to parse a MacBinary II/III (.bin) file so browser uploads preserve
 * Classic Mac data fork, resource fork, and HFS Type/Creator FinderInfo.
 * Returns `null` if the buffer is not a valid MacBinary header.
 */
export function parseMacBinary(bytes) {
  if (!(bytes instanceof Uint8Array) || bytes.length < 128) return null;
  if (bytes[0] !== 0 || bytes[74] !== 0 || bytes[82] !== 0) return null;
  const nameLen = bytes[1];
  if (nameLen < 1 || nameLen > 63) return null;

  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  const storedCRC = view.getUint16(124, false);
  const computedCRC = crc16CCITT(bytes.subarray(0, 124));
  const isV3 = bytes[102] === 0x6d && bytes[103] === 0x42 && bytes[104] === 0x49 && bytes[105] === 0x4e; // 'mBIN'
  const isV2 = bytes[122] >= 129 && bytes[123] <= 129 && storedCRC === computedCRC;
  if (!isV3 && !isV2) return null;

  const dataLen = view.getUint32(83, false);
  const rsrcLen = view.getUint32(87, false);
  const padData = Math.ceil(dataLen / 128) * 128;
  const padRsrc = Math.ceil(rsrcLen / 128) * 128;
  if (128 + padData + rsrcLen > bytes.length) return null;

  const name = decodeMacRoman(bytes.subarray(2, 2 + nameLen));
  const finderInfo = new Uint8Array(32);
  finderInfo.set(bytes.subarray(65, 73), 0); // Type (4) + Creator (4)
  finderInfo[8] = bytes[73];                 // Finder flags high byte
  finderInfo[9] = bytes[101];                // Finder flags low byte

  const dataFork = bytes.slice(128, 128 + dataLen);
  const resourceFork = rsrcLen > 0 ? bytes.slice(128 + padData, 128 + padData + rsrcLen) : new Uint8Array(0);
  return { name, finderInfo, dataFork, resourceFork };
}

// MARK: - Specific Resource Type Decoders

/** Decode a Classic Mac `STR ` (Pascal string) resource. */
export function decodeSTR(data) {
  if (data.length < 1) return "";
  const len = Math.min(data[0], data.length - 1);
  return decodeMacRoman(data.subarray(1, 1 + len));
}

/** Decode a Classic Mac `STR#` (Pascal string list) resource. */
export function decodeSTRList(data) {
  if (data.length < 2) return [];
  const count = new DataView(data.buffer, data.byteOffset, data.byteLength).getUint16(0, false);
  const strings = [];
  let offset = 2;
  for (let i = 0; i < count && offset < data.length; i++) {
    const len = data[offset++];
    const end = Math.min(offset + len, data.length);
    strings.push(decodeMacRoman(data.subarray(offset, end)));
    offset = end;
  }
  return strings;
}

/** Decode a Classic Mac `vers` resource (Inside Macintosh: Finder Interface, Ch. 7). */
export function decodeVers(data) {
  if (data.length < 8) return null;
  const major = data[0];
  const minor = (data[1] >> 4) & 0x0f;
  const bugfix = data[1] & 0x0f;
  const stageMap = { 0x20: "d", 0x40: "a", 0x60: "b", 0x80: "" };
  const stage = stageMap[data[2]] ?? "";
  const nonRel = data[3];
  const shortLen = data[6];
  const shortStr = decodeMacRoman(data.subarray(7, Math.min(7 + shortLen, data.length)));
  const longOff = 7 + shortLen;
  let longStr = "";
  if (longOff < data.length) {
    const longLen = data[longOff];
    longStr = decodeMacRoman(data.subarray(longOff + 1, Math.min(longOff + 1 + longLen, data.length)));
  }
  const numeric = `${major}.${minor}${bugfix ? "." + bugfix : ""}${stage ? stage + nonRel : ""}`;
  return { numeric, shortStr, longStr };
}

/**
 * Decode a Classic Mac `ICN#` (256 bytes: 128-byte 32×32 1-bit icon + 128-byte mask)
 * into an RGBA `Uint8ClampedArray` (32×32×4).
 */
export function decodeICNSharp(data) {
  if (data.length < 128) return null;
  const rgba = new Uint8ClampedArray(32 * 32 * 4);
  const hasMask = data.length >= 256;
  for (let y = 0; y < 32; y++) {
    for (let x = 0; x < 32; x++) {
      const byteIdx = y * 4 + (x >> 3);
      const bit = 7 - (x & 7);
      const ink = (data[byteIdx] >> bit) & 1;
      const mask = hasMask ? (data[128 + byteIdx] >> bit) & 1 : 1;
      const out = (y * 32 + x) * 4;
      if (mask) {
        const c = ink ? 0 : 255;
        rgba[out] = c;
        rgba[out + 1] = c;
        rgba[out + 2] = c;
        rgba[out + 3] = 255;
      } else {
        rgba[out + 3] = 0;
      }
    }
  }
  return rgba;
}

/** Standard Classic Mac OS 8-bit 256-color System CLUT (6×6×6 color cube + ramps). */
function macClutRGB(index) {
  if (index < 215) {
    const r = 5 - Math.floor(index / 36);
    const g = 5 - Math.floor((index % 36) / 6);
    const b = 5 - (index % 6);
    return [r * 51, g * 51, b * 51];
  }
  if (index === 255) return [0, 0, 0];
  const ramp = 255 - Math.round(((index - 215) / 40) * 240);
  return [ramp, ramp, ramp];
}

/**
 * Decode a Classic Mac `icl8` (1024 bytes: 32×32 8-bit indexed color icon) with
 * optional `ICN#` mask into an RGBA `Uint8ClampedArray` (32×32×4).
 */
export function decodeICL8(data, maskData = null) {
  if (data.length < 1024) return null;
  const rgba = new Uint8ClampedArray(32 * 32 * 4);
  const hasMask = maskData && maskData.length >= 256;
  for (let y = 0; y < 32; y++) {
    for (let x = 0; x < 32; x++) {
      const idx = y * 32 + x;
      const [r, g, b] = macClutRGB(data[idx]);
      let alpha = 255;
      if (hasMask) {
        const byteIdx = y * 4 + (x >> 3);
        const bit = 7 - (x & 7);
        alpha = ((maskData[128 + byteIdx] >> bit) & 1) ? 255 : 0;
      }
      const out = idx * 4;
      rgba[out] = r;
      rgba[out + 1] = g;
      rgba[out + 2] = b;
      rgba[out + 3] = alpha;
    }
  }
  return rgba;
}

/**
 * Parse a Classic Mac `snd ` Format 1/2 resource (Inside Macintosh: Sound, Ch. 2)
 * extracting unsigned 8-bit PCM samples for waveform display and Web Audio playback.
 */
export function decodeMacSound(data) {
  if (data.length < 28) return null;
  const view = new DataView(data.buffer, data.byteOffset, data.byteLength);
  const format = view.getUint16(0, false);
  let offset = 2;
  if (format === 1) {
    const numTypes = view.getUint16(offset, false);
    offset += 2 + numTypes * 6;
  } else if (format === 2) {
    offset += 2; // refCount
  } else {
    return null;
  }
  if (offset + 2 > data.length) return null;
  const numCmds = view.getUint16(offset, false);
  offset += 2;
  let headerOffset = -1;
  for (let i = 0; i < numCmds && offset + 8 <= data.length; i++) {
    const cmd = view.getUint16(offset, false) & 0x7fff;
    const param2 = view.getUint32(offset + 4, false);
    if (cmd === 80 || cmd === 81) { // soundCmd / bufferCmd
      headerOffset = param2;
      break;
    }
    offset += 8;
  }
  if (headerOffset < 0 || headerOffset + 22 > data.length) return null;
  const numSamples = view.getUint32(headerOffset + 4, false);
  const sampleRateFixed = view.getUint32(headerOffset + 8, false);
  const sampleRate = Math.round(sampleRateFixed / 65536) || 22050;
  const sampleStart = headerOffset + 22;
  const avail = Math.min(numSamples, Math.max(0, data.length - sampleStart));
  const samples = data.subarray(sampleStart, sampleStart + avail);
  return {
    format,
    sampleRate,
    sampleCount: avail,
    durationSeconds: avail / sampleRate,
    samples,
  };
}

/** Parse QuickDraw `PICT` header (Inside Macintosh: Imaging with QuickDraw, App. A). */
export function decodePICTHeader(data) {
  if (data.length < 14) return null;
  const view = new DataView(data.buffer, data.byteOffset, data.byteLength);
  const picSize = view.getUint16(0, false);
  const top = view.getInt16(2, false);
  const left = view.getInt16(4, false);
  const bottom = view.getInt16(6, false);
  const right = view.getInt16(8, false);
  const versionOp = view.getUint16(10, false);
  const isV2 = versionOp === 0x0011 && data.length >= 14 && view.getUint16(12, false) === 0x02ff;
  return {
    version: isV2 ? 2 : 1,
    picSize,
    width: Math.max(0, right - left),
    height: Math.max(0, bottom - top),
    rect: { top, left, bottom, right },
  };
}

/** Format raw bytes into a classic 16-byte-per-row Hex + MacRoman ASCII dump. */
export function formatHexDump(bytes, maxBytes = 1024) {
  const limit = Math.min(bytes.length, maxBytes);
  const lines = [];
  for (let off = 0; off < limit; off += 16) {
    const addr = off.toString(16).padStart(6, "0").toUpperCase();
    const hexParts = [];
    let ascii = "";
    for (let i = 0; i < 16; i++) {
      if (off + i < limit) {
        const b = bytes[off + i];
        hexParts.push(b.toString(16).padStart(2, "0").toUpperCase());
        ascii += b >= 0x20 && b <= 0x7e ? String.fromCharCode(b) : ".";
      } else {
        hexParts.push("  ");
        ascii += " ";
      }
      if (i === 7) hexParts.push("");
    }
    lines.push(`${addr}  ${hexParts.join(" ")}  |${ascii}|`);
  }
  if (bytes.length > limit) {
    lines.push(`... (${bytes.length - limit} more bytes truncated)`);
  }
  return lines.join("\n");
}
