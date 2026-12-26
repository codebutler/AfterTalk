// embed-station.js
// Browser-native ES module driver for `AfterTalkEmbed.wasm` implementing the
// exact 16-byte little-endian record protocol defined in
// `Embed/AfterTalkEmbedKit/Records.swift` and `Embed/README.md`.
//
// Critical invariant from `Embed/README.md`:
// NEVER call back into WASM exports from inside an import (`host_send_frame`,
// `host_event`, `host_volume_call`, `host_log`). Queue inputs/outputs and pump
// via `schedulePump()`.

import { createBrowserWASI } from "./wasi-shim.js";

const utf8Enc = new TextEncoder();
const utf8Dec = new TextDecoder();

export const OP = Object.freeze({
  discover: 0x01,
  serverStart: 0x10,
  serverStop: 0x11,
  serverSessions: 0x12,
  serverMessage: 0x13,
  clientConnect: 0x20,
  clientLoginGuest: 0x21,
  clientVolumes: 0x22,
  clientOpenVolume: 0x23,
  clientList: 0x24,
  clientRead: 0x25,
  clientWrite: 0x26,
  clientRename: 0x27,
  clientDelete: 0x28,
  clientDisconnect: 0x29,
  clientOpenFork: 0x2a,
  clientWriteFork: 0x2b,
  clientCloseFork: 0x2c,
  clientSessions: 0x2d,
  clientServerInfo: 0x2e,
  clientLogin: 0x2f,
  clientOpenVolumeRef: 0x30,
  clientEnumerate: 0x31,
  clientGetInfo: 0x32,
  clientForkOpen: 0x33,
  clientForkRead: 0x34,
  clientForkWrite: 0x35,
  clientForkSetLength: 0x36,
  clientForkFlush: 0x37,
  clientCreateFile: 0x38,
  clientCreateDir: 0x39,
  clientDeleteItem: 0x3a,
  clientRenameItem: 0x3b,
  clientMove: 0x3c,
  clientSetInfo: 0x3d,
  clientGetServerMessage: 0x3e,
  clientCloseVolume: 0x3f,
  volumeInfo: 0x40,
  volumeEnumerate: 0x41,
  volumeGetInfo: 0x42,
  volumeCreateFile: 0x43,
  volumeCreateDirectory: 0x44,
  volumeDelete: 0x45,
  volumeRename: 0x46,
  forkOpen: 0x47,
  forkRead: 0x48,
  forkWrite: 0x49,
  forkGetLength: 0x4a,
  forkSetLength: 0x4b,
  forkClose: 0x4c,
  volumeSetInfo: 0x4d,
  volumeMove: 0x4e,
  dtGetIcon: 0x50,
  dtGetIconInfo: 0x51,
  dtAddIcon: 0x52,
  dtAddAppl: 0x53,
  dtRemoveAppl: 0x54,
  dtGetAppl: 0x55,
  dtGetComment: 0x56,
  dtSetComment: 0x57,
  volumeFlush: 0x58,
  forkFlush: 0x59,
  responseReady: 0x80,
  sessionLost: 0x81,
  serverSessionOpened: 0x82,
  serverSessionClosed: 0x83,
  clientAttention: 0x84,
});

export const AFP_ERROR = Object.freeze({
  accessDenied: -5000,
  badUAM: -5002,
  dirNotEmpty: -5007,
  eofErr: -5009,
  itemNotFound: -5012,
  miscErr: -5014,
  objectExists: -5017,
  objectNotFound: -5018,
  paramErr: -5019,
  userNotAuth: -5023,
  callNotSupported: -5024,
  volLocked: -5031,
});

