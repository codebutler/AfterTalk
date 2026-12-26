// demo-volume.js
// Authentic Classic Mac OS 8/9 in-memory volumes complete with real binary
// Classic Mac Resource Forks (`ICN#`, `icl8`, `STR#`, `TEXT`, `vers`, `snd `, `PICT`).
//
// Powers BOTH:
// 1. `DemoVolumeHost` — answers `AfterTalkEmbed.wasm`'s `host_volume_call` records
//    when running Two-Station Local Mode with `AfterTalkEmbed.wasm` loaded in the browser.
// 2. `LocalDemoClient` — provides a zero-build-step interactive Two-Station Demo
//    implementing the exact same async client interface when `AfterTalkEmbed.wasm`
//    has not been compiled yet.

import { OP, AFP_ERROR, RecordWriter } from "./embed-station.js";
import { buildResourceFork, encodeMacRoman } from "./resource-fork.js";

const utf8Enc = new TextEncoder();

// MARK: - Classic Mac Sample Binary Resource Generators

function makeFinderInfo(typeStr, creatorStr) {
  const info = new Uint8Array(32);
  info.set(encodeMacRoman(typeStr).subarray(0, 4), 0);
  info.set(encodeMacRoman(creatorStr).subarray(0, 4), 4);
  return info;
}

/** Build a 256-byte `ICN#` (32x32 1-bit icon + mask) depicting a Classic Macintosh. */
function makeClassicMacICNSharp() {
  const art = [
    "....########################....",
    "...#........................#...",
    "..#..........................#..",
    "..#..######################..#..",
    "..#..#....................#..#..",
    "..#..#...##..........##...#..#..",
    "..#..#...##..........##...#..#..",
    "..#..#....................#..#..",
    "..#..#.........##.........#..#..",
    "..#..#.........##.........#..#..",
    "..#..#....................#..#..",
    "..#..#.....#........#.....#..#..",
    "..#..#......########......#..#..",
    "..#..#....................#..#..",
    "..#..######################..#..",
    "..#..........................#..",
    "..#..........................#..",
    "..#..........................#..",
    "..#....####........######....#..",
    "..#..........................#..",
    "..#..........................#..",
    "..############################..",
    "..#..........................#..",
    "...##########################...",
    "....#......................#....",
    "....########################....",
    "................................",
    "................................",
    "................................",
    "................................",
    "................................",
    "................................",
  ];
  const out = new Uint8Array(256);
  for (let y = 0; y < 32; y++) {
    const row = art[y];
    for (let x = 0; x < 32; x++) {
      const byteIdx = y * 4 + (x >> 3);
      const bit = 7 - (x & 7);
      if (row[x] === "#") out[byteIdx] |= 1 << bit;
      // Solid silhouette mask between outer '#' bounds
      const first = row.indexOf("#");
      const last = row.lastIndexOf("#");
      if (first >= 0 && x >= first && x <= last) {
        out[128 + byteIdx] |= 1 << bit;
      }
    }
  }
  return out;
}

/** Build a 1024-byte `icl8` (32x32 8-bit Classic Mac CLUT color icon) for the Happy Mac. */
function makeClassicMacICL8() {
  const out = new Uint8Array(1024);
  const beige = 222;   // Warm light Platinum gray/beige
  const shadow = 236;  // Medium bezel gray
  const screen = 42;   // Classic Mac teal/blue screen
  const black = 255;
  const white = 0;
  for (let y = 0; y < 32; y++) {
    for (let x = 0; x < 32; x++) {
      let c = white;
      if (y >= 0 && y <= 25 && x >= 2 && x <= 29) {
        c = beige;
        if (x === 2 || x === 29 || y === 0 || y === 25) c = black;
        else if (y >= 22) c = shadow;
        else if (x >= 5 && x <= 26 && y >= 3 && y <= 14) {
          c = screen;
          if (x === 5 || x === 26 || y === 3 || y === 14) c = black;
        }
        // Happy Mac eyes & smile
        if ((x === 10 || x === 21) && (y === 6 || y === 7)) c = black;
        if (x === 15 && (y === 8 || y === 9)) c = black;
        if (y === 12 && x >= 12 && x <= 19) c = black;
        if (y === 11 && (x === 11 || x === 20)) c = black;
        // Floppy slot
        if (y === 18 && x >= 18 && x <= 25) c = black;
      }
      out[y * 32 + x] = c;
    }
  }
  return out;
}

