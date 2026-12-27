// The AFP server's own operations, driven by a fake classic Mac on the wire.
//
//   S  AFP server (embed module): one volume whose host keeps the Desktop
//      database, one whose host declines it.
//   C  AFP client (embed module).
//   F  a fake classic Mac (no module): raw EtherTalk frames, answers AARP
//      for its own address, speaks ASP and AFP itself.
//
// Steps: (a) the Finder's mount sequence with the Desktop database calls,
// against both volumes; (b) a graceful stop with a grace period and a
// server message, with F alone and with F and C; (c) the session list and the session events, including
// a session that goes silent and is timed out.
//
//   node scripts/wasm/test/server-ops.mjs AfterTalkEmbed.wasm
//
// Exit code 0 when every step passed. AT_LOG=0..4 sets the module log level.

import assert from "node:assert/strict";
import {
  OP, AFP, utf8, text, Writer, Reader, MemoryVolume, VolumeHost, Station, stations, taps,
  pumpUntil, step, steps, ok, say,
} from "./harness.mjs";

const appBytes = utf8.encode("an application's data fork");
const hostDT = new MemoryVolume(1, "Desktop Host", { "SimpleText": appBytes });
const noDT = new MemoryVolume(2, "No Desktop", { "SimpleText": appBytes });
noDT.declineDesktop = true;
// Record every volume call's status (the harness records only its name).
for (const v of [hostDT, noDT]) {
  v.results = [];
  const call = v.call.bind(v);
  v.call = (op, r) => {
    const [status, payload] = call(op, r);
    v.results.push({ name: Object.keys(OP).find((k) => OP[k] === op), status });
    return [status, payload];
  };
}
const S = new Station("S", [0x02, 0, 0, 0, 0, 0x01], new VolumeHost(hostDT, noDT));
const C = new Station("C", [0x02, 0, 0, 0, 0, 0x02], null);
stations.push(S, C);

const req = (station, op, payload = new Uint8Array(), label = "request") => pumpUntil(station.request(op, payload), label);
const wait = (ms, label = "wait") => pumpUntil(new Promise((r) => setTimeout(r, ms)), label);
const until = (cond, label, limitMs = 10000) =>
  pumpUntil(new Promise((resolve) => { const t = setInterval(() => cond() && (clearInterval(t), resolve()), 2); }), label, limitMs);
const H = (handle) => new Writer().u32(handle);
const pstr = (s) => { const b = utf8.encode(s); return [b.length, ...b]; };
const be16 = (v) => [(v >> 8) & 0xff, v & 0xff];
const be32 = (v) => [(v >>> 24) & 0xff, (v >>> 16) & 0xff, (v >>> 8) & 0xff, v & 0xff];
const fourCC = (s) => [...s].reduce((n, c) => (n << 8) | c.charCodeAt(0), 0) >>> 0;
const parseEntry = (r) => ({
  id: r.u32(), net: r.u16(), node: r.u8(), socket: r.u8(), flags: r.u8(), user: r.str(), forks: r.u16(),
  volumes: Array.from({ length: r.u8() }, () => r.str()), since: r.u64(),
});
const eventsOf = (op) => (S.serverEvents ?? []).filter((e) => e.op === op);

// ── F: a fake classic Mac ───────────────────────────────────────────────
const DDP = [0x08, 0x00, 0x07, 0x80, 0x9b], AARP = [0x00, 0x00, 0x00, 0x80, 0xf3];
const ATP_TREQ = 0x40, ATP_TRESP = 0x80, ATP_TREL = 0xc0, ATP_XO = 0x20, ATP_EOM = 0x10;
const ASP = { close: 1, command: 2, getStatus: 3, open: 4, tickle: 5, write: 6, writeContinue: 7, attention: 8 };

