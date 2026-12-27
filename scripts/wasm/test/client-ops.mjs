// The client ops by volume reference and directory ID (0x2F-0x3F) and the
// attention event (0x84), between two AfterTalkEmbed instances on one
// segment, headless under Node's WASI.
//
//   S serves "Shared" and the password-protected "Secret" from in-memory
//     volumes (MemoryVolume, the host side of the volume interface), with
//     one user and guests allowed.
//   C runs the client: every UAM right and wrong (the handle stays usable),
//     volumes by reference, enumerate paging, ranged reads over several ASP
//     quanta of a data and a resource fork, writes, create, rename, move,
//     set info, delete, then S stops with a grace period: an attention
//     event with its minutes, the server message, then sessionLost.
//
//   node scripts/wasm/test/client-ops.mjs AfterTalkEmbed.wasm
//
// Exit code 0 when every step passed. AT_LOG=0..4 sets the module log level.
//
// Needs from harness.mjs: the OP/STATUS/AFP constants (clientLogin …
// clientAttention), the serverStart layout with users and volume access,
// serverStop's grace and message, a MemoryVolume that implements the
// server's move call, and a Station whose host_event collects
// `clientAttention` (op 0x84) events into `station.attentions` as
// { handle, code, minutes, flags } (an unknown event op fails the harness).

import assert from "node:assert/strict";
import {
  OP, AFP, STATUS, utf8, text, Writer, Reader, MemoryVolume, VolumeHost, Station, stations,
  pumpUntil, step, steps, ok, say,
} from "./harness.mjs";

const USER = "Alice";
const PASSWORD = utf8.encode("Tr0ub4!x");
const WRONG = utf8.encode("Wrong!!1"); // not one bit away: DES ignores each key byte's low bit
const VOLUME_PASSWORD = utf8.encode("vpw");

// ── The volumes ─────────────────────────────────────────────────────────
const data = Uint8Array.from({ length: 20_000 }, (_, i) => (i * 7 + 3) & 0xff);
const rsrc = Uint8Array.from({ length: 20_000 }, (_, i) => (i * 13 + 1) & 0xff);
const files = { "Doc": data, "Old": utf8.encode("old") };
const names = Array.from({ length: 60 }, (_, i) => `File ${String(i).padStart(2, "0")}`);
for (const [i, name] of names.entries()) files[`Many/${name}`] = new Uint8Array(i);
const shared = new MemoryVolume(1, "Shared", files);
shared.canMove = true;  // volume flag bit 2: the host answers volumeMove
shared.find("Doc").rsrc = rsrc;
const secret = new MemoryVolume(2, "Secret", { "Hidden": utf8.encode("hidden") });

const S = new Station("S", [0x02, 0x00, 0x00, 0x00, 0x00, 0x11], new VolumeHost(shared, secret));
const C = new Station("C", [0x02, 0x00, 0x00, 0x00, 0x00, 0x12], null);
stations.push(S, C);

const req = (op, payload, label) => pumpUntil(C.request(op, payload), label);
const H = (handle) => new Writer().u32(handle);
const target = (handle, volume, dir, name) => H(handle).u16(volume).u32(dir).str(name);
const entry = (r) => ({
  nodeID: r.u32(), parentID: r.u32(), dir: (r.u8() & 1) === 1, attributes: r.u16(),
  created: r.i32(), modified: r.i32(), backup: r.i32(), finderInfo: Buffer.from(r.b.subarray(r.o, (r.o += 32))),
  dataLength: r.u32(), rsrcLength: r.u32(), offspring: r.u16(), owner: r.u32(), group: r.u32(), access: r.u32(),
  name: r.str(),
});
const entries = (r) => Array.from({ length: r.u16() }, () => entry(r));
const attentions = () => C.attentions ?? [];

