// Shared harness for the AfterTalkEmbed proofs: the record format, an
// in-memory host volume, one module instance per station, an Ethernet switch
// joining them, and a pump that runs every station until a promise settles.
//
// The harness never calls into a module from inside one of its imports:
// frames, events and volume calls are queued and handled by the pump loop,
// and volume replies are delivered on a later turn, as an async host would.
//
// Each station counts its at_poll calls, the longest one, and how often it
// returned 0 ("call again now"), so busy polling shows up in the transcript.

import { readFileSync } from "node:fs";
import { WASI } from "node:wasi";
import assert from "node:assert/strict";

const wasmPath = process.argv[2];
if (!wasmPath) {
  console.error(`usage: node ${process.argv[1]} <AfterTalkEmbed.wasm>`);
  process.exit(2);
}
export const logLevel = Number(process.env.AT_LOG ?? 3);
export const module = await WebAssembly.compile(readFileSync(wasmPath));
export const t0 = performance.now();
export const ts = () => `${(performance.now() - t0).toFixed(0).padStart(6)}ms`;
export const say = (line) => console.log(`${ts()} ${line}`);

// ── ABI surface: the exact import/export lists the module declares ──────
const EXPECTED_IMPORTS = [
  "aftertalk.host_event",
  "aftertalk.host_log",
  "aftertalk.host_send_frame",
  "aftertalk.host_volume_call",
];
const EXPECTED_EXPORTS = [
  "_initialize",
  "at_alloc",
  "at_close",
  "at_free",
  "at_open",
  "at_poll",
  "at_receive_frame",
  "at_request",
  "at_take_response",
  "at_volume_reply",
  "memory",
];
const imports = WebAssembly.Module.imports(module).map((i) => `${i.module}.${i.name}`);
const exports = WebAssembly.Module.exports(module).map((e) => e.name).sort();
const wasiImports = imports.filter((i) => i.startsWith("wasi_snapshot_preview1.")).sort();
say(`imports: ${imports.filter((i) => !i.startsWith("wasi_")).sort().join(", ")}`);
say(`WASI imports: ${wasiImports.map((i) => i.split(".")[1]).join(", ")}`);
say(`exports: ${exports.join(", ")}`);
assert.deepEqual(imports.filter((i) => !i.startsWith("wasi_")).sort(), EXPECTED_IMPORTS);
assert.deepEqual(exports, EXPECTED_EXPORTS);