class FakeMac {
  constructor(mac, net, node, socket) {
    Object.assign(this, { mac: Buffer.from(mac), net, node, socket });
    this.silent = false;
    this.pending = new Map();        // tid → { packets, wanted (bits still wanted), resolve }
    this.requests = [];              // requests the server sent to F
    this.aarpRequests = [];          // AARP Requests for F's address, with time
    this.atpIn = [];                 // every ATP datagram for F
    this.writeData = null;           // what F answers a WriteContinue with
    this.nextTid = 0x1000;
  }
  snap(dst, proto, payload) {
    const n = 8 + payload.length;
    return Buffer.from([...dst, ...this.mac, n >> 8, n & 0xff, 0xaa, 0xaa, 0x03, ...proto, ...payload]);
  }
  ddp(dstMac, to, type, payload) {
    const len = 13 + payload.length;
    return this.snap(dstMac, DDP, [(len >> 8) & 3, len & 0xff, 0, 0, ...be16(to.net), ...be16(this.net), to.node, this.node, to.socket, this.socket, type, ...payload]);
  }
  deliver(frame) {
    const dst = frame.subarray(0, 6);
    for (const s of stations) if ((dst[0] & 1) || dst.equals(s.mac)) s.inFrames.push(frame);
  }
  atp(control, bitmap, tid, userBytes, data = []) {
    return [control, bitmap, ...be16(tid), ...be32(userBytes), ...data];
  }
  // One ATP transaction to the server; resolves with its response.
  transact(to, userBytes, data, { xo = true, bitmap = 0xff, dstMac = S.mac } = {}) {
    const tid = this.nextTid++;
    const done = new Promise((resolve) => this.pending.set(tid, { packets: [], wanted: bitmap, resolve }));
    this.deliver(this.ddp(dstMac, to, 3, this.atp(ATP_TREQ | (xo ? ATP_XO : 0), bitmap, tid, userBytes, data)));
    return pumpUntil(done.then((r) => {
      if (xo) this.deliver(this.ddp(dstMac, to, 3, this.atp(ATP_TREL, 0, tid, 0)));
      return r;
    }), `F transaction 0x${userBytes.toString(16)}`, 10000);
  }
  // Send an ATP request and expect nothing back (tickles).
  fire(to, userBytes) {
    this.deliver(this.ddp(S.mac, to, 3, this.atp(ATP_TREQ, 1, this.nextTid++, userBytes)));
  }
  onFrame(f) {
    if (this.silent) return;
    const proto = f.subarray(17, 22).toString("hex");
    if (proto === "00000080f3" && ((f[28] << 8) | f[29]) === 1 && ((f[47] << 8) | f[48]) === this.net && f[49] === this.node) {
      this.aarpRequests.push(performance.now());
      const resp = [0x00, 0x01, 0x80, 0x9b, 6, 4, 0x00, 0x02, ...this.mac, 0, ...be16(this.net), this.node, ...f.subarray(30, 36), ...f.subarray(36, 40)];
      this.deliver(this.snap(f.subarray(6, 12), AARP, resp));
      return;
    }
    if (proto !== "080007809b" || !f.subarray(0, 6).equals(this.mac) || f[34] !== 3) return;
    const from = { net: (f[28] << 8) | f[29], node: f[31], socket: f[33] };
    // The DDP length, not the frame's: a short frame is padded to 60 bytes.
    const atp = f.subarray(35, 22 + (((f[22] & 3) << 8) | f[23]));
    const control = atp[0] & 0xc0, seq = atp[1], tid = (atp[2] << 8) | atp[3];
    const userBytes = ((atp[4] << 24) | (atp[5] << 16) | (atp[6] << 8) | atp[7]) >>> 0;
    const data = Buffer.from(atp.subarray(8));
    this.atpIn.push({ control, tid, userBytes, at: performance.now() });
    if (control === ATP_TRESP) {
      // The requester's rule (Inside AppleTalk 9-23): an expected packet
      // clears its bit, EOM clears every higher bit, and the response is
      // complete when no bit is left.
      const p = this.pending.get(tid);
      if (!p || seq > 7 || !(p.wanted & (1 << seq))) return;
      p.packets[seq] = { userBytes, data };
      p.wanted &= ~(1 << seq);
      if (atp[0] & ATP_EOM) p.wanted &= (1 << (seq + 1)) - 1;
      if (p.wanted === 0) {
        this.pending.delete(tid);
        p.resolve({ userBytes: p.packets[0].userBytes, data: Buffer.concat(p.packets.filter(Boolean).map((x) => x.data)) });
      }
      return;
    }
    if (control !== ATP_TREQ) return;
    const fn = userBytes >>> 24;
    this.requests.push({ fn, sid: (userBytes >> 16) & 0xff, low: userBytes & 0xffff, tid, at: performance.now(), data });
    // One response packet. Like a classic Mac's ATP, EOM only when that is
    // fewer packets than the request asked for (bits above packet 0).
    const bitmap = atp[1];
    const answer = (payload = []) => this.deliver(this.ddp(f.subarray(6, 12), from, 3, this.atp(ATP_TRESP | (bitmap > 1 ? ATP_EOM : 0), 0, tid, 0, payload)));
    if (fn === ASP.attention || fn === ASP.close) answer();
    else if (fn === ASP.writeContinue) { if (!this.holdWriteData) answer(this.writeData ?? []); }
    // Server tickles are never answered (ASP: any packet keeps a session).
  }
}

// An ASP session from F to a server socket.
class MacSession {
  constructor(mac, sls) { this.mac = mac; this.sls = sls; this.seq = 0; }
  async open() {
    const r = await this.mac.transact(this.sls, (ASP.open << 24) | (this.mac.socket << 16) | 0x0100, [], { bitmap: 0x01 });
    this.sss = r.userBytes >>> 24;
    this.sid = (r.userBytes >> 16) & 0xff;
    this.error = (r.userBytes << 16) >> 16;
    return this.error;
  }
  get to() { return { ...this.sls, socket: this.sss }; }
  // One AFP command; resolves to { code, data } (code: the AFP result).
  async command(bytes, fn = ASP.command) {
    const seq = this.seq++ & 0xffff;
    const r = await this.mac.transact(this.to, ((fn << 24) | (this.sid << 16) | seq) >>> 0, bytes);
    return { code: r.userBytes | 0, data: r.data };
  }
  tickle() { this.mac.fire(this.to, (ASP.tickle << 24) | (this.sid << 16)); }
  async close() { return this.mac.transact(this.to, (ASP.close << 24) | (this.sid << 16), [], { xo: false, bitmap: 0x01 }); }
}
const expectOK = (r, label) => { if (r.code !== 0) throw new Error(`${label}: AFP result ${r.code}`); return r.data; };