export class RecordWriter {
  constructor() {
    this.parts = [];
    this.total = 0;
  }
  push(bytes) {
    this.parts.push(bytes);
    this.total += bytes.length;
    return this;
  }
  u8(v) { return this.push(Uint8Array.of(v & 0xff)); }
  u16(v) {
    const b = new Uint8Array(2);
    new DataView(b.buffer).setUint16(0, v & 0xffff, true);
    return this.push(b);
  }
  u32(v) {
    const b = new Uint8Array(4);
    new DataView(b.buffer).setUint32(0, v >>> 0, true);
    return this.push(b);
  }
  i32(v) {
    const b = new Uint8Array(4);
    new DataView(b.buffer).setInt32(0, v | 0, true);
    return this.push(b);
  }
  u64(v) {
    const b = new Uint8Array(8);
    new DataView(b.buffer).setBigUint64(0, BigInt(v), true);
    return this.push(b);
  }
  str(s) {
    const b = utf8Enc.encode(s ?? "");
    return this.u16(b.length).push(b);
  }
  bytes(b) {
    return this.push(b instanceof Uint8Array ? b : new Uint8Array(b));
  }
  done() {
    const out = new Uint8Array(this.total);
    let off = 0;
    for (const p of this.parts) {
      out.set(p, off);
      off += p.length;
    }
    return out;
  }
}

export class RecordReader {
  constructor(bytes) {
    this.b = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes);
    this.v = new DataView(this.b.buffer, this.b.byteOffset, this.b.byteLength);
    this.o = 0;
  }
  u8() { return this.b[this.o++]; }
  u16() { const x = this.v.getUint16(this.o, true); this.o += 2; return x; }
  u32() { const x = this.v.getUint32(this.o, true); this.o += 4; return x; }
  i32() { const x = this.v.getInt32(this.o, true); this.o += 4; return x; }
  u64() { const x = this.v.getBigUint64(this.o, true); this.o += 8; return Number(x); }
  str() {
    const n = this.u16();
    const s = utf8Dec.decode(this.b.subarray(this.o, this.o + n));
    this.o += n;
    return s;
  }
  slice(n) {
    const out = this.b.slice(this.o, this.o + n);
    this.o += n;
    return out;
  }
  rest() {
    const out = this.b.slice(this.o);
    this.o = this.b.length;
    return out;
  }
}

export function encodeRecord({ id = 0, op, status = 0, payload = new Uint8Array(0) }) {
  return new RecordWriter()
    .u32(16 + payload.length)
    .u32(id)
    .u16(op)
    .u16(0)
    .i32(status)
    .bytes(payload)
    .done();
}

export function decodeRecord(bytes) {
  const r = new RecordReader(bytes);
  const length = r.u32();
  const id = r.u32();
  const op = r.u16();
  r.u16(); // flags
  const status = r.i32();
  return { length, id, op, status, payload: bytes.slice(16) };
}

/** Generate a random locally-administered unicast MAC address (02:41:54:xx:xx:xx). */
export function randomStationMAC() {
  const bytes = new Uint8Array(6);
  crypto.getRandomValues(bytes);
  bytes[0] = 0x02; // Locally administered, unicast
  bytes[1] = 0x41; // 'A'
  bytes[2] = 0x54; // 'T'
  return bytes;
}

export function formatMAC(bytes) {
  return Array.from(bytes, (b) => b.toString(16).padStart(2, "0")).join(":");
}

/**
 * Compile `AfterTalkEmbed.wasm` from URL once and return the `WebAssembly.Module`.
 * Returns `null` if the binary is not served (e.g. 404 before `Embed/build.sh`).
 */
export async function loadEmbedWasmModule(url = "/AfterTalkEmbed.wasm") {
  try {
    const resp = await fetch(url, { cache: "no-cache" });
    if (!resp.ok) return null;
    const bytes = await resp.arrayBuffer();
    if (bytes.byteLength < 8) return null;
    const magic = new Uint8Array(bytes, 0, 4);
    if (magic[0] !== 0x00 || magic[1] !== 0x61 || magic[2] !== 0x73 || magic[3] !== 0x6d) {
      return null;
    }
    return await WebAssembly.compile(bytes);
  } catch {
    return null;
  }
}