// ── Records (see Sources/AfterTalkEmbedKit/Records.swift) ─────────────────
export const OP = {
  discover: 0x01, serverStart: 0x10, serverStop: 0x11,
  clientConnect: 0x20, clientLoginGuest: 0x21, clientVolumes: 0x22, clientOpenVolume: 0x23,
  clientList: 0x24, clientRead: 0x25, clientWrite: 0x26, clientRename: 0x27, clientDelete: 0x28,
  clientDisconnect: 0x29, clientOpenFork: 0x2a, clientWriteFork: 0x2b, clientCloseFork: 0x2c,
  clientSessions: 0x2d, clientServerInfo: 0x2e,
  volumeInfo: 0x40, volumeEnumerate: 0x41, volumeGetInfo: 0x42, volumeCreateFile: 0x43,
  volumeCreateDirectory: 0x44, volumeDelete: 0x45, volumeRename: 0x46,
  forkOpen: 0x47, forkRead: 0x48, forkWrite: 0x49, forkGetLength: 0x4a, forkSetLength: 0x4b, forkClose: 0x4c,
  volumeSetInfo: 0x4d, volumeMove: 0x4e,
  dtGetIcon: 0x50, dtGetIconInfo: 0x51, dtAddIcon: 0x52, dtAddAppl: 0x53, dtRemoveAppl: 0x54, dtGetAppl: 0x55,
  dtGetComment: 0x56, dtSetComment: 0x57, volumeFlush: 0x58, forkFlush: 0x59,
  serverSessions: 0x12, serverMessage: 0x13,
  responseReady: 0x80, sessionLost: 0x81, serverSessionOpened: 0x82, serverSessionClosed: 0x83,
};
const FORK_OPS = new Set([0x48, 0x49, 0x4a, 0x4b, 0x4c, 0x59]);
export const STATUS = { malformed: -1, unknownOp: -2, badState: -3, failed: -4, timedOut: -5, noSession: -6, sessionLost: -7 };
export const AFP = {
  accessDenied: -5000, authContinue: -5001, badUAM: -5002, cantMove: -5005, dirNotEmpty: -5007, diskFull: -5008, itemNotFound: -5012,
  objectExists: -5017, objectNotFound: -5018, paramErr: -5019, userNotAuth: -5023, callNotSupported: -5024,
  iconTypeErr: -5030, volLocked: -5031, miscErr: -5014, serverGoingDown: -5027, eofErr: -5009,
};
// Client ops by volume reference and directory ID, and the attention event.
Object.assign(OP, {
  clientLogin: 0x2f, clientOpenVolumeRef: 0x30, clientEnumerate: 0x31, clientGetInfo: 0x32,
  clientForkOpen: 0x33, clientForkRead: 0x34, clientForkWrite: 0x35, clientForkSetLength: 0x36,
  clientForkFlush: 0x37, clientCreateFile: 0x38, clientCreateDir: 0x39, clientDeleteItem: 0x3a,
  clientRenameItem: 0x3b, clientMove: 0x3c, clientSetInfo: 0x3d, clientGetServerMessage: 0x3e,
  clientCloseVolume: 0x3f, clientAttention: 0x84,
});
Object.assign(AFP, { badUAM: -5002, bitmapErr: -5004, eofErr: -5009, userNotAuth: -5023 });
export const utf8 = new TextEncoder();
export const text = new TextDecoder();

export class Writer {
  parts = [];
  u8(v) { this.parts.push(Uint8Array.of(v)); return this; }
  u16(v) { const b = new Uint8Array(2); new DataView(b.buffer).setUint16(0, v, true); this.parts.push(b); return this; }
  u32(v) { const b = new Uint8Array(4); new DataView(b.buffer).setUint32(0, v >>> 0, true); this.parts.push(b); return this; }
  u64(v) { const b = new Uint8Array(8); new DataView(b.buffer).setBigUint64(0, BigInt(v), true); this.parts.push(b); return this; }
  str(s) { const b = utf8.encode(s); this.u16(b.length); this.parts.push(b); return this; }
  bytes(b) { this.parts.push(Uint8Array.from(b)); return this; }
  done() { return Buffer.concat(this.parts); }
}
export class Reader {
  constructor(b) { this.b = b; this.v = new DataView(b.buffer, b.byteOffset, b.byteLength); this.o = 0; }
  u8() { return this.b[this.o++]; }
  u16() { const x = this.v.getUint16(this.o, true); this.o += 2; return x; }
  u32() { const x = this.v.getUint32(this.o, true); this.o += 4; return x; }
  i32() { const x = this.v.getInt32(this.o, true); this.o += 4; return x; }
  u64() { const x = this.v.getBigUint64(this.o, true); this.o += 8; return Number(x); }
  str() { const n = this.u16(); const s = text.decode(this.b.subarray(this.o, this.o + n)); this.o += n; return s; }
  rest() { const r = this.b.subarray(this.o); this.o = this.b.length; return r; }
}
export function record({ id = 0, op, status = 0, payload = new Uint8Array() }) {
  const w = new Writer().u32(16 + payload.length).u32(id).u16(op).u16(0).u32(status >>> 0);
  return Buffer.concat([w.done(), payload]);
}
export function parseRecord(b) {
  const r = new Reader(b);
  const length = r.u32(), id = r.u32(), op = r.u16(); r.u16();
  const status = r.i32();
  assert.equal(length, b.length, "record length");
  return { id, op, status, payload: b.subarray(16) };
}

