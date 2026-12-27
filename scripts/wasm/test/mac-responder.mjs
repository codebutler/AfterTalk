// The AFP client against a server whose ATP answers the way a classic Mac's
// does: EOM is set only on a response shorter than the request asked for
// (Inside Macintosh: Networking, PSendResponse; Inside AppleTalk 9-10). A
// System 7.5 File Sharing server answers an OpenSess with one TResp and no
// EOM, `80 00 <TID> <SSS> <session> 00 00`, even to a request for eight.
//
//   S runs the AFP server over an in-memory volume. A filter on the link
//     rewrites S's responses to that rule (EOM cleared when the response
//     fills the request's bitmap), and logs every ATP frame.
//   C runs the client: connect, guest login, volumes, open, enumerate,
//     read (one packet and many), disconnect.
//
// Variants: (a) classic-Mac EOM; (b) EOM on every last packet (S as it
// is); (c) S's OpenSessReply lost on every try, then delivered after C gave
// up: C must release it and close that session, and S must hold none.
//
//   node scripts/wasm/test/mac-responder.mjs AfterTalkEmbed.wasm
//
// Exit code 0 when every step passed. AT_LOG=0..4 sets the module log level.

import assert from "node:assert/strict";
import {
  OP, STATUS, utf8, Writer, Reader, MemoryVolume, VolumeHost, Station, stations, filters,
  pumpUntil, step, steps, ok, say,
} from "./harness.mjs";

const readMe = utf8.encode("Hello from a classic-Mac-shaped server.\r");
const big = Uint8Array.from({ length: 10_000 }, (_, i) => (i * 11 + 1) & 0xff); // eight full packets, then more
const volume = new MemoryVolume(1, "Shared", { "Read Me": readMe, "Big File": big, "Folder/Inside": utf8.encode("nested") });
const S = new Station("S", [0x02, 0x00, 0x00, 0x00, 0x00, 0x31], new VolumeHost(volume));
const C = new Station("C", [0x02, 0x00, 0x00, 0x00, 0x00, 0x32], null);
stations.push(S, C);

// ── The link: ATP frames decoded, S's responses rewritten ───────────────
const ATP = 35; // Ethernet 14 + SNAP 8 + long DDP header 13
const isATP = (f) => f.length >= ATP + 8 && f.subarray(17, 22).toString("hex") === "080007809b" && f[22 + 12] === 3;
const decode = (f) => ({
  srcNode: f[22 + 9], dstNode: f[22 + 8], srcSocket: f[22 + 11], dstSocket: f[22 + 10],
  checksum: (f[22 + 2] << 8) | f[22 + 3],
  control: f[ATP], bitmapOrSeq: f[ATP + 1], tid: (f[ATP + 2] << 8) | f[ATP + 3],
  // The DDP length bounds the data: a short frame is padded to 60 bytes.
  userBytes: f.subarray(ATP + 4, ATP + 8), data: f.subarray(ATP + 8, 22 + (((f[22] & 3) << 8) | f[23])),
});
const kind = (control) => ["?", "TReq", "TResp", "TRel"][control >> 6];
const hex = (b) => Buffer.from(b).toString("hex").replace(/(..)/g, "$1 ").trim();

const mode = { classicEOM: true, holdOpenSessReply: false };
const requests = new Map(); // "<C node>.<C socket>.<TID>" → { bitmap, function }
const seen = []; // every ATP frame as delivered: { from, ...decoded }
let held = null; // S's OpenSessReply, lost on purpose (variant c)
let stripped = 0;

filters.push((frame, from) => {
  if (!isATP(frame)) return undefined;
  let a = decode(frame);
  if (from === C && kind(a.control) === "TReq") {
    requests.set(`${a.srcNode}.${a.srcSocket}.${a.tid}`, { bitmap: a.bitmapOrSeq, function: a.userBytes[0] });
  }
  if (from === S && kind(a.control) === "TResp") {
    const request = requests.get(`${a.dstNode}.${a.dstSocket}.${a.tid}`);
    if (mode.holdOpenSessReply && request?.function === 4) {
      held = Buffer.from(frame);
      return null;
    }
    // System 7.5 answers OpenSess with one TResp and no EOM, whatever
    // the request's bitmap (observed: `80 00 17 CE FB 01 00 00` to a
    // request for eight). Otherwise a classic Mac sets EOM only when it
    // sends fewer packets than were asked for (PSendResponse; inferred for
    // its ASP replies): none of the request's bits above this sequence.
    const openSessReply = request?.function === 4;
    if (mode.classicEOM && request && a.control & 0x10 && (openSessReply || (request.bitmap >> (a.bitmapOrSeq + 1)) === 0)) {
      assert.equal(a.checksum, 0, "a DDP checksum would need recomputing");
      frame = Buffer.from(frame);
      frame[ATP] &= ~0x10;
      stripped++;
      a = decode(frame);
    }
  }
  seen.push({ from: from.name, ...a });
  return frame;
});