function makeSTRList(strings) {
  const encoded = strings.map((s) => encodeMacRoman(s).subarray(0, 255));
  const total = 2 + encoded.reduce((sum, b) => sum + 1 + b.length, 0);
  const out = new Uint8Array(total);
  new DataView(out.buffer).setUint16(0, encoded.length, false);
  let off = 2;
  for (const b of encoded) {
    out[off++] = b.length;
    out.set(b, off);
    off += b.length;
  }
  return out;
}

function makeVers(major, minor, bugfix, shortStr, longStr) {
  const s = encodeMacRoman(shortStr);
  const l = encodeMacRoman(longStr);
  const out = new Uint8Array(8 + s.length + l.length);
  out[0] = major;
  out[1] = ((minor & 0xf) << 4) | (bugfix & 0xf);
  out[2] = 0x80; // final release
  out[3] = 0;
  out[4] = 0;
  out[5] = 0; // region US
  out[6] = s.length;
  out.set(s, 7);
  out[7 + s.length] = l.length;
  out.set(l, 8 + s.length);
  return out;
}

/** Build a real Classic Mac Format 1 `snd ` resource playing an F-major Mac startup triad. */
function makeClassicChimeSnd() {
  const sampleRate = 22050;
  const numSamples = 11025; // 0.5 seconds
  const headerSize = 2 + 2 + 6 + 2 + 8 + 22;
  const out = new Uint8Array(headerSize + numSamples);
  const v = new DataView(out.buffer);
  v.setUint16(0, 1, false);           // Format 1
  v.setUint16(2, 1, false);           // 1 data type
  v.setUint16(4, 5, false);           // sampledSynth
  v.setUint32(6, 0x00000080, false);  // initMono
  v.setUint16(10, 1, false);          // 1 sound command
  v.setUint16(12, 0x8051, false);     // bufferCmd with dataOffsetFlag
  v.setUint16(14, 0, false);
  v.setUint32(16, 20, false);         // offset to SoundHeader
  // SoundHeader at offset 20 (22 bytes)
  v.setUint32(20, 0, false);          // samplePtr = 0 (follows immediately)
  v.setUint32(24, numSamples, false); // length
  v.setUint32(28, sampleRate << 16, false); // Fixed 16.16 sample rate
  v.setUint32(32, 0, false);          // loopStart
  v.setUint32(36, 0, false);          // loopEnd
  out[40] = 0;                        // stdSH
  out[41] = 60;                       // baseFrequency (middle C)

  // Synthesize warm 8-bit unsigned PCM F-major triad (F4, A4, C5, F5) with exponential decay
  const freqs = [349.23, 440.0, 523.25, 698.46];
  for (let i = 0; i < numSamples; i++) {
    const t = i / sampleRate;
    const env = Math.min(1, t / 0.015) * Math.exp(-t * 4.5);
    let mix = 0;
    for (const f of freqs) mix += Math.sin(2 * Math.PI * f * t);
    const s = Math.max(-1, Math.min(1, (mix / freqs.length) * env * 0.85));
    out[42 + i] = Math.round(128 + s * 115);
  }
  return out;
}