// ── In-memory volume: the host side of the volume interface ─────────────
// Deliberately permissive: it never refuses a write, so the read-only steps
// prove the module enforces access before the host is asked.
export class MemoryVolume {
  constructor(volumeID, name, files) {
    this.volumeID = volumeID;
    this.name = name;
    this.nodes = new Map([[2, { id: 2, parent: 1, name, dir: true }]]);
    this.next = 3;
    this.forks = new Map();
    this.nextFork = (volumeID << 16) + 1;
    this.calls = [];
    this.closeReasons = [];
    this.failOps = new Map();
    for (const [path, data] of Object.entries(files)) {
      let parent = 2;
      const parts = path.split("/");
      for (const [i, part] of parts.entries()) {
        const existing = this.children(parent).find((n) => n.name === part);
        if (existing) { parent = existing.id; continue; }
        const dir = i < parts.length - 1;
        const node = { id: this.next++, parent, name: part, dir, data: new Uint8Array(dir ? 0 : 0), rsrc: new Uint8Array() };
        if (!dir) node.data = Uint8Array.from(data);
        this.nodes.set(node.id, node);
        parent = node.id;
      }
    }
  }
  children(id) { return [...this.nodes.values()].filter((n) => n.parent === id); }
  // A file whose name is taken as it is (it may contain `/`).
  addFile(parent, name, data) {
    const node = { id: this.next++, parent, name, dir: false, data: Uint8Array.from(data), rsrc: new Uint8Array() };
    this.nodes.set(node.id, node);
    return node;
  }
  // The Desktop database calls; a volume with `declineDesktop` answers
  // -5024 to every one (the module then keeps that data in memory).
  desktop(op, r, w) {
    if (this.declineDesktop) return [AFP.callNotSupported, utf8.encode("declined")];
    this.dt ??= { icons: new Map(), appls: [], comments: new Map() };
    const dt = this.dt;
    switch (op) {
      case OP.dtGetIcon: {
        const icon = dt.icons.get(`${r.u32()}/${r.u32()}/${r.u8()}`);
        if (!icon) return [AFP.itemNotFound, new Uint8Array()];
        w.u32(icon.tag).bytes(icon.bitmap);
        break;
      }
      case OP.dtGetIconInfo: {
        const creator = r.u32(), index = r.u16();
        const icons = [...dt.icons.entries()].filter(([k]) => k.startsWith(`${creator}/`));
        if (index < 1 || index > icons.length) return [AFP.itemNotFound, new Uint8Array()];
        const [key, icon] = icons[index - 1];
        const [, type, iconType] = key.split("/").map(Number);
        w.u32(icon.tag).u32(type).u8(iconType).u16(icon.bitmap.length);
        break;
      }
      case OP.dtAddIcon: {
        const key = `${r.u32()}/${r.u32()}/${r.u8()}`, tag = r.u32(), bitmap = Uint8Array.from(r.rest());
        const old = dt.icons.get(key);
        if (old && old.bitmap.length !== bitmap.length) return [AFP.iconTypeErr, new Uint8Array()];
        dt.icons.set(key, { tag, bitmap });
        break;
      }
      case OP.dtAddAppl: {
        const creator = r.u32(), tag = r.u32(), dir = r.u32(), name = r.str();
        dt.appls = dt.appls.filter((a) => !(a.creator === creator && a.dir === dir && a.name === name));
        dt.appls.push({ creator, tag, dir, name });
        break;
      }
      case OP.dtRemoveAppl: {
        const creator = r.u32(), dir = r.u32(), name = r.str();
        const before = dt.appls.length;
        dt.appls = dt.appls.filter((a) => !(a.creator === creator && a.dir === dir && a.name === name));
        if (dt.appls.length === before) return [AFP.itemNotFound, new Uint8Array()];
        break;
      }
      case OP.dtGetAppl: {
        const creator = r.u32(), index = r.u16();
        const list = dt.appls.filter((a) => a.creator === creator);
        if (index < 1 || index > list.length) return [AFP.itemNotFound, new Uint8Array()];
        const a = list[index - 1];
        w.u32(a.tag).u32(a.dir).str(a.name);
        break;
      }
      case OP.dtGetComment: {
        const c = dt.comments.get(r.u32());
        if (!c) return [AFP.itemNotFound, new Uint8Array()];
        w.bytes(c);
        break;
      }
      case OP.dtSetComment: {
        const node = r.u32(), text = Uint8Array.from(r.rest());
        if (text.length === 0) { if (!dt.comments.delete(node)) return [AFP.itemNotFound, new Uint8Array()]; }
        else dt.comments.set(node, text);
        break;
      }
    }
    return [0, w.done()];
  }
  find(path) {
    let node = this.nodes.get(2);
    for (const part of path.split("/").filter(Boolean)) {
      node = this.children(node.id).find((n) => n.name === part);
      if (!node) return undefined;
    }
    return node;
  }
  resolve(dirID, path) {
    let node = this.nodes.get(dirID);
    if (!node) throw AFP.objectNotFound;
    if (path === "" || (dirID === 2 && path === this.name)) return node;
    // One name element, never a path: on a Mac `/` is a name character.
    node = this.children(node.id).find((n) => n.name === path);
    if (!node) throw AFP.objectNotFound;
    return node;
  }
  info(w, n) {
    w.u32(n.id).u32(n.parent).u8(n.dir ? 1 : 0).u16(0).u32(0).u32(0).bytes(n.finder ?? new Uint8Array(32));
    w.u64(n.dir ? 0 : n.data.length).u64(n.dir ? 0 : n.rsrc.length).u16(n.dir ? this.children(n.id).length : 0).str(n.name);
  }
  // Returns [status, payload].
  call(op, r) {
    const w = new Writer();
    const name = Object.keys(OP).find((k) => OP[k] === op);
    this.calls.push(name);
    if (this.failOps.has(op)) return [this.failOps.get(op), new Uint8Array()];
    try {
      if (FORK_OPS.has(op)) {
        const fork = this.forks.get(r.u32());
        if (!fork) throw AFP.paramErr;
        const node = this.nodes.get(fork.node);
        const key = fork.rsrc ? "rsrc" : "data";
        switch (op) {
          case OP.forkRead: {
            const offset = r.u64(), length = r.u32();
            w.bytes(node[key].subarray(offset, offset + length));
            break;
          }
          case OP.forkWrite: {
            const offset = r.u64(), data = r.rest();
            const end = offset + data.length;
            if (!fork.write) throw AFP.accessDenied;
            if (node[key].length < end) { const grown = new Uint8Array(end); grown.set(node[key]); node[key] = grown; }
            node[key].set(data, offset);
            w.u64(end);
            break;
          }
          case OP.forkGetLength: w.u64(node[key].length); break;
          case OP.forkSetLength: { const n = r.u64(); const b = new Uint8Array(n); b.set(node[key].subarray(0, n)); node[key] = b; break; }
          case OP.forkFlush: break;
          case OP.forkClose: {
            const reason = r.o < r.b.length ? r.u8() : 0;
            this.closeReasons.push({ handle: fork.handle, reason });
            this.forks.delete(fork.handle);
            break;
          }
          default: throw AFP.paramErr;
        }
        return [0, w.done()];
      }
      switch (op) {
        case OP.volumeInfo: w.u16(0).u32(0).u32(0).u64(1 << 30).u64(2 << 30).u32(4096); break;
        case OP.volumeEnumerate: {
          const dir = this.resolve(r.u32(), r.str());
          const kids = this.children(dir.id);
          w.u16(kids.length);
          for (const k of kids) this.info(w, k);
          break;
        }
        case OP.volumeGetInfo: this.info(w, this.resolve(r.u32(), r.str())); break;
        case OP.volumeCreateFile: {
          const dir = this.resolve(r.u32(), ""), name = r.str();
          if (this.children(dir.id).some((n) => n.name === name)) throw AFP.objectExists;
          const node = { id: this.next++, parent: dir.id, name, dir: false, data: new Uint8Array(), rsrc: new Uint8Array() };
          this.nodes.set(node.id, node);
          break;
        }
        case OP.volumeCreateDirectory: {
          const dir = this.resolve(r.u32(), ""), name = r.str();
          const node = { id: this.next++, parent: dir.id, name, dir: true };
          this.nodes.set(node.id, node);
          w.u32(node.id);
          break;
        }
        case OP.volumeDelete: {
          const node = this.resolve(r.u32(), r.str());
          if (node.dir && this.children(node.id).length) throw AFP.dirNotEmpty;
          this.nodes.delete(node.id);
          break;
        }
        case OP.volumeRename: {
          const node = this.resolve(r.u32(), r.str()), name = r.str();
          if (this.children(node.parent).some((n) => n.name === name)) throw AFP.objectExists;
          node.name = name;
          break;
        }
        case OP.forkOpen: {
          const node = this.resolve(r.u32(), r.str());
          const rsrc = r.u8() === 1, mode = r.u16();
          if (node.dir) throw AFP.objectNotFound;
          const handle = this.nextFork++;
          this.forks.set(handle, { handle, node: node.id, rsrc, write: (mode & 2) !== 0 });
          w.u32(handle);
          break;
        }
        case OP.volumeSetInfo: {
          const node = this.resolve(r.u32(), r.str());
          const bitmap = r.u16(); r.u16(); r.u32(); r.u32();
          if (bitmap & 0x20) node.finder = Uint8Array.from(r.b.subarray(r.o, r.o + 32));
          break;
        }
        case OP.volumeMove: {
          if (!this.canMove) return [STATUS.unknownOp, utf8.encode("no move")];
          const node = this.resolve(r.u32(), r.str());
          const dest = this.resolve(r.u32(), "");
          const name = r.str() || node.name;
          if (!dest.dir) throw AFP.objectNotFound;
          for (let p = dest; p; p = this.nodes.get(p.parent)) if (p.id === node.id) throw AFP.cantMove;
          if (this.children(dest.id).some((n) => n.name === name && n !== node)) throw AFP.objectExists;
          node.parent = dest.id; node.name = name;
          break;
        }
        case OP.volumeFlush:
          break;
        default:
          if (op >= OP.dtGetIcon && op <= OP.dtSetComment) return this.desktop(op, r, w);
          // A volume call this host does not implement.
          return [STATUS.unknownOp, utf8.encode("unknown op")];
      }
      return [0, w.done()];
    } catch (e) {
      if (typeof e === "number") return [e, utf8.encode(`${name} failed`)];
      throw e;
    }
  }
}