/**
 * Live browser station wrapping one `AfterTalkEmbed.wasm` reactor instance.
 * Can send/receive Ethernet frames over either a WebSocket binary relay OR an
 * in-browser `LocalWasmSwitch` (for Two-Station Local WASM Mode).
 */
export class WasmStation {
  constructor(wasmModule, { mac = randomStationMAC(), logLevel = 3, onSendFrame, volumeHost = null, onLog = null, onSessionLost = null } = {}) {
    this.mac = mac instanceof Uint8Array ? mac : new Uint8Array(mac);
    this.onSendFrame = onSendFrame;
    this.volumeHost = volumeHost;
    this.onLog = onLog;
    this.onSessionLost = onSessionLost;

    this.inFrames = [];
    this.outFrames = [];
    this.pendingEvents = [];
    this.volumeCalls = [];
    this.volumeReplies = [];
    this.waiting = new Map();
    this.pumpTimer = null;
    this.closed = false;

    const wasi = createBrowserWASI((msg) => onLog?.(3, msg.trim()));
    const copy = (ptr, len) => new Uint8Array(this.x.memory.buffer, ptr, len).slice();

    this.instance = new WebAssembly.Instance(wasmModule, {
      wasi_snapshot_preview1: wasi.wasiImport,
      aftertalk: {
        host_send_frame: (ptr, len) => {
          this.outFrames.push(copy(ptr, len));
        },
        host_log: (level, ptr, len) => {
          if (this.onLog) this.onLog(level, utf8Dec.decode(copy(ptr, len)));
        },
        host_event: (ptr, len) => {
          this.pendingEvents.push(decodeRecord(copy(ptr, len)));
        },
        host_volume_call: (ptr, len) => {
          this.volumeCalls.push(decodeRecord(copy(ptr, len)));
        },
      },
    });
    this.x = this.instance.exports;
    wasi.bindMemory(this.x.memory);
    this.x._initialize();

    const macPtr = this.x.at_alloc(6);
    new Uint8Array(this.x.memory.buffer, macPtr, 6).set(this.mac);
    const openStatus = this.x.at_open(macPtr, logLevel);
    this.x.at_free(macPtr);
    if (openStatus !== 0) {
      throw new Error(`at_open failed with status ${openStatus}`);
    }
  }

  pass(bytes, fn) {
    const ptr = this.x.at_alloc(Math.max(1, bytes.length));
    if (bytes.length > 0) {
      new Uint8Array(this.x.memory.buffer, ptr, bytes.length).set(bytes);
    }
    const res = fn(ptr, bytes.length);
    this.x.at_free(ptr);
    return res;
  }

  receiveFrame(frameBytes) {
    if (this.closed) return;
    this.inFrames.push(frameBytes instanceof Uint8Array ? frameBytes : new Uint8Array(frameBytes));
    this.schedulePump(0);
  }

  request(op, payload = new Uint8Array(0)) {
    if (this.closed) return Promise.reject(new Error("Station is closed"));
    const id = this.pass(encodeRecord({ op, payload }), (p, n) => this.x.at_request(p, n));
    if (id <= 0) {
      return Promise.reject(new Error(`at_request(0x${op.toString(16)}) failed with status ${id}`));
    }
    this.schedulePump(0);
    return new Promise((resolve, reject) => {
      this.waiting.set(id, { resolve, reject, op });
    });
  }

  schedulePump(delayMs = 0) {
    if (this.closed) return;
    if (this.pumpTimer !== null && delayMs > 0) return;
    if (this.pumpTimer !== null) clearTimeout(this.pumpTimer);
    this.pumpTimer = setTimeout(() => {
      this.pumpTimer = null;
      this.pumpOnce();
    }, delayMs);
  }

