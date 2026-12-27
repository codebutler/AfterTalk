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
//   node scripts/wasm/test/two-stations.mjs AfterTalkEmbed.wasm
//
// Exit code 0 when every step passed. AT_LOG=0..4 sets the module log level
// (default 3, warnings).

//
// The station plumbing is in harness.mjs; this file is the proof.

import assert from "node:assert/strict";
import {
  OP, AFP, utf8, text, Writer, Reader, MemoryVolume, VolumeHost, Station, stations, taps,
  pumpUntil, step, steps, ok, say, wasiCalls,
} from "./harness.mjs";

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
          // From a node C did not acquire (C drops anything claiming its own node).
          const from = node === 0x99 ? 0x98 : 0x99;
          const ddp = [(len >> 8) & 3, len & 0xff, 0, 0, net >> 8, net & 0xff, 0xff, 0x00, node, from, socket, 0x02, 0x02, ...nbp];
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

  let handle;
  // Client ops carry the session handle clientConnect returned.
  const H = () => new Writer().u32(handle);
  await step("C clientConnect (FPGetSrvrInfo, ASP OpenSession)", async () => {
    const r = ok(await pumpUntil(C.request(OP.clientConnect, new Writer().u16(found.network).u8(found.node).u8(found.socket).done()), "connect"), "connect");
    handle = r.u32();
    const name = r.str(), machine = r.str();
    const versions = Array.from({ length: r.u8() }, () => r.str());
    const uams = Array.from({ length: r.u8() }, () => r.str());
    assert.equal(name, "Test Server");
    assert.ok(uams.includes("No User Authent"));
    return `${name} / ${machine} / ${versions.join(", ")} / ${uams.join(", ")}`;
  });

  await step("C login as guest", async () => {
    ok(await pumpUntil(C.request(OP.clientLoginGuest, H().done()), "login"), "login");
  });

  await step("C list volumes", async () => {
    const r = ok(await pumpUntil(C.request(OP.clientVolumes, H().done()), "volumes"), "volumes");
    const names = Array.from({ length: r.u16() }, () => (r.u8(), r.str()));
    assert.deepEqual(names, ["Shared", "Locked"]);
    return names.join(", ");
  });

  await step("C open volume \"Shared\"", async () => {
    ok(await pumpUntil(C.request(OP.clientOpenVolume, H().str("Shared").done()), "openVolume"), "openVolume");
  });

  await step("C enumerate root", async () => {
    const r = ok(await pumpUntil(C.request(OP.clientList, H().str("").done()), "list"), "list");
    const items = Array.from({ length: r.u16() }, () => ({ dir: r.u8() === 1, data: r.u64(), rsrc: r.u64(), name: r.str() }));
    assert.deepEqual(items.map((i) => i.name).sort(), ["Big File", "Folder", "Read Me"]);
    assert.equal(items.find((i) => i.name === "Big File").data, big.length);
    assert.ok(items.find((i) => i.name === "Folder").dir);
    return items.map((i) => `${i.name}${i.dir ? "/" : ` (${i.data} B)`}`).join(", ");
  });

  await step("C enumerate \"Folder\"", async () => {
    const r = ok(await pumpUntil(C.request(OP.clientList, H().str("Folder").done()), "list Folder"), "list Folder");
    const names = Array.from({ length: r.u16() }, () => (r.u8(), r.u64(), r.u64(), r.str()));
    assert.deepEqual(names, ["Inside"]);
    return names.join(", ");
  });

  await step("C read \"Read Me\"", async () => {
    const r = ok(await pumpUntil(C.request(OP.clientRead, H().str("Read Me").done()), "read"), "read");
    assert.deepEqual(Buffer.from(r.rest()), Buffer.from(readMe));
    return `${readMe.length} bytes match`;
  });

  await step("C read \"Big File\" (10000 bytes)", async () => {
    const r = ok(await pumpUntil(C.request(OP.clientRead, H().str("Big File").done()), "read big"), "read big");
    assert.deepEqual(Buffer.from(r.rest()), Buffer.from(big));
    return `${big.length} bytes match`;
  });

  const upload = Uint8Array.from({ length: 7000 }, (_, i) => (i * 13 + 5) & 0xff);
  await step("C write \"Upload.bin\" (7000 bytes)", async () => {
    ok(await pumpUntil(C.request(OP.clientWrite, H().str("Upload.bin").bytes(upload).done()), "write"), "write");
    assert.deepEqual(Buffer.from(volume.find("Upload.bin").data), Buffer.from(upload));
    return "the host volume holds the same 7000 bytes";
  });

  await step("C rename \"Upload.bin\" → \"Renamed.bin\"", async () => {
    ok(await pumpUntil(C.request(OP.clientRename, H().str("Upload.bin").str("Renamed.bin").done()), "rename"), "rename");
    assert.equal(volume.find("Upload.bin"), undefined);
    assert.deepEqual(Buffer.from(volume.find("Renamed.bin").data), Buffer.from(upload));
  });

  await step("C delete \"Renamed.bin\"", async () => {
    ok(await pumpUntil(C.request(OP.clientDelete, H().str("Renamed.bin").done()), "delete"), "delete");
    assert.equal(volume.find("Renamed.bin"), undefined);
  });

  await step("C read a missing file → AFP objectNotFound", async () => {
    const r = await pumpUntil(C.request(OP.clientRead, H().str("No Such File").done()), "read missing");
    assert.equal(r.status, AFP.objectNotFound);
    return `status ${r.status}`;
  });

  await step("C write through a fork opened read-only → AFP accessDenied", async () => {
    const before = volume.calls.length;
    // AFP access mode: read (bit 0) + deny write (bit 5).
    const r = ok(await pumpUntil(C.request(OP.clientOpenFork, H().str("Read Me").u8(0).u16(0x0021).done()), "open fork"), "open fork");
    const fork = r.u16();
    const w = await pumpUntil(C.request(OP.clientWriteFork, H().u16(fork).u32(0).bytes(utf8.encode("overwrite")).done()), "fork write");
    assert.equal(w.status, AFP.accessDenied);
    ok(await pumpUntil(C.request(OP.clientCloseFork, H().u16(fork).done()), "close fork"), "close fork");
    assert.deepEqual(Buffer.from(volume.find("Read Me").data), Buffer.from(readMe));
    assert.ok(!volume.calls.slice(before).includes("forkWrite"), "the host saw a write");
    return `status ${w.status}; the host was never asked to write`;
  });

  await step("C writes on read-only volume \"Locked\" → AFP volLocked", async () => {
    ok(await pumpUntil(C.request(OP.clientOpenVolume, H().str("Locked").done()), "open Locked"), "open Locked");
    const create = await pumpUntil(C.request(OP.clientWrite, H().str("Nope").bytes(utf8.encode("x")).done()), "write Locked");
    assert.equal(create.status, AFP.volLocked);
    const open = await pumpUntil(C.request(OP.clientOpenFork, H().str("Notes").u8(0).u16(0x0003).done()), "open fork Locked");
    assert.equal(open.status, AFP.volLocked);
    const del = await pumpUntil(C.request(OP.clientDelete, H().str("Notes").done()), "delete Locked");
    assert.equal(del.status, AFP.volLocked);
    const mutating = locked.calls.filter((c) => !["volumeInfo", "volumeEnumerate", "volumeGetInfo"].includes(c));
    assert.deepEqual(mutating, [], "the host saw a mutation");
    assert.deepEqual([...locked.nodes.values()].map((n) => n.name).sort(), ["Locked", "Notes"]);
    return `create ${create.status}, open-for-write ${open.status}, delete ${del.status}; the host saw only reads`;
  });

  await step("C disconnect", async () => {
    ok(await pumpUntil(C.request(OP.clientDisconnect, H().done()), "disconnect"), "disconnect");
  });

  // A lookup shaped like a classic Mac's Chooser: 802.3 + SNAP to the
  // AppleTalk multicast address, from a startup-range node on net 0xFF00,
  // no router. The fake Mac answers AARP for itself.
  await step("Chooser-shaped =:AFPServer@* from a fake Mac → unicast LkUp-Reply", async () => {
    const macMac = Buffer.from([0xb2, 0x00, 0x00, 0x00, 0x00, 0x99]);
    // A node number S did not acquire (the fake Mac does not probe).
    const net = 0xff00, node = server.node === 1 ? 2 : 1, socket = 0xfd;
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
  for (const s of stations) say(`poll: ${s.pollStats()}`);
  say(`WASI functions called: ${Object.keys(wasiCalls).sort().join(", ")}`);
  say(`volume calls answered by the host: ${[...new Set(volume.calls)].join(", ")}`);
} catch {
  failed = true;
}
say(`RESULT ${steps.filter(([, s]) => s === "PASS").length}/${steps.length} steps passed${failed ? " (stopped at the first failure)" : ""}`);
process.exit(failed ? 1 : 0);