// Routes each volume call to its volume: by volume ID, or by the fork
// handle's high 16 bits.
export class VolumeHost {
  constructor(...volumes) { this.volumes = new Map(volumes.map((v) => [v.volumeID, v])); }
  call(op, r) {
    const key = FORK_OPS.has(op) ? r.v.getUint32(r.o, true) >>> 16 : r.u16();
    const volume = this.volumes.get(key);
    if (!volume) return [AFP.paramErr, utf8.encode("no such volume")];
    return volume.call(op, r);
  }
}

// Which WASI functions the module actually calls (it declares more).
export const wasiCalls = {};

// ── A station: one module instance ─────────────────────────────────────
export class Station {
  constructor(name, mac, volume) {
    this.name = name;
    this.mac = Buffer.from(mac);
    this.volume = volume;
    this.outFrames = [];
    this.inFrames = [];
    this.volumeCalls = [];
    this.volumeReplies = [];
    this.waiting = new Map(); // request id → resolve
    this.wait = -1;
    this.framesIn = 0;
    this.framesOut = 0;
    this.lost = [];
    this.polls = 0;
    this.zeroPolls = 0;
    this.pollMs = 0;
    this.maxPollMs = 0;
    const wasi = new WASI({ version: "preview1", args: [], env: {} });
    const wasiImport = Object.fromEntries(Object.entries(wasi.wasiImport).map(([k, f]) =>
      [k, (...a) => { wasiCalls[k] = (wasiCalls[k] ?? 0) + 1; return f(...a); }]));
    const copy = (p, n) => Buffer.from(new Uint8Array(this.x.memory.buffer, p, n));
    this.instance = new WebAssembly.Instance(module, {
      wasi_snapshot_preview1: wasiImport,
      aftertalk: {
        host_send_frame: (p, n) => { this.framesOut++; this.outFrames.push(copy(p, n)); },
        host_log: (level, p, n) => console.log(`${ts()} ${this.name} log${level} ${copy(p, n).toString()}`),
        // A host switches on the event's op: responses and session losses.
        host_event: (p, n) => {
          const event = parseRecord(copy(p, n));
          if (event.op === OP.responseReady) this.events = (this.events ?? []).concat(event);
          else if (event.op === OP.clientAttention) {
            const r = new Reader(event.payload);
            (this.attentions ??= []).push({ handle: r.u32(), code: r.u16(), minutes: r.u16(), flags: r.u8(), at: performance.now() });
          } else if (event.op === OP.serverSessionOpened || event.op === OP.serverSessionClosed) {
            (this.serverEvents ??= []).push({ op: event.op, payload: event.payload, at: performance.now() });
          } else if (event.op === OP.sessionLost) {
            const r = new Reader(event.payload);
            this.lost.push({ handle: r.u32(), reason: r.u8(), status: event.status, at: performance.now() });
          } else assert.fail(`unexpected event op ${event.op}`);
        },
        host_volume_call: (p, n) => this.volumeCalls.push(parseRecord(copy(p, n))),
      },
    });
    this.x = this.instance.exports;
    wasi.initialize(this.instance);
    const ptr = this.x.at_alloc(6);
    new Uint8Array(this.x.memory.buffer, ptr, 6).set(this.mac);
    assert.equal(this.x.at_open(ptr, logLevel), 0);
    this.x.at_free(ptr);
  }
  releaseDeferred() { this.volumeCalls.unshift(...(this.deferred ?? []).splice(0)); }
  close() { assert.equal(this.x.at_close(), 0); }
  reopen() {
    const ptr = this.x.at_alloc(6);
    new Uint8Array(this.x.memory.buffer, ptr, 6).set(this.mac);
    assert.equal(this.x.at_open(ptr, logLevel), 0);
    this.x.at_free(ptr);
  }
  pass(bytes, fn) {
    const ptr = this.x.at_alloc(bytes.length);
    new Uint8Array(this.x.memory.buffer, ptr, bytes.length).set(bytes);
    const result = fn(ptr, bytes.length);
    this.x.at_free(ptr);
    return result;
  }
  pollStats() {
    return `${this.name}: ${this.polls} polls, ${this.zeroPolls} returned 0, total ${this.pollMs.toFixed(0)} ms, max ${this.maxPollMs.toFixed(1)} ms`;
  }
  request(op, payload = new Uint8Array()) {
    const id = this.pass(record({ op, payload }), (p, n) => this.x.at_request(p, n));
    assert.ok(id > 0, `at_request returned ${id}`);
    return new Promise((resolve) => this.waiting.set(id, resolve));
  }
  // One turn: hand in what is queued, run the module, collect what it did.
  turn() {
    for (const frame of this.inFrames.splice(0)) { this.framesIn++; this.pass(frame, (p, n) => this.x.at_receive_frame(p, n)); }
    for (const reply of this.volumeReplies.splice(0)) assert.equal(this.pass(reply, (p, n) => this.x.at_volume_reply(p, n)), 0);
    const started = performance.now();
    this.wait = this.x.at_poll();
    const took = performance.now() - started;
    this.polls++;
    this.pollMs += took;
    if (took > this.maxPollMs) this.maxPollMs = took;
    if (this.wait === 0) this.zeroPolls++;
    for (const event of (this.events ?? []).splice(0)) {
      const ptr = this.x.at_take_response(event.id);
      assert.ok(ptr, `response ${event.id} not ready`);
      const length = new DataView(this.x.memory.buffer).getUint32(ptr, true);
      const response = parseRecord(Buffer.from(new Uint8Array(this.x.memory.buffer, ptr, length)));
      this.x.at_free(ptr);
      this.waiting.get(event.id)?.(response);
      this.waiting.delete(event.id);
    }
    // Volume calls are answered on the NEXT turn, never inside the import.
    // `holdVolume` keeps them unanswered (a slow disk), so requests that
    // need them stay in flight.
    if (this.holdVolume) return;
    for (const call of this.volumeCalls.splice(0)) {
      // `deferOps`: calls of these ops wait (a host slow to answer one
      // kind of call) until `releaseDeferred`.
      if (this.deferOps?.has(call.op)) { (this.deferred ??= []).push(call); continue; }
      const [status, payload] = this.volume.call(call.op, new Reader(call.payload));
      this.volumeReplies.push(record({ id: call.id, op: call.op, status, payload }));
    }
  }
}