const req = (station, op, payload, label) => pumpUntil(station.request(op, payload), label);

/// The client flow, checked step by step; returns the frames it produced.
async function clientFlow(label, server) {
  seen.length = 0;
  let handle;
  const H = () => new Writer().u32(handle);
  await step(`(${label}) C clientConnect`, async () => {
    const r = ok(await req(C, OP.clientConnect, new Writer().u16(server.network).u8(server.node).u8(server.socket).done(), "connect"), "connect");
    handle = r.u32();
    return `handle ${handle}, "${r.str()}"`;
  });
  await step(`(${label}) C login as guest`, async () => {
    ok(await req(C, OP.clientLoginGuest, H().done(), "login"), "login");
  });
  await step(`(${label}) C list volumes`, async () => {
    const r = ok(await req(C, OP.clientVolumes, H().done(), "volumes"), "volumes");
    const names = Array.from({ length: r.u16() }, () => (r.u8(), r.str()));
    assert.deepEqual(names, ["Shared"]);
  });
  await step(`(${label}) C open "Shared", enumerate root and "Folder"`, async () => {
    ok(await req(C, OP.clientOpenVolume, H().str("Shared").done(), "openVolume"), "openVolume");
    let r = ok(await req(C, OP.clientList, H().str("").done(), "list"), "list");
    const items = Array.from({ length: r.u16() }, () => ({ dir: r.u8() === 1, data: r.u64(), rsrc: r.u64(), name: r.str() }));
    assert.deepEqual(items.map((i) => i.name).sort(), ["Big File", "Folder", "Read Me"]);
    r = ok(await req(C, OP.clientList, H().str("Folder").done(), "list Folder"), "list Folder");
    assert.deepEqual(Array.from({ length: r.u16() }, () => (r.u8(), r.u64(), r.u64(), r.str())), ["Inside"]);
  });
  await step(`(${label}) C read "Read Me" and "Big File" (10000 bytes)`, async () => {
    let r = ok(await req(C, OP.clientRead, H().str("Read Me").done(), "read"), "read");
    assert.deepEqual(Buffer.from(r.rest()), Buffer.from(readMe));
    r = ok(await req(C, OP.clientRead, H().str("Big File").done(), "read big"), "read big");
    assert.deepEqual(Buffer.from(r.rest()), Buffer.from(big));
  });
  await step(`(${label}) C disconnect: CloseSess for one packet, answered`, async () => {
    ok(await req(C, OP.clientDisconnect, H().done(), "disconnect"), "disconnect");
    await pumpUntil(new Promise((r) => setTimeout(r, 200)), "settle");
    const close = seen.find((f) => f.from === "C" && kind(f.control) === "TReq" && f.userBytes[0] === 1);
    assert.ok(close, "no CloseSess");
    assert.equal(close.control, 0x40, "CloseSess is ALO");
    assert.equal(close.bitmapOrSeq, 0x01, "CloseSess asks for one packet");
    assert.equal(close.userBytes[2] | close.userBytes[3], 0, "CloseSess's last two user bytes are 0");
    const reply = seen.find((f) => f.from === "S" && kind(f.control) === "TResp" && f.tid === close.tid);
    assert.ok(reply, "no CloseSessReply");
    return `CloseSess ${hex([close.control, close.bitmapOrSeq])} …, reply ctrl 0x${reply.control.toString(16)}`;
  });
  return [...seen];
}