/** Build a minimal QuickDraw PICT v2 header resource. */
function makeSamplePICT() {
  const out = new Uint8Array(40);
  const v = new DataView(out.buffer);
  v.setUint16(0, 40, false);     // picSize
  v.setInt16(2, 0, false);       // top
  v.setInt16(4, 0, false);       // left
  v.setInt16(6, 240, false);     // bottom
  v.setInt16(8, 320, false);     // right
  v.setUint16(10, 0x0011, false);// VersionOp
  v.setUint16(12, 0x02ff, false);// Version 2
  v.setUint16(14, 0x0c00, false);// HeaderOp
  v.setInt16(16, -1, false);     // Extended v2
  v.setUint16(38, 0x00ff, false);// OpEndPic
  return out;
}

// MARK: - In-Memory Demo Volume Model

const AFP_EPOCH_OFFSET = 946684800; // 2000-01-01T00:00:00Z in Unix seconds
function afpNow(offsetSec = 0) {
  return Math.floor(Date.now() / 1000) - AFP_EPOCH_OFFSET + offsetSec;
}

export class DemoVolume {
  constructor(volumeID, name, readOnly = false) {
    this.volumeID = volumeID;
    this.name = name;
    this.readOnly = readOnly;
    this.nodes = new Map();
    this.nextNodeID = 3;
    this.forks = new Map();
    this.nextForkHandle = (volumeID << 16) + 1;

    this.nodes.set(2, {
      id: 2,
      parent: 1,
      name,
      isDirectory: true,
      created: afpNow(-86400 * 30),
      modified: afpNow(-3600),
      finderInfo: new Uint8Array(32),
      data: new Uint8Array(0),
      rsrc: new Uint8Array(0),
    });
  }

  addFolder(parentID, name) {
    const node = {
      id: this.nextNodeID++,
      parent: parentID,
      name,
      isDirectory: true,
      created: afpNow(-86400 * 14),
      modified: afpNow(-1800),
      finderInfo: new Uint8Array(32),
      data: new Uint8Array(0),
      rsrc: new Uint8Array(0),
    };
    this.nodes.set(node.id, node);
    return node;
  }

  addFile(parentID, name, { data = new Uint8Array(0), rsrc = new Uint8Array(0), type = "TEXT", creator = "ttxt", modifiedOffset = -600 } = {}) {
    const node = {
      id: this.nextNodeID++,
      parent: parentID,
      name,
      isDirectory: false,
      created: afpNow(-86400 * 10),
      modified: afpNow(modifiedOffset),
      finderInfo: makeFinderInfo(type, creator),
      data: data instanceof Uint8Array ? data : utf8Enc.encode(String(data)),
      rsrc: rsrc instanceof Uint8Array ? rsrc : new Uint8Array(rsrc),
    };
    this.nodes.set(node.id, node);
    return node;
  }

  children(dirID) {
    return [...this.nodes.values()].filter((n) => n.parent === dirID);
  }

  resolve(dirID, name) {
    const base = this.nodes.get(dirID);
    if (!base) throw AFP_ERROR.objectNotFound;
    if (!name || (dirID === 2 && name === this.name)) return base;
    const hit = this.children(base.id).find((n) => n.name === name);
    if (!hit) throw AFP_ERROR.objectNotFound;
    return hit;
  }
}