  pumpOnce() {
    if (this.closed) return;
    // 1. Deliver queued inbound Ethernet frames and host volume replies.
    for (const frame of this.inFrames.splice(0)) {
      this.pass(frame, (p, n) => this.x.at_receive_frame(p, n));
    }
    for (const reply of this.volumeReplies.splice(0)) {
      this.pass(reply, (p, n) => this.x.at_volume_reply(p, n));
    }

    // 2. Run the WASM cooperative reactor executor.
    const waitMs = this.x.at_poll();

    // 3. Emit outbound Ethernet frames queued during `at_poll`.
    for (const out of this.outFrames.splice(0)) {
      this.onSendFrame?.(out);
    }

    // 4. Process events (`responseReady`, `sessionLost`, etc.).
    for (const ev of this.pendingEvents.splice(0)) {
      if (ev.op === OP.responseReady) {
        const ptr = this.x.at_take_response(ev.id);
        if (ptr) {
          const len = new DataView(this.x.memory.buffer).getUint32(ptr, true);
          const raw = new Uint8Array(this.x.memory.buffer, ptr, len).slice();
          this.x.at_free(ptr);
          const resp = decodeRecord(raw);
          const pending = this.waiting.get(ev.id);
          if (pending) {
            this.waiting.delete(ev.id);
            pending.resolve(resp);
          }
        }
      } else if (ev.op === OP.sessionLost) {
        const r = new RecordReader(ev.payload);
        this.onSessionLost?.({ handle: r.u32(), reason: r.u8() });
      }
    }

    // 5. Answer volume calls asynchronously on the NEXT pump turn.
    if (this.volumeHost && this.volumeCalls.length > 0) {
      for (const call of this.volumeCalls.splice(0)) {
        const [status, payload] = this.volumeHost.handleCall(call.op, new RecordReader(call.payload));
        this.volumeReplies.push(encodeRecord({ id: call.id, op: call.op, status, payload }));
      }
      this.schedulePump(0);
      return;
    }

    // 6. Schedule next timer wakeup requested by `at_poll()`.
    if (this.inFrames.length > 0 || waitMs === 0) {
      this.schedulePump(1);
    } else if (waitMs > 0) {
      this.schedulePump(Math.min(waitMs, 250));
    }
  }

  close() {
    if (this.closed) return;
    this.closed = true;
    if (this.pumpTimer !== null) {
      clearTimeout(this.pumpTimer);
      this.pumpTimer = null;
    }
    try {
      this.x.at_close();
    } catch {
      // Ignore teardown errors
    }
    for (const [, p] of this.waiting) {
      p.reject(new Error("Station closed"));
    }
    this.waiting.clear();
  }
}

/**
 * High-level AFP Client facade speaking the `AfterTalkEmbed.wasm` client ops
 * (`discover`, `clientConnect`, `clientLogin`, `clientVolumes`, `clientOpenVolumeRef`,
 * `clientEnumerate`, `clientForkOpen`/`clientForkRead`/`clientForkWrite`/`clientCloseFork`,
 * `clientCreateFile`, `clientCreateDir`, `clientRenameItem`, `clientDeleteItem`, `clientSetInfo`).
 */
export class WasmAFPClient {
  constructor(station) {
    this.station = station;
  }

  async callOk(op, payload, label) {
    const resp = await this.station.request(op, payload);
    if (resp.status !== 0) {
      const detail = utf8Dec.decode(resp.payload);
      throw new Error(`${label} failed (status ${resp.status}${detail ? `: ${detail}` : ""})`);
    }
    return new RecordReader(resp.payload);
  }

  async discover(timeoutMs = 1500, type = "AFPServer") {
    const r = await this.callOk(
      OP.discover,
      new RecordWriter().u32(timeoutMs).str(type).done(),
      "NBP Discover"
    );
    const count = r.u16();
    const list = [];
    for (let i = 0; i < count; i++) {
      list.push({
        object: r.str(),
        type: r.str(),
        zone: r.str(),
        network: r.u16(),
        node: r.u8(),
        socket: r.u8(),
      });
    }
    return list;
  }

