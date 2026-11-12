// Two AfterTalkEmbed instances as two stations on one Ethernet segment,
// headless under Node's WASI.
//
//   S runs the AFP server over an in-memory volume implemented here (the
//     host side of the volume interface).
//   C runs the AFP client: NBP discover, FPGetSrvrInfo, guest login, open
//     volume, enumerate, read, write, rename, delete.
//
// Then a Chooser-shaped lookup (`=:AFPServer@*` broadcast from a fake Mac)
// is injected and S must answer it by unicast.
//
// The harness never calls into a module from inside one of its imports:
// frames, events and volume calls are queued and handled by the pump loop,
// and volume replies are delivered on a later turn, as an async host would.
//
//   node Embed/test/two-stations.mjs AfterTalkEmbed.wasm
//
// Exit code 0 when every step passed. AT_LOG=0..4 sets the module log level
// (default 3, warnings).

import { readFileSync } from "node:fs";
import { WASI } from "node:wasi";
import assert from "node:assert/strict";

const wasmPath = process.argv[2];
if (!wasmPath) {
  console.error("usage: node two-stations.mjs <AfterTalkEmbed.wasm>");
  process.exit(2);
}
const logLevel = Number(process.env.AT_LOG ?? 3);
const module = await WebAssembly.compile(readFileSync(wasmPath));
const t0 = performance.now();
const ts = () => `${(performance.now() - t0).toFixed(0).padStart(6)}ms`;
const say = (line) => console.log(`${ts()} ${line}`);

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

// ── Records (see Embed/AfterTalkEmbedKit/Records.swift) ─────────────────
const OP = {
  discover: 0x01, serverStart: 0x10, serverStop: 0x11,
  clientConnect: 0x20, clientLoginGuest: 0x21, clientVolumes: 0x22, clientOpenVolume: 0x23,
  clientList: 0x24, clientRead: 0x25, clientWrite: 0x26, clientRename: 0x27, clientDelete: 0x28,
  clientDisconnect: 0x29, clientOpenFork: 0x2a, clientWriteFork: 0x2b, clientCloseFork: 0x2c,
  volumeInfo: 0x40, volumeEnumerate: 0x41, volumeGetInfo: 0x42, volumeCreateFile: 0x43,
  volumeCreateDirectory: 0x44, volumeDelete: 0x45, volumeRename: 0x46,
  forkOpen: 0x47, forkRead: 0x48, forkWrite: 0x49, forkGetLength: 0x4a, forkSetLength: 0x4b, forkClose: 0x4c,
  responseReady: 0x80,
};
const AFP = { accessDenied: -5000, dirNotEmpty: -5007, objectExists: -5017, objectNotFound: -5018, paramErr: -5019, volLocked: -5031 };
const utf8 = new TextEncoder();
const text = new TextDecoder();

class Writer {
  parts = [];
  u8(v) { this.parts.push(Uint8Array.of(v)); return this; }
  u16(v) { const b = new Uint8Array(2); new DataView(b.buffer).setUint16(0, v, true); this.parts.push(b); return this; }
  u32(v) { const b = new Uint8Array(4); new DataView(b.buffer).setUint32(0, v >>> 0, true); this.parts.push(b); return this; }
  u64(v) { const b = new Uint8Array(8); new DataView(b.buffer).setBigUint64(0, BigInt(v), true); this.parts.push(b); return this; }
  str(s) { const b = utf8.encode(s); this.u16(b.length); this.parts.push(b); return this; }
  bytes(b) { this.parts.push(Uint8Array.from(b)); return this; }
  done() { return Buffer.concat(this.parts); }
}
class Reader {
  constructor(b) { this.b = b; this.v = new DataView(b.buffer, b.byteOffset, b.byteLength); this.o = 0; }
  u8() { return this.b[this.o++]; }
  u16() { const x = this.v.getUint16(this.o, true); this.o += 2; return x; }
  u32() { const x = this.v.getUint32(this.o, true); this.o += 4; return x; }
  i32() { const x = this.v.getInt32(this.o, true); this.o += 4; return x; }
  u64() { const x = this.v.getBigUint64(this.o, true); this.o += 8; return Number(x); }
  str() { const n = this.u16(); const s = text.decode(this.b.subarray(this.o, this.o + n)); this.o += n; return s; }
  rest() { const r = this.b.subarray(this.o); this.o = this.b.length; return r; }
}
function record({ id = 0, op, status = 0, payload = new Uint8Array() }) {
  const w = new Writer().u32(16 + payload.length).u32(id).u16(op).u16(0).u32(status >>> 0);
  return Buffer.concat([w.done(), payload]);
}
function parseRecord(b) {
  const r = new Reader(b);
  const length = r.u32(), id = r.u32(), op = r.u16(); r.u16();
  const status = r.i32();
  assert.equal(length, b.length, "record length");
  return { id, op, status, payload: b.subarray(16) };
}