// ── The segment: a switch that forwards by destination MAC ──────────────
export const stations = [];
export const taps = []; // extra listeners: { mac, frames }
// Frame filters, in order: (frame, from) → a replacement frame, null to drop
// it, or undefined to pass it on unchanged (a link that alters or loses frames).
export const filters = [];
export function route() {
  let moved = 0;
  for (const from of stations) {
    for (let frame of from.outFrames.splice(0)) {
      moved++;
      for (const filter of filters) {
        const out = filter(frame, from);
        if (out !== undefined) frame = out;
        if (frame === null) break;
      }
      if (frame === null) continue;
      const dst = frame.subarray(0, 6);
      const multicast = (dst[0] & 1) === 1;
      for (const to of stations) if (to !== from && (multicast || dst.equals(to.mac))) to.inFrames.push(frame);
      for (const tap of taps) if (tap.promiscuous || multicast || dst.equals(tap.mac)) tap.onFrame(frame);
    }
  }
  return moved;
}
export async function pumpUntil(promise, label, limitMs = 30000) {
  let settled = false, value;
  promise.then((v) => { settled = true; value = v; });
  const end = performance.now() + limitMs;
  while (!settled) {
    if (performance.now() > end) throw new Error(`${label}: no response after ${limitMs} ms`);
    for (const s of stations) s.turn();
    const moved = route();
    const busy = moved > 0 || stations.some((s) => s.inFrames.length || s.volumeReplies.length || s.wait === 0);
    await new Promise((r) => (busy ? setImmediate(r) : setTimeout(r, Math.max(1, Math.min(50, ...stations.map((s) => (s.wait < 0 ? 50 : s.wait)))))));
  }
  return value;
}

export const steps = [];
export async function step(label, fn) {
  const start = performance.now();
  try {
    const detail = await fn();
    steps.push([label, "PASS"]);
    say(`PASS ${label}${detail ? ` — ${detail}` : ""} (${(performance.now() - start).toFixed(0)} ms)`);
  } catch (error) {
    steps.push([label, "FAIL"]);
    say(`FAIL ${label}: ${error.stack ?? error}`);
    throw error;
  }
}
export const ok = (r, label) => {
  if (r.status !== 0) throw new Error(`${label}: status ${r.status} ${text.decode(r.payload)}`);
  return new Reader(r.payload);
};