  async connect(server) {
    const r = await this.callOk(
      OP.clientConnect,
      new RecordWriter().u16(server.network).u8(server.node).u8(server.socket).done(),
      "AFP Connect"
    );
    const handle = r.u32();
    const name = r.str();
    const machine = r.str();
    const versions = Array.from({ length: r.u8() }, () => r.str());
    const uams = Array.from({ length: r.u8() }, () => r.str());
    return { handle, name, machine, versions, uams };
  }

  async login(handle, { uam = 0, username = "", password = "" } = {}) {
    const pwBytes = uam === 0 ? new Uint8Array(0) : utf8Enc.encode(password).subarray(0, 8);
    await this.callOk(
      OP.clientLogin,
      new RecordWriter().u32(handle).u8(uam).str(username).u8(pwBytes.length).bytes(pwBytes).done(),
      "AFP Login"
    );
  }

  async listVolumes(handle) {
    const r = await this.callOk(OP.clientVolumes, new RecordWriter().u32(handle).done(), "List Volumes");
    const count = r.u16();
    return Array.from({ length: count }, () => ({
      hasPassword: (r.u8() & 1) !== 0,
      name: r.str(),
    }));
  }

  async openVolume(handle, volumeName, password = "") {
    const pw = utf8Enc.encode(password).subarray(0, 8);
    const r = await this.callOk(
      OP.clientOpenVolumeRef,
      new RecordWriter().u32(handle).str(volumeName).u8(pw.length).bytes(pw).done(),
      "Open Volume"
    );
    return {
      volumeID: r.u16(),
      attributes: r.u16(),
      signature: r.u16(),
      created: r.i32(),
      modified: r.i32(),
      backup: r.i32(),
      bytesFree: r.u32(),
      bytesTotal: r.u32(),
      serverTime: r.i32(),
      name: volumeName,
    };
  }

  async enumerate(handle, volumeID, dirID) {
    const items = [];
    let startIndex = 1;
    while (true) {
      const resp = await this.station.request(
        OP.clientEnumerate,
        new RecordWriter().u32(handle).u16(volumeID).u32(dirID).str("").u16(startIndex).u16(64).u16(0).done()
      );
      if (resp.status === AFP_ERROR.objectNotFound) break;
      if (resp.status !== 0) {
        const detail = utf8Dec.decode(resp.payload);
        throw new Error(`Enumerate failed (${resp.status}${detail ? `: ${detail}` : ""})`);
      }
      const r = new RecordReader(resp.payload);
      const count = r.u16();
      if (count === 0) break;
      for (let i = 0; i < count; i++) {
        items.push({
          nodeID: r.u32(),
          parentID: r.u32(),
          isDirectory: (r.u8() & 1) !== 0,
          attributes: r.u16(),
          created: r.i32(),
          modified: r.i32(),
          backup: r.i32(),
          finderInfo: r.slice(32),
          dataLength: r.u32(),
          resourceLength: r.u32(),
          offspring: r.u16(),
          ownerID: r.u32(),
          groupID: r.u32(),
          accessRights: r.u32(),
          name: r.str(),
        });
      }
      startIndex += count;
    }
    return items;
  }