// ── In-memory volume: the host side of the volume interface ─────────────
// Deliberately permissive: it never refuses a write, so the read-only steps
// prove the module enforces access before the host is asked.
class MemoryVolume {
  constructor(volumeID, name, files) {
    this.volumeID = volumeID;
    this.name = name;
    this.nodes = new Map([[2, { id: 2, parent: 1, name, dir: true }]]);
    this.next = 3;
    this.forks = new Map();
    this.nextFork = (volumeID << 16) + 1;
    this.calls = [];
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
    for (const part of path.split("/").filter(Boolean)) {
      node = this.children(node.id).find((n) => n.name === part);
      if (!node) throw AFP.objectNotFound;
    }
    return node;
  }
  info(w, n) {
    w.u32(n.id).u32(n.parent).u8(n.dir ? 1 : 0).u16(0).u32(0).u32(0).bytes(new Uint8Array(32));
    w.u64(n.dir ? 0 : n.data.length).u64(n.dir ? 0 : n.rsrc.length).u16(n.dir ? this.children(n.id).length : 0).str(n.name);
  }
  // Returns [status, payload].
  call(op, r) {
    const w = new Writer();
    const name = Object.keys(OP).find((k) => OP[k] === op);
    this.calls.push(name);
    try {
      if (op >= OP.forkOpen && op !== OP.forkOpen) {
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
          case OP.forkClose: this.forks.delete(fork.handle); break;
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
        default: throw AFP.paramErr;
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
class VolumeHost {
  constructor(...volumes) { this.volumes = new Map(volumes.map((v) => [v.volumeID, v])); }
  call(op, r) {
    const key = op > OP.forkOpen ? r.v.getUint32(r.o, true) >>> 16 : r.u16();
    const volume = this.volumes.get(key);
    if (!volume) return [AFP.paramErr, utf8.encode("no such volume")];
    return volume.call(op, r);
  }
}

// Which WASI functions the module actually calls (it declares more).
const wasiCalls = {};

// ── A station: one module instance ─────────────────────────────────────
class Station {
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
    const wasi = new WASI({ version: "preview1", args: [], env: {} });
    const wasiImport = Object.fromEntries(Object.entries(wasi.wasiImport).map(([k, f]) =>
      [k, (...a) => { wasiCalls[k] = (wasiCalls[k] ?? 0) + 1; return f(...a); }]));
    const copy = (p, n) => Buffer.from(new Uint8Array(this.x.memory.buffer, p, n));
    this.instance = new WebAssembly.Instance(module, {
      wasi_snapshot_preview1: wasiImport,
      aftertalk: {
        host_send_frame: (p, n) => { this.framesOut++; this.outFrames.push(copy(p, n)); },
        host_log: (level, p, n) => console.log(`${ts()} ${this.name} log${level} ${copy(p, n).toString()}`),
        host_event: (p, n) => {
          const event = parseRecord(copy(p, n));
          assert.equal(event.op, OP.responseReady);
          this.events = (this.events ?? []).concat(event);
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
  request(op, payload = new Uint8Array()) {
    const id = this.pass(record({ op, payload }), (p, n) => this.x.at_request(p, n));
    assert.ok(id > 0, `at_request returned ${id}`);
    return new Promise((resolve) => this.waiting.set(id, resolve));
  }
  // One turn: hand in what is queued, run the module, collect what it did.
  turn() {
    for (const frame of this.inFrames.splice(0)) { this.framesIn++; this.pass(frame, (p, n) => this.x.at_receive_frame(p, n)); }
    for (const reply of this.volumeReplies.splice(0)) assert.equal(this.pass(reply, (p, n) => this.x.at_volume_reply(p, n)), 0);
    this.wait = this.x.at_poll();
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
    for (const call of this.volumeCalls.splice(0)) {
      const [status, payload] = this.volume.call(call.op, new Reader(call.payload));
      this.volumeReplies.push(record({ id: call.id, op: call.op, status, payload }));
    }
  }
}

// ── The segment: a switch that forwards by destination MAC ──────────────
const stations = [];
const taps = []; // extra listeners: { mac, frames }
function route() {
  let moved = 0;
  for (const from of stations) {
    for (const frame of from.outFrames.splice(0)) {
      moved++;
      const dst = frame.subarray(0, 6);
      const multicast = (dst[0] & 1) === 1;
      for (const to of stations) if (to !== from && (multicast || dst.equals(to.mac))) to.inFrames.push(frame);
      for (const tap of taps) if (multicast || dst.equals(tap.mac)) tap.onFrame(frame);
    }
  }
  return moved;
}
async function pumpUntil(promise, label, limitMs = 30000) {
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

const steps = [];
async function step(label, fn) {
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
const ok = (r, label) => {
  if (r.status !== 0) throw new Error(`${label}: status ${r.status} ${text.decode(r.payload)}`);
  return new Reader(r.payload);
};

// ── The proof ───────────────────────────────────────────────────────────
const readMe = utf8.encode("Hello from the in-memory volume.\r");
const big = Uint8Array.from({ length: 10_000 }, (_, i) => (i * 7) & 0xff); // several ATP packets and FPReads
const volume = new MemoryVolume(1, "Shared", { "Read Me": readMe, "Big File": big, "Folder/Inside": utf8.encode("nested") });
const locked = new MemoryVolume(2, "Locked", { "Notes": utf8.encode("read-only") });
const S = new Station("S", [0x02, 0x00, 0x00, 0x00, 0x00, 0x01], new VolumeHost(volume, locked));
const C = new Station("C", [0x02, 0x00, 0x00, 0x00, 0x00, 0x02], null);
stations.push(S, C);

let failed = false;
try {
  // An idle station reads nothing; its port must not queue frames without bound.
  await step("S idle under a broadcast flood: memory stays bounded", async () => {
    const before = S.x.memory.buffer.byteLength;
    const frame = Buffer.alloc(600, 0x55);
    Buffer.from([0x09, 0x00, 0x07, 0xff, 0xff, 0xff, 0x02, 0, 0, 0, 0, 0x77, 0x02, 0x4a, 0xaa, 0xaa, 0x03, 0x08, 0x00, 0x07, 0x80, 0x9b]).copy(frame);
    for (let i = 0; i < 20000; i++) S.inFrames.push(frame);
    S.turn();
    const grown = S.x.memory.buffer.byteLength - before;
    assert.ok(grown < 4 << 20, `memory grew ${grown} bytes for 12 MB of frames`);
    return `20000 × 600-byte frames delivered; memory grew ${(grown / 1024).toFixed(0)} KiB`;
  });

  let server;
  await step("S serverStart \"Test Server\" with \"Shared\" and read-only \"Locked\"", async () => {
    const r = ok(await pumpUntil(S.request(OP.serverStart, new Writer().str("Test Server").u16(2).u16(1).u8(0).str("Shared").u16(2).u8(1).str("Locked").done()), "serverStart"), "serverStart");
    server = { network: r.u16(), node: r.u8() };
    return `server at ${server.network}.${server.node}`;
  });

  let found;
  await step("C discover =:AFPServer@*", async () => {
    const r = ok(await pumpUntil(C.request(OP.discover, new Writer().u32(2500).str("AFPServer").done()), "discover"), "discover");
    const n = r.u16();
    const entities = Array.from({ length: n }, () => ({ object: r.str(), type: r.str(), zone: r.str(), network: r.u16(), node: r.u8(), socket: r.u8() }));
    assert.equal(entities.length, 1);
    found = entities[0];
    assert.equal(found.object, "Test Server");
    assert.equal(found.node, server.node);
    return `${found.object}:${found.type}@${found.zone} at ${found.network}.${found.node}.${found.socket}`;
  });

  let clientAddress;
  // Hostile LAN: a station answers C's lookup with one reply carrying the
  // wrong NBP id and 300 distinct entities carrying the right one.
  await step("C discover ignores wrong-id replies and keeps at most 64 entities", async () => {
    const fakeMac = Buffer.from([0x02, 0x00, 0x00, 0x00, 0x00, 0x66]);
    const pstr = (s) => [s.length, ...utf8.encode(s)];
    let sent = false;
    const tap = {
      mac: fakeMac,
      onFrame(f) {
        const isLookup = f.subarray(17, 22).toString("hex") === "080007809b" && f[22 + 12] === 0x02 && f[22 + 13] >> 4 === 2;
        if (sent || !isLookup || !f.subarray(6, 12).equals(C.mac)) return;
        sent = true;
        const ddpIn = f.subarray(22), id = ddpIn[14];
        const net = (ddpIn[6] << 8) | ddpIn[7], node = ddpIn[9], socket = ddpIn[11];
        clientAddress = { net, node, socket };
        const reply = (nbpId, names) => {
          const tuples = names.flatMap((n, i) => [0xff, 0x00, 0x99, 0xfa, i, ...pstr(n), ...pstr("AFPServer"), ...pstr("*")]);
          const nbp = [0x30 | names.length, nbpId, ...tuples];
          const len = 13 + nbp.length;
          const ddp = [(len >> 8) & 3, len & 0xff, 0, 0, net >> 8, net & 0xff, 0xff, 0x00, node, 0x99, socket, 0x02, 0x02, ...nbp];
          return Buffer.from([...C.mac, ...fakeMac, (8 + ddp.length) >> 8, (8 + ddp.length) & 0xff, 0xaa, 0xaa, 0x03, 0x08, 0x00, 0x07, 0x80, 0x9b, ...ddp]);
        };
        C.inFrames.push(reply((id + 1) & 0xff || 1, ["Spoof"]));
        for (let p = 0; p < 20; p++) C.inFrames.push(reply(id, Array.from({ length: 15 }, (_, i) => `Flood ${p * 15 + i}`)));
      },
    };
    taps.push(tap);
    const r = ok(await pumpUntil(C.request(OP.discover, new Writer().u32(1500).str("AFPServer").done()), "flood discover"), "flood discover");
    taps.pop();
    assert.ok(sent, "the lookup was never seen");
    const n = r.u16();
    const names = Array.from({ length: n }, () => { const o = r.str(); r.str(); r.str(); r.u16(); r.u8(); r.u8(); return o; });
    assert.equal(n, 64);
    assert.ok(!names.includes("Spoof"), "a wrong-id reply was accepted");
    return `${n} entities kept of 301 offered; "Spoof" ignored`;
  });

  // A burst of valid lookups reaches the running server in one turn. On
  // wasm32 (no tail calls) a loop of awaits that never suspend grows the
  // shadow stack per datagram; this is what overflowed the default stack.
  await step("S answers a burst of 600 lookups in one turn and keeps serving", async () => {
    const { net, node, socket } = clientAddress;
    const pstr = (s) => [s.length, ...utf8.encode(s)];
    const nbp = [0x21, 0x07, net >> 8, net & 0xff, node, socket, 0x00, ...pstr("="), ...pstr("AFPServer"), ...pstr("*")];
    const len = 13 + nbp.length;
    const ddp = [(len >> 8) & 3, len & 0xff, 0, 0, 0, 0, net >> 8, net & 0xff, 0xff, node, 0x02, socket, 0x02, ...nbp];
    const frame = Buffer.from([0x09, 0x00, 0x07, 0xff, 0xff, 0xff, ...C.mac, (8 + ddp.length) >> 8, (8 + ddp.length) & 0xff, 0xaa, 0xaa, 0x03, 0x08, 0x00, 0x07, 0x80, 0x9b, ...ddp]);
    const sentBefore = S.framesOut;
    for (let i = 0; i < 600; i++) S.inFrames.push(frame);
    await pumpUntil(new Promise((r) => setTimeout(r, 300)), "burst");
    const replies = S.framesOut - sentBefore;
    assert.ok(replies >= 500, `only ${replies} replies`);
    return `${replies} replies (the port keeps the newest 512 frames)`;
  });

  await step("C clientConnect (FPGetSrvrInfo, ASP OpenSession)", async () => {
    const r = ok(await pumpUntil(C.request(OP.clientConnect, new Writer().u16(found.network).u8(found.node).u8(found.socket).done()), "connect"), "connect");
    const name = r.str(), machine = r.str();
    const versions = Array.from({ length: r.u8() }, () => r.str());
    const uams = Array.from({ length: r.u8() }, () => r.str());
    assert.equal(name, "Test Server");
    assert.ok(uams.includes("No User Authent"));
    return `${name} / ${machine} / ${versions.join(", ")} / ${uams.join(", ")}`;
  });

  await step("C login as guest", async () => {
    ok(await pumpUntil(C.request(OP.clientLoginGuest), "login"), "login");
  });

  await step("C list volumes", async () => {
    const r = ok(await pumpUntil(C.request(OP.clientVolumes), "volumes"), "volumes");
    const names = Array.from({ length: r.u16() }, () => (r.u8(), r.str()));
    assert.deepEqual(names, ["Shared", "Locked"]);
    return names.join(", ");
  });

  await step("C open volume \"Shared\"", async () => {
    ok(await pumpUntil(C.request(OP.clientOpenVolume, new Writer().str("Shared").done()), "openVolume"), "openVolume");
  });

  await step("C enumerate root", async () => {
    const r = ok(await pumpUntil(C.request(OP.clientList, new Writer().str("").done()), "list"), "list");
    const items = Array.from({ length: r.u16() }, () => ({ dir: r.u8() === 1, data: r.u64(), rsrc: r.u64(), name: r.str() }));
    assert.deepEqual(items.map((i) => i.name).sort(), ["Big File", "Folder", "Read Me"]);
    assert.equal(items.find((i) => i.name === "Big File").data, big.length);
    assert.ok(items.find((i) => i.name === "Folder").dir);
    return items.map((i) => `${i.name}${i.dir ? "/" : ` (${i.data} B)`}`).join(", ");
  });

  await step("C enumerate \"Folder\"", async () => {
    const r = ok(await pumpUntil(C.request(OP.clientList, new Writer().str("Folder").done()), "list Folder"), "list Folder");
    const names = Array.from({ length: r.u16() }, () => (r.u8(), r.u64(), r.u64(), r.str()));
    assert.deepEqual(names, ["Inside"]);
    return names.join(", ");
  });

  await step("C read \"Read Me\"", async () => {
    const r = ok(await pumpUntil(C.request(OP.clientRead, new Writer().str("Read Me").done()), "read"), "read");
    assert.deepEqual(Buffer.from(r.rest()), Buffer.from(readMe));
    return `${readMe.length} bytes match`;
  });

  await step("C read \"Big File\" (10000 bytes)", async () => {
    const r = ok(await pumpUntil(C.request(OP.clientRead, new Writer().str("Big File").done()), "read big"), "read big");
    assert.deepEqual(Buffer.from(r.rest()), Buffer.from(big));
    return `${big.length} bytes match`;
  });

  const upload = Uint8Array.from({ length: 7000 }, (_, i) => (i * 13 + 5) & 0xff);
  await step("C write \"Upload.bin\" (7000 bytes)", async () => {
    ok(await pumpUntil(C.request(OP.clientWrite, new Writer().str("Upload.bin").bytes(upload).done()), "write"), "write");
    assert.deepEqual(Buffer.from(volume.find("Upload.bin").data), Buffer.from(upload));
    return "the host volume holds the same 7000 bytes";
  });

  await step("C rename \"Upload.bin\" → \"Renamed.bin\"", async () => {
    ok(await pumpUntil(C.request(OP.clientRename, new Writer().str("Upload.bin").str("Renamed.bin").done()), "rename"), "rename");
    assert.equal(volume.find("Upload.bin"), undefined);
    assert.deepEqual(Buffer.from(volume.find("Renamed.bin").data), Buffer.from(upload));
  });

  await step("C delete \"Renamed.bin\"", async () => {
    ok(await pumpUntil(C.request(OP.clientDelete, new Writer().str("Renamed.bin").done()), "delete"), "delete");
    assert.equal(volume.find("Renamed.bin"), undefined);
  });

  await step("C read a missing file → AFP objectNotFound", async () => {
    const r = await pumpUntil(C.request(OP.clientRead, new Writer().str("No Such File").done()), "read missing");
    assert.equal(r.status, AFP.objectNotFound);
    return `status ${r.status}`;
  });

  await step("C write through a fork opened read-only → AFP accessDenied", async () => {
    const before = volume.calls.length;
    // AFP access mode: read (bit 0) + deny write (bit 5).
    const r = ok(await pumpUntil(C.request(OP.clientOpenFork, new Writer().str("Read Me").u8(0).u16(0x0021).done()), "open fork"), "open fork");
    const fork = r.u16();
    const w = await pumpUntil(C.request(OP.clientWriteFork, new Writer().u16(fork).u32(0).bytes(utf8.encode("overwrite")).done()), "fork write");
    assert.equal(w.status, AFP.accessDenied);
    ok(await pumpUntil(C.request(OP.clientCloseFork, new Writer().u16(fork).done()), "close fork"), "close fork");
    assert.deepEqual(Buffer.from(volume.find("Read Me").data), Buffer.from(readMe));
    assert.ok(!volume.calls.slice(before).includes("forkWrite"), "the host saw a write");
    return `status ${w.status}; the host was never asked to write`;
  });

  await step("C writes on read-only volume \"Locked\" → AFP volLocked", async () => {
    ok(await pumpUntil(C.request(OP.clientOpenVolume, new Writer().str("Locked").done()), "open Locked"), "open Locked");
    const create = await pumpUntil(C.request(OP.clientWrite, new Writer().str("Nope").bytes(utf8.encode("x")).done()), "write Locked");
    assert.equal(create.status, AFP.volLocked);
    const open = await pumpUntil(C.request(OP.clientOpenFork, new Writer().str("Notes").u8(0).u16(0x0003).done()), "open fork Locked");
    assert.equal(open.status, AFP.volLocked);
    const del = await pumpUntil(C.request(OP.clientDelete, new Writer().str("Notes").done()), "delete Locked");
    assert.equal(del.status, AFP.volLocked);
    const mutating = locked.calls.filter((c) => !["volumeInfo", "volumeEnumerate", "volumeGetInfo"].includes(c));
    assert.deepEqual(mutating, [], "the host saw a mutation");
    assert.deepEqual([...locked.nodes.values()].map((n) => n.name).sort(), ["Locked", "Notes"]);
    return `create ${create.status}, open-for-write ${open.status}, delete ${del.status}; the host saw only reads`;
  });

  await step("C disconnect", async () => {
    ok(await pumpUntil(C.request(OP.clientDisconnect), "disconnect"), "disconnect");
  });

  // A lookup shaped like a classic Mac's Chooser: 802.3 + SNAP to the
  // AppleTalk multicast address, from a startup-range node on net 0xFF00,
  // no router. The fake Mac answers AARP for itself.
  await step("Chooser-shaped =:AFPServer@* from a fake Mac → unicast LkUp-Reply", async () => {
    const macMac = Buffer.from([0xb2, 0x00, 0x00, 0x00, 0x00, 0x99]);
    const net = 0xff00, node = 1, socket = 0xfd;
    const snap = (dst, proto, payload) =>
      Buffer.from([...dst, ...macMac, (8 + payload.length) >> 8, (8 + payload.length) & 0xff, 0xaa, 0xaa, 0x03, ...proto, ...payload]);
    const DDP = [0x08, 0x00, 0x07, 0x80, 0x9b], AARP = [0x00, 0x00, 0x00, 0x80, 0xf3];
    const pstr = (s) => [s.length, ...utf8.encode(s)];
    const nbp = [0x21, 0x42, net >> 8, net & 0xff, node, socket, 0x00, ...pstr("="), ...pstr("AFPServer"), ...pstr("*")];
    const len = 13 + nbp.length;
    const ddp = [(len >> 8) & 3, len & 0xff, 0, 0, 0, 0, net >> 8, net & 0xff, 0xff, node, 0x02, socket, 0x02, ...nbp];
    let reply;
    const tap = {
      mac: macMac,
      onFrame(f) {
        const proto = f.subarray(17, 22).toString("hex");
        // AARP: function at 28, sender hw/proto at 30/36, target hw/proto at 40/46.
        if (proto === "00000080f3" && ((f[28] << 8) | f[29]) === 1 && ((f[47] << 8) | f[48]) === net && f[49] === node) {
          // AARP request for the fake Mac's address → response
          const resp = [0x00, 0x01, 0x80, 0x9b, 6, 4, 0x00, 0x02, ...macMac, 0, net >> 8, net & 0xff, node, ...f.subarray(30, 36), ...f.subarray(36, 40)];
          S.inFrames.push(snap(f.subarray(6, 12), AARP, resp));
        }
        if (proto === "080007809b" && f.subarray(0, 6).equals(macMac) && f[22 + 12] === 0x02) reply = f;
      },
    };
    taps.push(tap);
    S.inFrames.push(snap([0x09, 0x00, 0x07, 0xff, 0xff, 0xff], DDP, ddp));
    await pumpUntil(new Promise((resolve) => { const t = setInterval(() => reply && (clearInterval(t), resolve()), 5); }), "chooser lookup", 5000);
    taps.pop();
    const nbpReply = reply.subarray(22 + 13);
    assert.equal(nbpReply[0] >> 4, 3, "LkUp-Reply");
    assert.equal(nbpReply[1], 0x42, "same NBP id");
    const object = text.decode(nbpReply.subarray(8, 8 + nbpReply[7]));
    assert.equal(object, "Test Server");
    const dstNode = reply[22 + 8], dstSocket = reply[22 + 10];
    assert.equal(dstNode, node, "DDP destination node");
    assert.equal(dstSocket, socket, "DDP destination socket");
    return `reply to ${reply.subarray(0, 6).toString("hex")} node ${dstNode} socket 0x${dstSocket.toString(16)}: ${object}`;
  });

  // A wait that ended early leaves its cancelled deadline timer queued until
  // it would have fired (a no-op job): a frame wait's one second, a
  // WriteContinue's two-second retry. Settle past them.
  await step("S idle: at_poll schedules no near-term wake-up", async () => {
    await pumpUntil(new Promise((r) => setTimeout(r, 2500)), "settle");
    S.turn();
    // -1 = nothing scheduled; otherwise only a long protocol timer may remain.
    assert.ok(S.wait === -1 || S.wait > 1000, `S at_poll() = ${S.wait}`);
    return `S at_poll() = ${S.wait}, C at_poll() = ${(C.turn(), C.wait)}`;
  });

  await step("S serverStop", async () => {
    ok(await pumpUntil(S.request(OP.serverStop), "serverStop"), "serverStop");
  });

  await step("S restart: serverStart again, C (reopened) discovers it", async () => {
    const r = ok(await pumpUntil(S.request(OP.serverStart, new Writer().str("Test Server").u16(1).u16(1).u8(0).str("Shared").done()), "restart"), "restart");
    const again = { network: r.u16(), node: r.u8() };
    C.reopen();
    const d = ok(await pumpUntil(C.request(OP.discover, new Writer().u32(1500).str("AFPServer").done()), "discover after restart"), "discover after restart");
    const n = d.u16();
    const first = n ? { object: d.str(), type: d.str(), zone: d.str(), network: d.u16(), node: d.u8() } : undefined;
    assert.equal(n, 1);
    assert.equal(first.object, "Test Server");
    assert.equal(first.node, again.node);
    ok(await pumpUntil(S.request(OP.serverStop), "serverStop 2"), "serverStop 2");
    return `server back at ${again.network}.${again.node}, found by the reopened client, stopped again`;
  });

  say(`frames: S in ${S.framesIn} out ${S.framesOut}, C in ${C.framesIn} out ${C.framesOut}`);
  say(`WASI functions called: ${Object.keys(wasiCalls).sort().join(", ")}`);
  say(`volume calls answered by the host: ${[...new Set(volume.calls)].join(", ")}`);
} catch {
  failed = true;
}
say(`RESULT ${steps.filter(([, s]) => s === "PASS").length}/${steps.length} steps passed${failed ? " (stopped at the first failure)" : ""}`);
process.exit(failed ? 1 : 0);