/** Construct the two authentic Classic Mac OS 9 demo volumes. */
export function createDemoVolumes() {
  const macHD = new DemoVolume(1, "Macintosh HD", false);

  const icnSharp = makeClassicMacICNSharp();
  const icl8 = makeClassicMacICL8();
  const chimeSnd = makeClassicChimeSnd();
  const samplePICT = makeSamplePICT();

  const appRsrc = buildResourceFork([
    { type: "ICN#", id: 128, name: "AfterTalk Icon", data: icnSharp },
    { type: "icl8", id: 128, name: "AfterTalk Color Icon", data: icl8 },
    {
      type: "STR#",
      id: 128,
      name: "AppleTalk Status Strings",
      data: makeSTRList([
        "AppleTalk Phase 2 Active",
        "Connected via AfterTalkEmbed.wasm",
        "LocalTalk over UDP (239.192.76.84:1954)",
        "Classic Mac OS 9 Platinum Edition",
      ]),
    },
    {
      type: "TEXT",
      id: 128,
      name: "About Notes",
      data: encodeMacRoman("AfterTalk Web Client\rRuns pure Swift AppleTalk/AFP in WebAssembly.\rBrowse Classic Macs, GlobalTalk, or local shares right from your browser."),
    },
    {
      type: "vers",
      id: 1,
      name: "Application Version",
      data: makeVers(2, 1, 0, "2.1", "AfterTalk Web 2.1 © Classic Mac OS 9 Platinum"),
    },
    { type: "snd ", id: 128, name: "Startup Chime", data: chimeSnd },
    { type: "PICT", id: 128, name: "Splash Graphic", data: samplePICT },
  ]);

  const readmeRsrc = buildResourceFork([
    { type: "STR ", id: 128, name: "Document Summary", data: new Uint8Array([36, ...encodeMacRoman("Welcome to AfterTalk Web & WebAssembly")]) },
    { type: "TEXT", id: 128, name: "Quick Start", data: encodeMacRoman("Use Chooser to connect via WebSocket Bridge or Local Two-Station Demo.\rDrag files onto Finder to upload (MacBinary .bin preserves resource forks!).") },
    { type: "vers", id: 1, name: "Doc Version", data: makeVers(1, 0, 0, "1.0", "Read Me 1.0") },
  ]);

  const soundRsrc = buildResourceFork([
    { type: "snd ", id: 128, name: "Macintosh Startup Chime", data: chimeSnd },
    { type: "STR#", id: 128, name: "Sound Info", data: makeSTRList(["22050 Hz 8-bit Mono PCM", "Classic Macintosh F-Major Chime"]) },
  ]);

  macHD.addFile(2, "Read Me First", {
    data: "Welcome to AfterTalk Web!\r\rThis Platinum Finder browser connects to Classic Mac AFP servers over AppleTalk (LLAP/ELAP, AARP, DDP, NBP, ATP, ASP, AFP 2.1) using AfterTalkEmbed.wasm and the AfterTalk WebSocket bridge.\r\rTry:\r- Opening 'System Folder' or 'Documents'\r- Inspecting resources on 'AfterTalk Browser' or 'Startup Chime'\r- Dragging & dropping files to upload\r",
    rsrc: readmeRsrc,
    type: "TEXT",
    creator: "ttxt",
    modifiedOffset: -1200,
  });

  macHD.addFile(2, "AfterTalk Browser", {
    data: new Uint8Array(4096),
    rsrc: appRsrc,
    type: "APPL",
    creator: "AFTK",
    modifiedOffset: -300,
  });

  macHD.addFile(2, "Startup Chime", {
    data: new Uint8Array(0),
    rsrc: soundRsrc,
    type: "sfil",
    creator: "movr",
    modifiedOffset: -2400,
  });

  const docs = macHD.addFolder(2, "Documents");
  macHD.addFile(docs.id, "AppleTalk Notes.txt", {
    data: "Inside AppleTalk, Second Edition Reference:\r- Chapter 1: LocalTalk Link Access Protocol (LLAP)\r- Chapter 2: AARP (0x80F3)\r- Chapter 4: DDP Short & Long Headers\r- Chapter 7: NBP Discovery\r- Chapter 13: AFP 2.1 Filing Protocol\r",
    type: "TEXT",
    creator: "ttxt",
    modifiedOffset: -7200,
  });
  macHD.addFile(docs.id, "Desktop Pattern.pict", {
    data: samplePICT,
    rsrc: buildResourceFork([{ type: "PICT", id: 128, name: "Pattern Preview", data: samplePICT }]),
    type: "PICT",
    creator: "ttxt",
    modifiedOffset: -9000,
  });

  const sysFolder = macHD.addFolder(2, "System Folder");
  macHD.addFile(sysFolder.id, "Finder", {
    data: new Uint8Array(8192),
    rsrc: buildResourceFork([
      { type: "ICN#", id: 128, name: "Finder Icon", data: icnSharp },
      { type: "vers", id: 1, name: "Finder Version", data: makeVers(9, 2, 2, "9.2.2", "Mac OS 9.2.2 Finder") },
    ]),
    type: "FNDR",
    creator: "MACS",
    modifiedOffset: -86400 * 5,
  });

  const classics = new DemoVolume(2, "Classic Apps", true);
  classics.addFile(2, "ResEdit 2.1.3", {
    data: new Uint8Array(2048),
    rsrc: appRsrc,
    type: "APPL",
    creator: "RSED",
    modifiedOffset: -86400 * 20,
  });
  classics.addFile(2, "SimpleText", {
    data: new Uint8Array(1024),
    rsrc: readmeRsrc,
    type: "APPL",
    creator: "ttxt",
    modifiedOffset: -86400 * 18,
  });

  return [macHD, classics];
}