try {
  let server;
  await step("S serverStart: \"Shared\", password-protected \"Secret\", user Alice, guests allowed", async () => {
    const w = new Writer().str("Client Ops Server").u16(2).u16(1).u8(0x04).str("Shared").u16(2).u8(0).str("Secret");
    w.u16(0x0001);                                             // options: guests allowed
    w.u16(1).str(USER).u8(PASSWORD.length).bytes(PASSWORD);    // users
    w.u16(1).u16(2).u8(0).u8(VOLUME_PASSWORD.length).bytes(VOLUME_PASSWORD); // access: Secret's password
    const r = ok(await pumpUntil(S.request(OP.serverStart, w.done()), "serverStart"), "serverStart");
    server = { network: r.u16(), node: r.u8() };
    return `server at ${server.network}.${server.node}`;
  });

  let found;
  await step("C discover the server", async () => {
    const r = ok(await req(OP.discover, new Writer().u32(2000).str("AFPServer").done(), "discover"), "discover");
    const n = r.u16();
    const all = Array.from({ length: n }, () => ({ object: r.str(), type: r.str(), zone: r.str(), network: r.u16(), node: r.u8(), socket: r.u8() }));
    found = all.find((e) => e.object === "Client Ops Server");
    assert.ok(found, "server not found");
    return `${found.network}.${found.node}.${found.socket}`;
  });

  const connect = async () => {
    const r = ok(await req(OP.clientConnect, new Writer().u16(found.network).u8(found.node).u8(found.socket).done(), "connect"), "connect");
    const handle = r.u32();
    r.str(); r.str();
    Array.from({ length: r.u8() }, () => r.str());
    const uams = Array.from({ length: r.u8() }, () => r.str());
    return { handle, uams };
  };
  const login = async (handle, uam, user, password) =>
    (await req(OP.clientLogin, H(handle).u8(uam).str(user).u8(password.length).bytes(password).done(), `login ${uam}`)).status;
  const sessionState = async (handle) => {
    const r = ok(await req(OP.clientSessions, new Uint8Array(), "sessions"), "sessions");
    for (let i = r.u16(); i > 0; i--) {
      const h = r.u32(), state = r.u8(); r.u16(); r.u8(); r.u8(); r.str();
      if (h === handle) return state;
    }
    return undefined;
  };

  for (const [uam, label] of [[1, "Cleartxt Passwrd"], [2, "Randnum Exchange"], [3, "2-Way Randnum exchange"]]) {
    await step(`C clientLogin ${label}: wrong password refused, handle still open, then logged in`, async () => {
      const { handle, uams } = await connect();
      assert.ok(uams.includes(label), `server UAMs ${uams}`);
      assert.equal(await login(handle, uam, USER, WRONG), AFP.userNotAuth);
      assert.equal(await sessionState(handle), 1, "the handle is still open");
      assert.equal(await login(handle, uam, USER, PASSWORD), 0);
      ok(await req(OP.clientDisconnect, H(handle).done(), "disconnect"), "disconnect");
    });
  }

  let handle;
  await step("C clientLogin No User Authent; a nine-byte password is ParamErr", async () => {
    ({ handle } = await connect());
    assert.equal(await login(handle, 1, USER, utf8.encode("123456789")), AFP.paramErr);
    assert.equal(await login(handle, 0, "", new Uint8Array()), 0);
  });

  await step("C clientVolumes reports hasPassword from FPGetSrvrParms bit 7", async () => {
    const r = ok(await req(OP.clientVolumes, H(handle).done(), "volumes"), "volumes");
    const list = Array.from({ length: r.u16() }, () => ({ hasPassword: r.u8() !== 0, name: r.str() }));
    assert.deepEqual(list, [
      { hasPassword: false, name: "Shared" },
      { hasPassword: true, name: "Secret" },
    ]);
  });

  let vol;
  await step("C clientOpenVolumeRef \"Shared\": parameters and the server's time", async () => {
    const r = ok(await req(OP.clientOpenVolumeRef, H(handle).str("Shared").u8(0).done(), "open Shared"), "open Shared");
    vol = r.u16();
    const attributes = r.u16(), signature = r.u16(), created = r.i32(), modified = r.i32(), backup = r.i32();
    const free = r.u32(), total = r.u32(), serverTime = r.i32();
    assert.equal(vol, 1);
    assert.equal(attributes & 3, 0);
    const now = Math.floor(Date.now() / 1000) - 946_684_800;
    assert.ok(Math.abs(serverTime - now) < 60, `server time ${serverTime}, now ${now}`);
    return `volume ${vol}, signature ${signature}, dates ${created}/${modified}/${backup}, ${free}/${total} bytes, server time ${serverTime}`;
  });

  await step("C clientOpenVolumeRef \"Secret\": refused without its password, opened with it", async () => {
    assert.equal((await req(OP.clientOpenVolumeRef, H(handle).str("Secret").u8(0).done(), "Secret")).status, AFP.accessDenied);
    const r = ok(await req(OP.clientOpenVolumeRef, H(handle).str("Secret").u8(VOLUME_PASSWORD.length).bytes(VOLUME_PASSWORD).done(), "Secret pw"), "Secret pw");
    assert.equal(r.u16(), 2);
    assert.ok(r.u16() & 2, "has-password attribute");
    ok(await req(OP.clientCloseVolume, H(handle).u16(2).done(), "close Secret"), "close Secret");
  });

  let many;
  await step("C clientEnumerate pages through 60 entries (count 25, reply size 1000)", async () => {
    const root = entries(ok(await req(OP.clientEnumerate, target(handle, vol, 2, "").u16(1).u16(50).u16(0).done(), "root"), "root"));
    many = root.find((e) => e.name === "Many");
    assert.ok(many?.dir);
    assert.equal(many.offspring, 60);
    const seen = [];
    let start = 1, pages = 0;
    for (;;) {
      const r = await req(OP.clientEnumerate, target(handle, vol, many.nodeID, "").u16(start).u16(25).u16(1000).done(), `page ${pages}`);
      if (r.status === AFP.objectNotFound) break;
      const page = entries(ok(r, `page ${pages}`));
      assert.ok(page.length > 0 && page.length < 25, `page of ${page.length}`);
      seen.push(...page.map((e) => e.name));
      start += page.length;
      if (++pages > 20) throw new Error("too many pages");
    }
    assert.deepEqual(seen, names);
    return `${seen.length} entries in ${pages} pages, then ObjectNotFound`;
  });

  const openFork = async (name, resource, mode) => {
    const r = ok(await req(OP.clientForkOpen, target(handle, vol, 2, name).u8(resource ? 1 : 0).u16(mode).done(), `open ${name}`), `open ${name}`);
    return { fork: r.u16(), length: r.u32() };
  };
  const readFork = (fork, offset, length) => req(OP.clientForkRead, H(handle).u16(fork).u32(offset).u32(length).done(), "read");

  await step("C clientForkRead: ranges of the data and resource forks over several quanta, at odd offsets", async () => {
    const d = await openFork("Doc", false, 1);
    assert.equal(d.length, 20_000);
    assert.deepEqual(Buffer.from(ok(await readFork(d.fork, 7, 13_001), "read").rest()), Buffer.from(data.subarray(7, 13_008)));
    const tail = ok(await readFork(d.fork, 19_990, 100), "tail").rest();
    assert.deepEqual(Buffer.from(tail), Buffer.from(data.subarray(19_990)));
    assert.equal(ok(await readFork(d.fork, 20_000, 10), "at end").rest().length, 0);
    assert.equal((await readFork(d.fork, 0, (1 << 20) + 1)).status, AFP.paramErr);
    const r = await openFork("Doc", true, 1);
    assert.equal(r.length, 20_000);
    assert.deepEqual(Buffer.from(ok(await readFork(r.fork, 4_623, 9_999), "rsrc").rest()), Buffer.from(rsrc.subarray(4_623, 14_622)));
    for (const f of [d.fork, r.fork]) ok(await req(OP.clientCloseFork, H(handle).u16(f).done(), "close"), "close");
    return "13001 + 10 + 0 data bytes and 9999 resource bytes match";
  });

  await step("C clientCreateFile + clientForkWrite 10000 bytes (> one quantum) + set length + flush", async () => {
    ok(await req(OP.clientCreateFile, target(handle, vol, 2, "New").done(), "create"), "create");
    assert.equal((await req(OP.clientCreateFile, target(handle, vol, 2, "New").done(), "create again")).status, AFP.objectExists);
    const { fork } = await openFork("New", false, 3);
    const payload = Uint8Array.from({ length: 10_000 }, (_, i) => (i * 31) & 0xff);
    const w = ok(await req(OP.clientForkWrite, H(handle).u16(fork).u32(0).bytes(payload).done(), "write"), "write");
    assert.equal(w.u32(), 10_000);
    assert.deepEqual(Buffer.from(shared.find("New").data), Buffer.from(payload));
    ok(await req(OP.clientForkSetLength, H(handle).u16(fork).u32(4_000).done(), "set length"), "set length");
    assert.equal(shared.find("New").data.length, 4_000);
    const flushesBefore = shared.calls.filter((c) => c === "forkFlush").length;
    ok(await req(OP.clientForkFlush, H(handle).u16(fork).done(), "flush"), "flush");
    assert.equal(shared.calls.filter((c) => c === "forkFlush").length, flushesBefore + 1, "host heard forkFlush once");
    shared.failOps.set(OP.forkFlush, AFP.diskFull);
    assert.equal((await req(OP.clientForkFlush, H(handle).u16(fork).done(), "flush diskFull")).status, AFP.diskFull);
    shared.failOps.set(OP.forkFlush, STATUS.unknownOp);
    ok(await req(OP.clientForkFlush, H(handle).u16(fork).done(), "flush unknownOp"), "unknownOp stays success");
    shared.failOps.delete(OP.forkFlush);
    const closesBefore = shared.closeReasons.length;
    ok(await req(OP.clientCloseFork, H(handle).u16(fork).done(), "close"), "close");
    assert.equal(shared.closeReasons.length, closesBefore + 1);
    assert.equal(shared.closeReasons[closesBefore].reason, 0, "client close carries reason 0");
  });

  await step("C clientCreateDir, clientRenameItem, clientMove, clientDeleteItem", async () => {
    const a = ok(await req(OP.clientCreateDir, target(handle, vol, 2, "A").done(), "mkdir A"), "mkdir A").u32();
    const b = ok(await req(OP.clientCreateDir, target(handle, vol, 2, "B").done(), "mkdir B"), "mkdir B").u32();
    ok(await req(OP.clientRenameItem, target(handle, vol, 2, "New").str("Renamed").done(), "rename"), "rename");
    assert.ok(shared.find("Renamed"));
    ok(await req(OP.clientMove, target(handle, vol, 2, "Renamed").u32(a).str("").done(), "move"), "move");
    assert.ok(shared.find("A/Renamed"));
    ok(await req(OP.clientMove, target(handle, vol, a, "Renamed").u32(b).str("Moved").done(), "move+rename"), "move+rename");
    assert.ok(shared.find("B/Moved"));
    assert.equal(shared.find("A/Renamed"), undefined);
    assert.equal((await req(OP.clientDeleteItem, target(handle, vol, 2, "B").done(), "delete B")).status, AFP.dirNotEmpty);
    ok(await req(OP.clientDeleteItem, target(handle, vol, b, "Moved").done(), "delete"), "delete");
    ok(await req(OP.clientDeleteItem, target(handle, vol, 2, "B").done(), "delete B"), "delete B");
    ok(await req(OP.clientDeleteItem, target(handle, vol, 2, "A").done(), "delete A"), "delete A");
  });

  await step("C clientGetInfo and the name rules", async () => {
    const e = entry(ok(await req(OP.clientGetInfo, target(handle, vol, 2, "Doc").done(), "info"), "info"));
    assert.equal(e.dataLength, 20_000);
    assert.equal(e.rsrcLength, 20_000);
    assert.equal(e.parentID, 2);
    assert.equal((await req(OP.clientGetInfo, target(handle, vol, 2, "☃").done(), "snowman")).status, AFP.paramErr);
    assert.equal((await req(OP.clientGetInfo, target(handle, vol, 2, "x".repeat(32)).done(), "long")).status, AFP.paramErr);
    assert.equal((await req(OP.clientGetInfo, H(0xdead).u16(1).u32(2).str("").done(), "no session")).status, STATUS.noSession);
    assert.equal((await req(OP.clientGetInfo, H(handle).done(), "truncated")).status, STATUS.malformed);
  });

  await step("S stops with a 2 s grace period: C gets an attention with its minutes, reads the message, then sessionLost", async () => {
    // Leave a fork open so serverStop must clean it up with reason 1.
    await openFork("Doc", false, 1);
    const closesBeforeStop = shared.closeReasons.length;
    const before = attentions().length;
    // One pump loop at a time: the stop's response is collected later.
    const stopping = S.request(OP.serverStop, new Writer().u32(2).str("bye").done());
    await pumpUntil((async () => { while (attentions().length === before) await new Promise((r) => setTimeout(r, 20)); })(), "attention", 10_000);
    const a = attentions()[before];
    assert.equal(a.handle, handle);
    assert.equal(a.code & 0x8000, 0x8000, "shutdown bit");
    assert.equal(a.minutes, 0, "under a minute left: 0 minutes");
    assert.equal(a.flags & 1, 1, "shutdown flag");
    assert.equal(a.flags & 4, 4, "server message flag");
    const m = ok(await req(OP.clientGetServerMessage, H(handle).done(), "message"), "message");
    assert.equal(m.str(), "bye");
    ok(await pumpUntil(stopping, "serverStop", 20_000), "serverStop");
    await pumpUntil((async () => { while (!C.lost.length) await new Promise((r) => setTimeout(r, 20)); })(), "sessionLost", 10_000);
    assert.equal(C.lost[0].handle, handle);
    assert.equal(C.lost[0].reason, 1);
    assert.equal(attentions().length, before + 1, "one attention, reported once");
    assert.equal(shared.closeReasons.length, closesBeforeStop + 1, "abandoned fork closed on stop");
    assert.equal(shared.closeReasons[closesBeforeStop].reason, 1, "cleanup close carries reason 1");
    assert.equal((await req(OP.clientGetInfo, target(handle, vol, 2, "").done(), "after loss")).status, STATUS.sessionLost);
    return `code 0x${a.code.toString(16)}, ${a.minutes} minute(s), cleanup forkClose reason 1, then sessionLost`;
  });
} catch {
  // step() printed the failure.
}

const failed = steps.filter(([, result]) => result === "FAIL").length;
say(`${steps.length - failed}/${steps.length} steps passed`);
say(S.pollStats());
say(C.pollStats());
process.exit(failed || steps.length === 0 ? 1 : 0);