// Every node number a station uses, so F takes one nobody holds (it does
// not probe).
const usedNodes = new Set();
taps.push({ promiscuous: true, mac: Buffer.alloc(6), onFrame(f) {
  if (f.subarray(17, 22).toString("hex") === "080007809b" && stations.some((s) => s.mac.equals(f.subarray(6, 12)))) usedNodes.add(f[31]);
} });
// Attention requests from S to C and C's ATP responses, from the wire.
const toC = { attentions: [], responses: [] };
taps.push({ promiscuous: true, mac: Buffer.alloc(6), onFrame(f) {
  if (f.subarray(17, 22).toString("hex") !== "080007809b" || f[34] !== 3) return;
  const a = f.subarray(35), tid = (a[2] << 8) | a[3];
  if (f.subarray(6, 12).equals(S.mac) && f.subarray(0, 6).equals(C.mac) && (a[0] & 0xc0) === 0x40 && a[4] === 8) toC.attentions.push({ tid, at: performance.now() });
  if (f.subarray(6, 12).equals(C.mac) && f.subarray(0, 6).equals(S.mac) && (a[0] & 0xc0) === 0x80) toC.responses.push({ tid, at: performance.now() });
} });
const F = new FakeMac([0xb2, 0, 0, 0, 0, 0x0f], 0xff00, 0, 0xfd);
taps.push(F);

async function serverStart(volumes, extra) {
  const w = new Writer().str("Ops Server").u16(volumes.length);
  for (const [id, flags, name] of volumes) w.u16(id).u8(flags).str(name);
  if (extra) extra(w);
  const r = ok(await req(S, OP.serverStart, w.done(), "serverStart"), "serverStart");
  const at = { network: r.u16(), node: r.u8() };
  const d = ok(await req(C, OP.discover, new Writer().u32(1000).str("AFPServer").done(), "discover"), "discover");
  assert.equal(d.u16(), 1);
  const e = { object: d.str(), type: d.str(), zone: d.str(), net: d.u16(), node: d.u8(), socket: d.u8() };
  usedNodes.add(at.node);
  if (!F.node || usedNodes.has(F.node)) F.node = Array.from({ length: 253 }, (_, i) => i + 1).find((n) => !usedNodes.has(n));
  return { net: e.net, node: e.node, socket: e.socket };
}

const LOGIN_GUEST = [0x12, ...pstr("AFPVersion 2.1"), ...pstr("No User Authent")];
const ICON = Uint8Array.from({ length: 256 }, (_, i) => (i * 13) & 0xff);
const TTXT = fourCC("ttxt"), APPL = fourCC("APPL");

// The Finder's mount sequence, as a classic Mac sends it.
async function finderMount(sls, volumeName) {
  const log = [];
  const status = await F.transact(sls, ASP.getStatus << 24, [], { xo: false });
  assert.ok(status.data.length > 20, "GetStatus reply");
  log.push(`GetStatus ${status.data.length} B`);
  const session = new MacSession(F, sls);
  const aarpBefore = F.aarpRequests.length;
  const openSent = performance.now();
  assert.equal(await session.open(), 0, "OpenSess error");
  const verified = F.aarpRequests.slice(aarpBefore).filter((t) => t >= openSent);
  log.push(`OpenSess sid ${session.sid} (${verified.length ? `${verified.length} AARP request answered first` : "binding already verified"})`);
  expectOK(await session.command(LOGIN_GUEST), "FPLogin");
  expectOK(await session.command([0x10, 0]), "FPGetSrvrParms");
  const vol = expectOK(await session.command([0x18, 0, ...be16(0x0020), ...pstr(volumeName)]), "FPOpenVol");
  const volumeID = vol.readUInt16BE(2);
  expectOK(await session.command([0x11, 0, ...be16(volumeID), ...be16(0x0020)]), "FPGetVolParms");
  const ref = expectOK(await session.command([0x30, 0, ...be16(volumeID)]), "FPOpenDT").readUInt16BE(0);
  const getIcon = () => session.command([0x33, 0, ...be16(ref), ...be32(TTXT), ...be32(APPL), 1, 0, ...be16(256)]);
  assert.equal((await getIcon()).code, AFP.itemNotFound, "FPGetIcon before FPAddIcon");
  F.writeData = ICON;
  const tag = 0x1234abcd;
  const wcBefore = F.requests.filter((q) => q.fn === ASP.writeContinue).length;
  expectOK(await session.command([0xc0, 0, ...be16(ref), ...be32(TTXT), ...be32(APPL), 1, 0, ...be32(tag), ...be16(ICON.length)], ASP.write), "FPAddIcon");
  const wc = F.requests.filter((q) => q.fn === ASP.writeContinue).slice(wcBefore);
  assert.equal(wc.length, 1, "one WriteContinue");
  assert.equal(wc[0].data.readUInt16BE(0), ICON.length, "WriteContinue buffer size");
  assert.deepEqual(expectOK(await getIcon(), "FPGetIcon"), Buffer.from(ICON));
  const info = expectOK(await session.command([0x34, 0, ...be16(ref), ...be32(TTXT), ...be16(1)]), "FPGetIconInfo");
  assert.deepEqual([info.readUInt32BE(0), info.readUInt32BE(4), info[8], info.readUInt16BE(10)], [tag, APPL, 1, 256]);
  const applTag = 0x0a0b0c0d;
  expectOK(await session.command([0x35, 0, ...be16(ref), ...be32(2), ...be32(TTXT), ...be32(applTag), 2, ...pstr("SimpleText")]), "FPAddAPPL");
  for (const index of [0, 1]) {
    // Bitmap: parent directory ID, file number, data fork length.
    const appl = expectOK(await session.command([0x37, 0, ...be16(ref), ...be32(TTXT), ...be16(index), ...be16(0x0302)]), `FPGetAPPL ${index}`);
    assert.equal(appl.readUInt16BE(0), 0x0302);
    assert.equal(appl.readUInt32BE(2), applTag, "APPL tag");
    assert.equal(appl.readUInt32BE(6), 2, "APPL parent directory");
    assert.equal(appl.readUInt32BE(14), appBytes.length, "APPL data fork length");
  }
  assert.equal((await session.command([0x37, 0, ...be16(ref), ...be32(TTXT), ...be16(2), ...be16(0x0302)])).code, AFP.itemNotFound, "FPGetAPPL past the end");
  const pathname = [2, ...pstr("SimpleText")];
  const comment = "Edits text files.";
  const head = [0x38, 0, ...be16(ref), ...be32(2), ...pathname];
  expectOK(await session.command([...head, ...(head.length % 2 ? [0] : []), ...pstr(comment)]), "FPAddComment");
  const got = expectOK(await session.command([0x3a, 0, ...be16(ref), ...be32(2), ...pathname]), "FPGetComment");
  assert.equal(text.decode(got.subarray(1, 1 + got[0])), comment);
  expectOK(await session.command([0x31, 0, ...be16(ref)]), "FPCloseDT");
  expectOK(await session.command([0x14, 0]), "FPLogout");
  const closed = await session.close();
  assert.equal(closed.userBytes, 0, "CloseSess reply");
  log.push(`FPLogin … FPOpenDT (ref ${ref}), icon/APPL/comment round trips, FPCloseDT, FPLogout, CloseSess`);
  return { log, verified };
}