// MARK: - Host Volume Backend for Two-Station WASM Mode

const FORK_OPS = new Set([OP.forkRead, OP.forkWrite, OP.forkGetLength, OP.forkSetLength, OP.forkClose, OP.forkFlush]);

/**
 * Answers `AfterTalkEmbed.wasm` server `host_volume_call` records using in-memory
 * `DemoVolume` instances (identical protocol to `Embed/test/harness.mjs`).
 */
export class DemoVolumeHost {
  constructor(volumes) {
    this.volumes = new Map(volumes.map((v) => [v.volumeID, v]));
  }

  writeInfo(w, vol, n) {
    w.u32(n.id).u32(n.parent).u8(n.isDirectory ? 1 : 0).u16(0)
      .u32(n.created >>> 0).u32(n.modified >>> 0)
      .bytes(n.finderInfo)
      .u64(n.isDirectory ? 0 : n.data.length)
      .u64(n.isDirectory ? 0 : n.rsrc.length)
      .u16(n.isDirectory ? vol.children(n.id).length : 0)
      .str(n.name);
  }

  handleCall(op, r) {
    const key = FORK_OPS.has(op) ? (r.v.getUint32(r.o, true) >>> 16) : r.u16();
    const vol = this.volumes.get(key);
    if (!vol) return [AFP_ERROR.paramErr, utf8Enc.encode("no such volume")];

    const w = new RecordWriter();
    try {
      if (FORK_OPS.has(op)) {
        const handle = r.u32();
        const fork = vol.forks.get(handle);
        if (!fork) throw AFP_ERROR.paramErr;
        const node = vol.nodes.get(fork.nodeID);
        if (!node) throw AFP_ERROR.objectNotFound;
        const field = fork.rsrc ? "rsrc" : "data";

        switch (op) {
          case OP.forkRead: {
            const offset = r.u64();
            const len = r.u32();
            w.bytes(node[field].subarray(offset, offset + len));
            break;
          }
          case OP.forkWrite: {
            if (!fork.write) throw AFP_ERROR.accessDenied;
            const offset = r.u64();
            const bytes = r.rest();
            const end = offset + bytes.length;
            if (node[field].length < end) {
              const grown = new Uint8Array(end);
              grown.set(node[field]);
              node[field] = grown;
            }
            node[field].set(bytes, offset);
            node.modified = afpNow();
            w.u64(end);
            break;
          }
          case OP.forkGetLength:
            w.u64(node[field].length);
            break;
          case OP.forkSetLength: {
            if (!fork.write) throw AFP_ERROR.accessDenied;
            const len = r.u64();
            const resized = new Uint8Array(len);
            resized.set(node[field].subarray(0, len));
            node[field] = resized;
            node.modified = afpNow();
            break;
          }
          case OP.forkFlush:
            break;
          case OP.forkClose:
            vol.forks.delete(handle);
            break;
          default:
            return [-2, utf8Enc.encode("unsupported fork op")];
        }
        return [0, w.done()];
      }

      switch (op) {
        case OP.volumeInfo:
          w.u16(vol.readOnly ? 1 : 0).u32(afpNow(-86400 * 30) >>> 0).u32(afpNow() >>> 0)
            .u64(412 * 1024 * 1024).u64(512 * 1024 * 1024).u32(4096);
          break;
        case OP.volumeEnumerate: {
          const dir = vol.resolve(r.u32(), r.str());
          const kids = vol.children(dir.id);
          w.u16(kids.length);
          for (const k of kids) this.writeInfo(w, vol, k);
          break;
        }
        case OP.volumeGetInfo:
          this.writeInfo(w, vol, vol.resolve(r.u32(), r.str()));
          break;
        case OP.volumeCreateFile: {
          const dir = vol.resolve(r.u32(), "");
          const name = r.str();
          if (vol.children(dir.id).some((n) => n.name === name)) throw AFP_ERROR.objectExists;
          vol.addFile(dir.id, name, { data: new Uint8Array(0), type: "????", creator: "????", modifiedOffset: 0 });
          break;
        }
        case OP.volumeCreateDirectory: {
          const dir = vol.resolve(r.u32(), "");
          const name = r.str();
          if (vol.children(dir.id).some((n) => n.name === name)) throw AFP_ERROR.objectExists;
          const created = vol.addFolder(dir.id, name);
          w.u32(created.id);
          break;
        }
        case OP.volumeDelete: {
          const node = vol.resolve(r.u32(), r.str());
          if (node.isDirectory && vol.children(node.id).length > 0) throw AFP_ERROR.dirNotEmpty;
          vol.nodes.delete(node.id);
          break;
        }
        case OP.volumeRename: {
          const node = vol.resolve(r.u32(), r.str());
          const newName = r.str();
          if (vol.children(node.parent).some((n) => n.name === newName && n.id !== node.id)) {
            throw AFP_ERROR.objectExists;
          }
          node.name = newName;
          node.modified = afpNow();
          break;
        }
        case OP.forkOpen: {
          const node = vol.resolve(r.u32(), r.str());
          const rsrc = r.u8() === 1;
          const mode = r.u16();
          if (node.isDirectory) throw AFP_ERROR.objectNotFound;
          const handle = vol.nextForkHandle++;
          vol.forks.set(handle, { handle, nodeID: node.id, rsrc, write: (mode & 2) !== 0 });
          w.u32(handle);
          break;
        }
        case OP.volumeSetInfo: {
          const node = vol.resolve(r.u32(), r.str());
          const bitmap = r.u16();
          r.u16(); r.u32(); r.u32();
          if (bitmap & 0x20) node.finderInfo = r.slice(32);
          break;
        }
        case OP.volumeFlush:
          break;
        default:
          return [AFP_ERROR.callNotSupported, utf8Enc.encode("declined")];
      }
      return [0, w.done()];
    } catch (err) {
      if (typeof err === "number") return [err, utf8Enc.encode(`AFP error ${err}`)];
      throw err;
    }
  }
}