try {
  let server;
  await step("S serverStart \"Mac Shaped\" with \"Shared\"", async () => {
    const r = ok(await req(S, OP.serverStart, new Writer().str("Mac Shaped").u16(1).u16(1).u8(0).str("Shared").done(), "serverStart"), "serverStart");
    server = { network: r.u16(), node: r.u8() };
    const d = ok(await req(C, OP.discover, new Writer().u32(1500).str("AFPServer").done(), "discover"), "discover");
    assert.equal(d.u16(), 1);
    d.str(); d.str(); d.str();
    server = { network: d.u16(), node: d.u8(), socket: d.u8() };
    return `at ${server.network}.${server.node}.${server.socket}`;
  });

  let frames = await clientFlow("a: classic-Mac EOM", server);
  await step("(a) the frames: OpenSess XO for one packet; its reply without EOM, no data; TRel; an eight-packet reply without EOM", async () => {
    const open = frames.find((f) => f.from === "C" && kind(f.control) === "TReq" && f.userBytes[0] === 4);
    assert.ok(open, "no OpenSess");
    assert.equal(open.control, 0x60, "OpenSess is XO");
    assert.equal(open.bitmapOrSeq, 0x01, "OpenSess asks for one packet");
    assert.equal(frames.filter((f) => f.from === "C" && f.tid === open.tid && kind(f.control) === "TReq").length, 1, "OpenSess answered at the first try");
    const reply = frames.find((f) => f.from === "S" && kind(f.control) === "TResp" && f.tid === open.tid);
    assert.equal(reply.control, 0x80, "the reply as System 7.5 sends it: no EOM");
    assert.equal(reply.bitmapOrSeq, 0);
    assert.equal(reply.data.length, 0);
    assert.equal(reply.userBytes[2] | reply.userBytes[3], 0, "error 0");
    assert.ok(frames.some((f) => f.from === "C" && kind(f.control) === "TRel" && f.tid === open.tid), "no TRel for the OpenSess");
    // A response that filled its request (eight packets, no EOM) completed.
    const full = new Map();
    for (const f of frames) if (f.from === "S" && kind(f.control) === "TResp") full.set(f.tid, (full.get(f.tid) ?? []).concat(f));
    const eight = [...full.values()].find((ps) => new Set(ps.map((p) => p.bitmapOrSeq)).size === 8 && ps.every((p) => !(p.control & 0x10)));
    assert.ok(eight, "no eight-packet response without EOM");
    return `OpenSess ${hex([open.control, open.bitmapOrSeq])} …; reply ${hex([reply.control, reply.bitmapOrSeq, reply.tid >> 8, reply.tid & 0xff, ...reply.userBytes])}; ${stripped} EOM bits cleared`;
  });

  mode.classicEOM = false;
  frames = await clientFlow("b: EOM on every last packet", server);
  await step("(b) the OpenSessReply carries EOM (0x90) and completes the same", async () => {
    const open = frames.find((f) => f.from === "C" && kind(f.control) === "TReq" && f.userBytes[0] === 4);
    const reply = frames.find((f) => f.from === "S" && kind(f.control) === "TResp" && f.tid === open.tid);
    assert.equal(reply.control, 0x90);
  });

  mode.classicEOM = true;
  mode.holdOpenSessReply = true;
  await step("(c) S's OpenSessReply lost on every try: C's connect times out; S holds one session", async () => {
    seen.length = 0;
    const r = await req(C, OP.clientConnect, new Writer().u16(server.network).u8(server.node).u8(server.socket).done(), "connect (lost reply)");
    assert.equal(r.status, STATUS.timedOut);
    assert.ok(held, "S never replied");
    const tries = seen.filter((f) => f.from === "C" && kind(f.control) === "TReq" && f.userBytes[0] === 4);
    assert.ok(tries.length >= 2 && new Set(tries.map((f) => f.tid)).size === 1, "retries reuse the TID");
    const sessions = ok(await req(S, OP.serverSessions, new Uint8Array(), "serverSessions"), "serverSessions").u16();
    assert.equal(sessions, 1);
    return `${tries.length} tries, status ${r.status}`;
  });
  await step("(c) the reply arrives late: C sends TRel and CloseSess for that session; S holds none", async () => {
    mode.holdOpenSessReply = false;
    const late = decode(held);
    C.inFrames.push(held);
    const end = performance.now() + 8000;
    let sessions = 1;
    while (sessions !== 0 && performance.now() < end) {
      await pumpUntil(new Promise((r) => setTimeout(r, 100)), "late close");
      sessions = ok(await req(S, OP.serverSessions, new Uint8Array(), "serverSessions"), "serverSessions").u16();
    }
    assert.equal(sessions, 0, "S still holds the session");
    assert.ok(seen.some((f) => f.from === "C" && kind(f.control) === "TRel" && f.tid === late.tid), "no TRel for the late reply");
    const close = seen.find((f) => f.from === "C" && kind(f.control) === "TReq" && f.userBytes[0] === 1);
    assert.ok(close, "no CloseSess");
    assert.equal(close.userBytes[1], late.userBytes[1], "CloseSess names the late session");
    assert.equal(close.dstSocket, late.userBytes[0], "CloseSess goes to the late reply's SSS");
    assert.equal(close.srcSocket, late.dstSocket, "from the socket the OpenSess left");
    return `session ${late.userBytes[1]} closed at socket ${late.userBytes[0]}`;
  });

  await step("C connects again normally afterwards", async () => {
    const r = ok(await req(C, OP.clientConnect, new Writer().u16(server.network).u8(server.node).u8(server.socket).done(), "connect again"), "connect again");
    const handle = r.u32();
    ok(await req(C, OP.clientDisconnect, new Writer().u32(handle).done(), "disconnect"), "disconnect");
  });
} catch (error) {
  say(`stopped: ${error.stack ?? error}`);
  steps.push(["(stopped)", "FAIL"]);
}

const failed = steps.filter(([, r]) => r === "FAIL").length;
say(`${steps.length - failed}/${steps.length} steps passed`);
say(S.pollStats());
say(C.pollStats());
process.exit(failed || steps.length === 0 ? 1 : 0);