let failed = false;
try {
  let sls;
  await step("S starts with a Desktop-keeping volume and a declining one; F is a fake Mac on the LAN", async () => {
    sls = await serverStart([[1, 0x02, "Desktop Host"], [2, 0x02, "No Desktop"]]);
    return `SLS ${sls.net}.${sls.node}.${sls.socket}; F at ${F.net}.${F.node}.${F.socket}`;
  });

  await step("(a1) Finder mount sequence on a volume whose host keeps the Desktop database", async () => {
    hostDT.results.length = 0;
    const { log, verified } = await finderMount(sls, "Desktop Host");
    assert.ok(verified.length >= 1, "the server sent no AARP Request to verify the OpenSess");
    const dt = hostDT.results.filter((r) => r.name.startsWith("dt"));
    for (const name of ["dtGetIcon", "dtAddIcon", "dtGetIconInfo", "dtAddAppl", "dtGetAppl", "dtSetComment", "dtGetComment"]) {
      assert.ok(dt.some((r) => r.name === name), `the host was never asked ${name}`);
    }
    assert.ok(dt.every((r) => r.status === 0 || (r.status === AFP.itemNotFound && (r.name === "dtGetIcon" || r.name === "dtGetAppl"))), JSON.stringify(dt));
    const stored = hostDT.dt;
    assert.deepEqual(Buffer.from(stored.icons.get(`${TTXT}/${APPL}/1`).bitmap), Buffer.from(ICON));
    assert.deepEqual(stored.appls.map((a) => [a.creator, a.dir, a.name, a.tag]), [[TTXT, 2, "SimpleText", 0x0a0b0c0d]]);
    assert.equal(text.decode(stored.comments.get(hostDT.find("SimpleText").id)), "Edits text files.");
    assert.equal(hostDT.find("Desktop"), undefined);
    return `${log.join("; ")}; host stored the icon, the APPL mapping and the comment (${dt.length} dt calls, all answered by the host)`;
  });

  await step("(a2) the same sequence on a volume whose host declines every Desktop call", async () => {
    noDT.results.length = 0;
    const { log } = await finderMount(sls, "No Desktop");
    const dt = noDT.results.filter((r) => r.name.startsWith("dt"));
    assert.ok(dt.length >= 7, `only ${dt.length} dt calls reached the host`);
    assert.ok(dt.every((r) => r.status === AFP.callNotSupported), JSON.stringify(dt));
    assert.equal(noDT.dt, undefined, "the declining host stored something");
    assert.ok(!noDT.results.some((r) => r.name === "volumeCreateFile"), "a file was created");
    assert.equal(noDT.find("Desktop"), undefined, "a Desktop file exists");
    return `${log.join("; ")}; all ${dt.length} dt calls declined (-5024) by the host, the Mac still got every answer from the module's memory; no Desktop file`;
  });

  await step("(a3) names with `/` (a Mac name character): open, read and create them; `:` is refused", async () => {
    const q3 = hostDT.addFile(2, "Q3/ report.txt", utf8.encode("third quarter"));
    const session = new MacSession(F, sls);
    assert.equal(await session.open(), 0);
    expectOK(await session.command(LOGIN_GUEST), "FPLogin");
    const vol = expectOK(await session.command([0x18, 0, ...be16(0x0020), ...pstr("Desktop Host")]), "FPOpenVol").readUInt16BE(2);
    const open = expectOK(await session.command([0x1a, 0, ...be16(vol), ...be32(2), ...be16(0), ...be16(1), 2, ...pstr("Q3/ report.txt")]), "FPOpenFork Q3/ report.txt");
    const ref = open.readUInt16BE(2);
    const read = await session.command([0x1b, 0, ...be16(ref), ...be32(0), ...be32(64), 0, 0]);
    assert.equal(text.decode(read.data), "third quarter", `FPRead result ${read.code}`);
    expectOK(await session.command([0x04, 0, ...be16(ref)]), "FPCloseFork");
    expectOK(await session.command([0x07, 0, ...be16(vol), ...be32(2), 2, ...pstr("Notes 1/2")]), "FPCreateFile Notes 1/2");
    const created = hostDT.children(2).find((n) => n.name === "Notes 1/2");
    assert.ok(created && !created.dir, "the host got the name `Notes 1/2` as one element");
    const colon = await session.command([0x07, 0, ...be16(vol), ...be32(2), 2, ...pstr("a:b")]);
    assert.equal(colon.code, AFP.paramErr, "FPCreateFile a:b");
    assert.ok(!hostDT.children(2).some((n) => n.name.includes(":")), "a `:` name reached the host");
    expectOK(await session.command([0x08, 0, ...be16(vol), ...be32(2), 2, ...pstr("Notes 1/2")]), "FPDelete Notes 1/2");
    expectOK(await session.command([0x14, 0]), "FPLogout");
    await session.close();
    hostDT.nodes.delete(q3.id);
    return `opened and read "Q3/ report.txt" (${read.data.length} B), created and deleted "Notes 1/2" (one host element), "a:b" refused with ParamErr`;
  });

  await step("(b1) graceful stop with only F connected: attention 0xA000, FPGetSrvrMsg, CloseSess after ~2 s", async () => {
    const session = new MacSession(F, sls);
    assert.equal(await session.open(), 0);
    expectOK(await session.command(LOGIN_GUEST), "FPLogin");
    const reqBefore = F.requests.length;
    const started = performance.now();
    let stoppedAt = 0;
    const stop = S.request(OP.serverStop, new Writer().u32(2).str("going down").done()).then((r) => { stoppedAt = performance.now(); return r; });
    await until(() => F.requests.slice(reqBefore).some((q) => q.fn === ASP.attention), "attention");
    const attention = F.requests.slice(reqBefore).find((q) => q.fn === ASP.attention);
    assert.equal(attention.sid, session.sid);
    assert.equal(attention.low, 0xa000, `attention code 0x${attention.low.toString(16)}`);
    const msg = expectOK(await session.command([0x26, 0, ...be16(1), ...be16(1)]), "FPGetSrvrMsg");
    assert.equal(text.decode(msg.subarray(5, 5 + msg[4])), "going down");
    await until(() => F.requests.slice(reqBefore).some((q) => q.fn === ASP.close), "CloseSess", 15000);
    const close = F.requests.slice(reqBefore).find((q) => q.fn === ASP.close);
    ok(await pumpUntil(stop, "serverStop"), "serverStop");
    const closeAfter = close.at - started;
    assert.ok(closeAfter >= 1900 && closeAfter < 3500, `CloseSess ${closeAfter.toFixed(0)} ms after the stop request`);
    assert.ok(stoppedAt >= close.at, "serverStop completed before the CloseSess");
    sls = await serverStart([[1, 0x02, "Desktop Host"], [2, 0x02, "No Desktop"]]);
    return `attention 0x${attention.low.toString(16)} at +${(attention.at - started).toFixed(0)} ms, message "going down", CloseSess at +${closeAfter.toFixed(0)} ms, serverStop at +${(stoppedAt - started).toFixed(0)} ms; S restarted`;
  });

  await step("(b2) graceful stop with F and C: attention 0xA000, FPGetSrvrMsg during the grace, CloseSess and C sessionLost after the grace", async () => {
    const session = new MacSession(F, sls);
    assert.equal(await session.open(), 0);
    expectOK(await session.command(LOGIN_GUEST), "FPLogin");
    const conn = ok(await req(C, OP.clientConnect, new Writer().u16(sls.net).u8(sls.node).u8(sls.socket).done(), "connect"), "connect");
    const handle = conn.u32();
    ok(await req(C, OP.clientLoginGuest, H(handle).done(), "login"), "login");
    const reqBefore = F.requests.length;
    const started = performance.now();
    let stoppedAt = 0;
    const stop = S.request(OP.serverStop, new Writer().u32(2).str("going down").done()).then((r) => { stoppedAt = performance.now(); return r; });
    await until(() => F.requests.slice(reqBefore).some((q) => q.fn === ASP.attention), "attention");
    const attention = F.requests.slice(reqBefore).find((q) => q.fn === ASP.attention);
    assert.equal(attention.sid, session.sid);
    assert.equal(attention.low, 0xa000, `attention code 0x${attention.low.toString(16)}`);
    const msg = expectOK(await session.command([0x26, 0, ...be16(1), ...be16(1)]), "FPGetSrvrMsg");
    assert.equal(msg.readUInt16BE(0), 1);
    assert.equal(text.decode(msg.subarray(5, 5 + msg[4])), "going down");
    const msgAt = performance.now();
    await until(() => F.requests.slice(reqBefore).some((q) => q.fn === ASP.close), "CloseSess", 15000);
    const close = F.requests.slice(reqBefore).find((q) => q.fn === ASP.close);
    const r = await pumpUntil(stop, "serverStop");
    ok(r, "serverStop");
    await until(() => C.lost.length > 0, "C sessionLost");
    assert.equal(C.lost[0].handle, handle);
    assert.equal(C.lost[0].reason, 1);
    const closeAfter = close.at - started;
    assert.ok(closeAfter >= 1900, `CloseSess ${closeAfter.toFixed(0)} ms after the stop request`);
    assert.ok(msgAt < close.at, "FPGetSrvrMsg answered after the CloseSess");
    // The grace starts once every session answered (or ignored four
    // tries of) the attention: with C answering, ~2 s as in (b1).
    const cAttentions = toC.attentions.filter((a) => a.at >= started);
    const cAcked = cAttentions.some((a) => toC.responses.some((r) => r.tid === a.tid));
    if (cAcked) assert.ok(closeAfter < 3500, `CloseSess ${closeAfter.toFixed(0)} ms after the stop request`);
    const cNote = cAcked ? "C acknowledged the attention"
      : `NOTE: C never answered the attention (${cAttentions.length} Attention requests, no AttentionReply), so the grace began only after the retries`;
    assert.ok(stoppedAt >= close.at, "serverStop completed before the CloseSess");
    ok(await req(C, OP.clientDisconnect, H(handle).done(), "release"), "release");
    // No client-side attention event (op 0x84) exists in this ABI.
    return `attention 0x${attention.low.toString(16)} to F at +${(attention.at - started).toFixed(0)} ms (acked), message "going down", CloseSess at +${closeAfter.toFixed(0)} ms, C sessionLost reason ${C.lost[0].reason}, serverStop at +${(stoppedAt - started).toFixed(0)} ms; ${cNote}; client attention event: not in this ABI (skipped)`;
  });

  await step("(c) restart with users and a 1 s tickle / 3 s timeout: serverSessions and session events", async () => {
    S.serverEvents = [];
    sls = await serverStart([[1, 0x02, "Desktop Host"]], (w) => {
      w.u16(0x0001).u16(1).str("alice").u8(6).bytes(utf8.encode("secret")).u16(0).u32(1000).u32(3000);
    });
    // F logs in as alice (cleartext), opens the volume and a fork.
    let session = new MacSession(F, sls);
    assert.equal(await session.open(), 0);
    const tickles = setInterval(() => session.sid !== undefined && !F.silent && session.tickle(), 400);
    try {
      const head = [0x12, ...pstr("AFPVersion 2.1"), ...pstr("Cleartxt Passwrd"), ...pstr("alice")];
      const pw = [...utf8.encode("secret"), 0, 0];
      expectOK(await session.command([...head, ...(head.length % 2 ? [0] : []), ...pw]), "FPLogin alice");
      const vol = expectOK(await session.command([0x18, 0, ...be16(0x0020), ...pstr("Desktop Host")]), "FPOpenVol").readUInt16BE(2);
      expectOK(await session.command([0x1a, 0, ...be16(vol), ...be32(2), ...be16(0), ...be16(1), 2, ...pstr("SimpleText")]), "FPOpenFork");
      // Match C's client ASP tickle/timeout timing (1 s / 3 s) to S's shortened server timing:
      // per Inside AppleTalk Ch. 11 & .XPP (DRVR:40), server tickles are never answered with TResp,
      // so each end keeps the session alive by sending its own outbound tickles.
      const conn = ok(
        await req(C, OP.clientConnect, new Writer().u16(sls.net).u8(sls.node).u8(sls.socket).u32(1000).u32(3000).done(), "connect"),
        "connect"
      );
      const handle = conn.u32();
      ok(await req(C, OP.clientLoginGuest, H(handle).done(), "login"), "login");
      ok(await req(C, OP.clientOpenVolume, H(handle).str("Desktop Host").done(), "open volume"), "open volume");
      // Outlive a few timeouts' worth of tickles: both sessions stay.
      await wait(4000, "idle with tickles");
      const r = ok(await req(S, OP.serverSessions, new Uint8Array(), "serverSessions"), "serverSessions");
      const list = Array.from({ length: r.u16() }, () => parseEntry(r));
      assert.equal(list.length, 2, JSON.stringify(list));
      const f = list.find((e) => e.node === F.node), c = list.find((e) => e.node !== F.node);
      assert.ok(f && c, JSON.stringify(list));
      assert.deepEqual([f.net, f.socket, f.flags, f.user, f.forks, f.volumes], [F.net, F.socket, 0x01, "alice", 1, ["Desktop Host"]]);
      assert.deepEqual([c.flags, c.forks, c.volumes], [0x03, 0, ["Desktop Host"]]);
      assert.ok(Math.abs(f.since - Date.now()) < 60000, `connected since ${f.since}`);
      const opened = eventsOf(OP.serverSessionOpened).map((e) => parseEntry(new Reader(e.payload)));
      assert.deepEqual(opened.map((e) => e.id).sort(), [f.id, c.id].sort(), "serverSessionOpened events");

      // F closes: reason 1.
      expectOK(await session.command([0x14, 0]), "FPLogout");
      await session.close();
      await until(() => eventsOf(OP.serverSessionClosed).length >= 1, "closed event");
      const closed1 = new Reader(eventsOf(OP.serverSessionClosed)[0].payload);
      assert.deepEqual([closed1.u32(), closed1.u8()], [f.id, 1]);

      // F opens again, then goes silent: reason 2 after ~3 s.
      session = new MacSession(F, sls);
      assert.equal(await session.open(), 0);
      expectOK(await session.command(LOGIN_GUEST), "FPLogin guest");
      await until(() => eventsOf(OP.serverSessionOpened).length >= 3, "third open event");
      const silentID = new Reader(eventsOf(OP.serverSessionOpened)[2].payload).u32();
      F.silent = true;
      const silentAt = performance.now();
      await until(() => eventsOf(OP.serverSessionClosed).length >= 2, "timeout event", 10000);
      const ev2 = eventsOf(OP.serverSessionClosed)[1];
      const closed2 = new Reader(ev2.payload);
      assert.deepEqual([closed2.u32(), closed2.u8()], [silentID, 2]);
      const after = ev2.at - silentAt;
      assert.ok(after >= 2500 && after < 6000, `timed out ${after.toFixed(0)} ms after going silent`);
      F.silent = false;

      // serverStop: C's session closes with reason 3.
      ok(await req(S, OP.serverStop, new Uint8Array(), "serverStop"), "serverStop");
      await until(() => eventsOf(OP.serverSessionClosed).length >= 3, "stop event");
      const closed3 = new Reader(eventsOf(OP.serverSessionClosed)[2].payload);
      assert.deepEqual([closed3.u32(), closed3.u8()], [c.id, 3]);
      await until(() => C.lost.some((l) => l.handle === handle), "C sessionLost");
      return `sessions: F ${f.id} alice flags ${f.flags} forks ${f.forks} [${f.volumes}], C ${c.id} guest flags ${c.flags}; closed: F reason 1, silent F reason 2 after ${after.toFixed(0)} ms, C reason 3 at stop`;
    } finally {
      clearInterval(tickles);
    }
  });

  // (d) The order a stop ends a session in: the command in progress is
  // answered first, then the session's forks close, then CloseSess.
  // F opens a fork and closes it; the host holds the forkClose answer.
  async function forkCloseInFlight() {
    const session = new MacSession(F, sls);
    assert.equal(await session.open(), 0);
    expectOK(await session.command(LOGIN_GUEST), "FPLogin");
    const vol = expectOK(await session.command([0x18, 0, ...be16(0x0020), ...pstr("Desktop Host")]), "FPOpenVol").readUInt16BE(2);
    const ref = expectOK(await session.command([0x1a, 0, ...be16(vol), ...be32(2), ...be16(0), ...be16(1), 2, ...pstr("SimpleText")]), "FPOpenFork").readUInt16BE(2);
    S.deferOps = new Set([OP.forkClose]);
    const atpBefore = F.atpIn.length, reqBefore = F.requests.length;
    const seq = session.seq & 0xffff;
    // Not pumped here: the caller pumps (one pump loop at a time).
    const tid = F.nextTid;
    const reply = new Promise((resolve) => F.pending.set(tid, { packets: [], wanted: 0xff, resolve }));
    F.nextTid++;
    session.seq++;
    F.deliver(F.ddp(S.mac, session.to, 3, F.atp(ATP_TREQ | ATP_XO, 0xff, tid, ((ASP.command << 24) | (session.sid << 16) | seq) >>> 0, [0x04, 0, ...be16(ref)])));
    await until(() => (S.deferred ?? []).some((c) => c.op === OP.forkClose), "the host has the forkClose");
    return { session, tid, reply, atpBefore, reqBefore };
  }
  // The reply and the CloseSess as F received them (`at`: their position
  // among the ATP datagrams F received, so "before" is wire order).
  const order = (f, tid) => {
    const seen = F.atpIn.slice(f.atpBefore);
    const r = seen.findIndex((a) => a.control === ATP_TRESP && a.tid === tid);
    const c = seen.findIndex((a) => a.control === ATP_TREQ && a.userBytes >>> 24 === ASP.close);
    return { resp: r < 0 ? undefined : { at: r, time: seen[r].at }, close: c < 0 ? undefined : { at: c, time: seen[c].at } };
  };

  await step("(d1) serverStop while a fork close waits for the host: the close's reply (NoErr) goes out, then CloseSess", async () => {
    S.serverEvents = [];
    sls = await serverStart([[1, 0x02, "Desktop Host"]]);
    const f = await forkCloseInFlight();
    let stopped = false;
    const stopping = S.request(OP.serverStop).then((r) => { stopped = true; return r; });
    await wait(400, "the stop waits for the host");
    let { resp, close } = order(f, f.tid);
    assert.ok(!resp && !close && !stopped, `before the host answered: reply ${!!resp}, CloseSess ${!!close}, stopped ${stopped}`);
    S.deferOps = null;
    S.releaseDeferred();
    const r = await pumpUntil(f.reply, "FPCloseFork reply");
    assert.equal(r.userBytes | 0, 0, "FPCloseFork result");
    ok(await pumpUntil(stopping, "serverStop"), "serverStop");
    await until(() => order(f, f.tid).close, "CloseSess");
    ({ resp, close } = order(f, f.tid));
    assert.ok(resp.at < close.at, "CloseSess before the FPCloseFork reply");
    const closed = eventsOf(OP.serverSessionClosed).map((e) => new Reader(e.payload)).map((x) => [x.u32(), x.u8()]);
    assert.equal(closed.length, 1);
    assert.equal(closed[0][1], 3, "reason: the server stopped");
    return `FPCloseFork reply NoErr, then CloseSess (${(close.time - resp.time).toFixed(1)} ms later), serverStop done, session closed reason 3`;
  });

  await step("(d2) serverStop with a 500 ms reply timeout and a host that never answers: ServerGoingDown, then CloseSess", async () => {
    S.serverEvents = [];
    sls = await serverStart([[1, 0x02, "Desktop Host"]]);
    const f = await forkCloseInFlight();
    const started = performance.now();
    const stopping = S.request(OP.serverStop, new Writer().u32(0).str("").u32(500).done());
    const r = await pumpUntil(f.reply, "FPCloseFork reply", 5000);
    const replyAfter = performance.now() - started;
    assert.equal(r.userBytes | 0, AFP.serverGoingDown, "FPCloseFork result");
    assert.ok(replyAfter >= 450 && replyAfter < 2000, `reply ${replyAfter.toFixed(0)} ms after the stop`);
    ok(await pumpUntil(stopping, "serverStop", 5000), "serverStop");
    const stopAfter = performance.now() - started;
    await until(() => order(f, f.tid).close, "CloseSess");
    const { resp, close } = order(f, f.tid);
    assert.ok(resp.at < close.at, "CloseSess before the reply");
    assert.equal(eventsOf(OP.serverSessionClosed).length, 1, "session closed event");
    // The host answers at last: nothing more reaches F.
    const atpCount = F.atpIn.length;
    S.deferOps = null;
    S.releaseDeferred();
    await wait(200, "late answer");
    assert.ok(!F.atpIn.slice(atpCount).some((a) => a.control === ATP_TRESP && a.tid === f.tid), "a second reply");
    return `ServerGoingDown ${replyAfter.toFixed(0)} ms after serverStop, CloseSess after it, serverStop done at ${stopAfter.toFixed(0)} ms`;
  });

  await step("(d3) the station closes while a fork close waits for the host: the reply goes out, then CloseSess", async () => {
    sls = await serverStart([[1, 0x02, "Desktop Host"]]);
    const f = await forkCloseInFlight();
    S.close();
    await wait(400, "the closing station waits for the host");
    let { resp, close } = order(f, f.tid);
    assert.ok(!resp && !close, `before the host answered: reply ${!!resp}, CloseSess ${!!close}`);
    S.deferOps = null;
    S.releaseDeferred();
    const r = await pumpUntil(f.reply, "FPCloseFork reply");
    assert.equal(r.userBytes | 0, 0, "FPCloseFork result");
    await until(() => order(f, f.tid).close, "CloseSess");
    ({ resp, close } = order(f, f.tid));
    assert.ok(resp.at < close.at, "CloseSess before the reply");
    S.reopen();
    return `FPCloseFork reply NoErr, then CloseSess (${(close.time - resp.time).toFixed(1)} ms later); S reopened`;
  });

  await step("(d4) serverStop while a write waits for its data: ServerGoingDown (the write is never carried out), then CloseSess", async () => {
    sls = await serverStart([[1, 0x02, "Desktop Host"]]);
    const session = new MacSession(F, sls);
    assert.equal(await session.open(), 0);
    expectOK(await session.command(LOGIN_GUEST), "FPLogin");
    const vol = expectOK(await session.command([0x18, 0, ...be16(0x0020), ...pstr("Desktop Host")]), "FPOpenVol").readUInt16BE(2);
    const ref = expectOK(await session.command([0x1a, 0, ...be16(vol), ...be32(2), ...be16(0), ...be16(3), 2, ...pstr("SimpleText")]), "FPOpenFork").readUInt16BE(2);
    F.holdWriteData = true;  // F never sends the data the server asks for
    const atpBefore = F.atpIn.length;
    const wcBefore = F.requests.filter((q) => q.fn === ASP.writeContinue).length;
    const tid = F.nextTid++;
    const seq = session.seq++ & 0xffff;
    const reply = new Promise((resolve) => F.pending.set(tid, { packets: [], wanted: 0xff, resolve }));
    F.deliver(F.ddp(S.mac, session.to, 3, F.atp(ATP_TREQ | ATP_XO, 0xff, tid, ((ASP.write << 24) | (session.sid << 16) | seq) >>> 0,
      [0x21, 0, ...be16(ref), ...be32(0), ...be32(16)])));
    await until(() => F.requests.filter((q) => q.fn === ASP.writeContinue).length > wcBefore, "WriteContinue");
    const writesBefore = hostDT.calls.filter((c) => c === "forkWrite").length;
    const stopping = S.request(OP.serverStop);
    const r = await pumpUntil(reply, "FPWrite reply", 10000);
    assert.equal(r.userBytes | 0, AFP.serverGoingDown, "FPWrite result");
    ok(await pumpUntil(stopping, "serverStop"), "serverStop");
    const seen = F.atpIn.slice(atpBefore);
    const resp = seen.findIndex((a) => a.control === ATP_TRESP && a.tid === tid);
    const close = seen.findIndex((a) => a.control === ATP_TREQ && a.userBytes >>> 24 === ASP.close);
    assert.ok(resp >= 0 && close > resp, `reply at ${resp}, CloseSess at ${close}`);
    assert.equal(hostDT.calls.filter((c) => c === "forkWrite").length, writesBefore, "the write reached the host");
    F.holdWriteData = false;
    return "FPWrite answered ServerGoingDown, then CloseSess; no forkWrite reached the host";
  });

  for (const s of stations) say(`poll: ${s.pollStats()}`);
} catch {
  failed = true;
}
say(`RESULT ${steps.filter(([, s]) => s === "PASS").length}/${steps.length} steps passed${failed ? " (stopped at the first failure)" : ""}`);
process.exit(failed ? 1 : 0);