// MARK: - Zero-WASM Fallback Demo Two-Station Client

/**
 * Drop-in fallback implementing the exact `WasmAFPClient` async API against the
 * in-memory `DemoVolume`s so the Platinum Browser UI works immediately even
 * before `AfterTalkEmbed.wasm` is compiled with `Embed/build.sh`.
 */
export class LocalDemoClient {
  constructor() {
    this.volumes = createDemoVolumes();
    this.nextHandle = 1;
  }

  async discover() {
    return [
      {
        object: "Macintosh Quadra 840AV",
        type: "AFPServer",
        zone: "Local Demo",
        network: 65280,
        node: 128,
        socket: 250,
      },
    ];
  }

  async connect() {
    return {
      handle: this.nextHandle++,
      name: "Macintosh Quadra 840AV",
      machine: "Macintosh",
      versions: ["AFPVersion 2.1", "AFPVersion 2.0"],
      uams: ["No User Authent", "Cleartxt Passwrd", "Randnum Exchange", "2-Way Randnum exchange"],
    };
  }

  async login() {
    return;
  }

  async listVolumes() {
    return this.volumes.map((v) => ({ name: v.name, hasPassword: false }));
  }

  async openVolume(_handle, volumeName) {
    const vol = this.volumes.find((v) => v.name === volumeName);
    if (!vol) throw new Error(`Volume not found: ${volumeName}`);
    return {
      volumeID: vol.volumeID,
      attributes: vol.readOnly ? 1 : 0,
      signature: 2,
      created: afpNow(-86400 * 30),
      modified: afpNow(),
      backup: -2147483648,
      bytesFree: 412 * 1024 * 1024,
      bytesTotal: 512 * 1024 * 1024,
      serverTime: afpNow(),
      name: vol.name,
    };
  }