  async readFork(handle, volumeID, dirID, name, resourceFork = false) {
    const openR = await this.callOk(
      OP.clientForkOpen,
      new RecordWriter().u32(handle).u16(volumeID).u32(dirID).str(name).u8(resourceFork ? 1 : 0).u16(0x0001).done(),
      "Open Fork"
    );
    const forkRef = openR.u16();
    const forkLen = openR.u32();
    try {
      const chunks = [];
      let offset = 0;
      const chunkMax = 65536;
      while (offset < forkLen) {
        const toRead = Math.min(chunkMax, forkLen - offset);
        const readR = await this.callOk(
          OP.clientForkRead,
          new RecordWriter().u32(handle).u16(forkRef).u32(offset).u32(toRead).done(),
          "Read Fork"
        );
        const bytes = readR.rest();
        if (bytes.length === 0) break;
        chunks.push(bytes);
        offset += bytes.length;
      }
      const out = new Uint8Array(offset);
      let pos = 0;
      for (const c of chunks) {
        out.set(c, pos);
        pos += c.length;
      }
      return out;
    } finally {
      await this.station.request(OP.clientCloseFork, new RecordWriter().u32(handle).u16(forkRef).done());
    }
  }

  async writeFile(handle, volumeID, dirID, name, dataBytes, resourceBytes = null, finderInfo = null) {
    const createResp = await this.station.request(
      OP.clientCreateFile,
      new RecordWriter().u32(handle).u16(volumeID).u32(dirID).str(name).done()
    );
    if (createResp.status !== 0 && createResp.status !== AFP_ERROR.objectExists) {
      throw new Error(`Create file failed (status ${createResp.status})`);
    }
    await this.writeFork(handle, volumeID, dirID, name, false, dataBytes);
    if (resourceBytes && resourceBytes.length > 0) {
      await this.writeFork(handle, volumeID, dirID, name, true, resourceBytes);
    }
    if (finderInfo && finderInfo.length === 32) {
      await this.station.request(
        OP.clientSetInfo,
        new RecordWriter()
          .u32(handle).u16(volumeID).u32(dirID).str(name)
          .u16(0x0020).u16(0).i32(0).i32(0).i32(0).bytes(finderInfo)
          .done()
      );
    }
  }

  async writeFork(handle, volumeID, dirID, name, resourceFork, bytes) {
    const openR = await this.callOk(
      OP.clientForkOpen,
      new RecordWriter().u32(handle).u16(volumeID).u32(dirID).str(name).u8(resourceFork ? 1 : 0).u16(0x0003).done(),
      "Open Fork for Write"
    );
    const forkRef = openR.u16();
    try {
      await this.callOk(
        OP.clientForkSetLength,
        new RecordWriter().u32(handle).u16(forkRef).u32(0).done(),
        "Truncate Fork"
      );
      const chunkMax = 65536;
      let offset = 0;
      while (offset < bytes.length) {
        const slice = bytes.subarray(offset, Math.min(bytes.length, offset + chunkMax));
        const wr = await this.callOk(
          OP.clientForkWrite,
          new RecordWriter().u32(handle).u16(forkRef).u32(offset).bytes(slice).done(),
          "Write Fork"
        );
        offset = wr.u32();
      }
      await this.callOk(OP.clientForkFlush, new RecordWriter().u32(handle).u16(forkRef).done(), "Flush Fork");
    } finally {
      await this.station.request(OP.clientCloseFork, new RecordWriter().u32(handle).u16(forkRef).done());
    }
  }

  async createDirectory(handle, volumeID, dirID, name) {
    const r = await this.callOk(
      OP.clientCreateDir,
      new RecordWriter().u32(handle).u16(volumeID).u32(dirID).str(name).done(),
      "Create Folder"
    );
    return r.u32();
  }

  async renameItem(handle, volumeID, dirID, oldName, newName) {
    await this.callOk(
      OP.clientRenameItem,
      new RecordWriter().u32(handle).u16(volumeID).u32(dirID).str(oldName).str(newName).done(),
      "Rename"
    );
  }

  async deleteItem(handle, volumeID, dirID, name) {
    await this.callOk(
      OP.clientDeleteItem,
      new RecordWriter().u32(handle).u16(volumeID).u32(dirID).str(name).done(),
      "Delete"
    );
  }

  async disconnect(handle) {
    await this.station.request(OP.clientDisconnect, new RecordWriter().u32(handle).done());
  }
}