  volByID(volumeID) {
    const v = this.volumes.find((x) => x.volumeID === volumeID);
    if (!v) throw new Error("Volume not open");
    return v;
  }

  async enumerate(_handle, volumeID, dirID) {
    const vol = this.volByID(volumeID);
    return vol.children(dirID).map((n) => ({
      nodeID: n.id,
      parentID: n.parent,
      isDirectory: n.isDirectory,
      attributes: 0,
      created: n.created,
      modified: n.modified,
      backup: -2147483648,
      finderInfo: n.finderInfo,
      dataLength: n.isDirectory ? 0 : n.data.length,
      resourceLength: n.isDirectory ? 0 : n.rsrc.length,
      offspring: n.isDirectory ? vol.children(n.id).length : 0,
      ownerID: 0,
      groupID: 0,
      accessRights: 0,
      name: n.name,
    }));
  }

  async readFork(_handle, volumeID, dirID, name, resourceFork = false) {
    const vol = this.volByID(volumeID);
    const node = vol.resolve(dirID, name);
    return (resourceFork ? node.rsrc : node.data).slice();
  }

  async writeFile(_handle, volumeID, dirID, name, dataBytes, resourceBytes = null, finderInfo = null) {
    const vol = this.volByID(volumeID);
    if (vol.readOnly) throw new Error("Volume is locked (read-only)");
    let node = vol.children(dirID).find((n) => n.name === name);
    if (!node) {
      node = vol.addFile(dirID, name, { data: dataBytes, rsrc: resourceBytes ?? new Uint8Array(0), modifiedOffset: 0 });
    } else {
      node.data = dataBytes.slice();
      if (resourceBytes) node.rsrc = resourceBytes.slice();
      node.modified = afpNow();
    }
    if (finderInfo && finderInfo.length === 32) node.finderInfo = finderInfo.slice();
  }

  async createDirectory(_handle, volumeID, dirID, name) {
    const vol = this.volByID(volumeID);
    if (vol.readOnly) throw new Error("Volume is locked (read-only)");
    if (vol.children(dirID).some((n) => n.name === name)) throw new Error("A folder with that name already exists");
    return vol.addFolder(dirID, name).id;
  }

  async renameItem(_handle, volumeID, dirID, oldName, newName) {
    const vol = this.volByID(volumeID);
    if (vol.readOnly) throw new Error("Volume is locked (read-only)");
    const node = vol.resolve(dirID, oldName);
    if (vol.children(dirID).some((n) => n.name === newName && n.id !== node.id)) {
      throw new Error("An item with that name already exists");
    }
    node.name = newName;
    node.modified = afpNow();
  }

  async deleteItem(_handle, volumeID, dirID, name) {
    const vol = this.volByID(volumeID);
    if (vol.readOnly) throw new Error("Volume is locked (read-only)");
    const node = vol.resolve(dirID, name);
    if (node.isDirectory && vol.children(node.id).length > 0) {
      throw new Error("Folder is not empty");
    }
    vol.nodes.delete(node.id);
  }

  async disconnect() {}
}
