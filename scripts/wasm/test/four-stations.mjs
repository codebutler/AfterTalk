// Four stations on one Ethernet segment, every role at once on one station.
//
//   A  AFP server "Alpha" (volumes "Shared" and read-only "Locked"); later
//      also a client of C's server.
//   B  AFP server "Beta" (one volume).
//   C  AFP server "Gamma" AND a client holding sessions to Alpha (two),
//      Beta and Gamma itself, with requests in flight on several at once.
//   D  a fake classic Mac (no module): a Chooser lookup, and forged
//      CloseSess packets against C's session with Alpha.
//
//   node scripts/wasm/test/four-stations.mjs AfterTalkEmbed.wasm
//
// Exit code 0 when every step passed. AT_LOG=0..4 sets the module log level.

import assert from "node:assert/strict";
import {
  OP, STATUS, AFP, utf8, text, Writer, Reader, MemoryVolume, VolumeHost, Station, stations, taps,
  pumpUntil, step, steps, ok, say,
} from "./harness.mjs";

const big = Uint8Array.from({ length: 10_000 }, (_, i) => (i * 7) & 0xff);
const alphaShared = new MemoryVolume(1, "Shared", { "Read Me": utf8.encode("alpha\r"), "Big File": big });
const alphaLocked = new MemoryVolume(2, "Locked", { "Notes": utf8.encode("read-only") });
const betaDisk = new MemoryVolume(1, "Beta Disk", { "Beta.txt": utf8.encode("beta\r") });
const gammaDisk = new MemoryVolume(1, "Gamma Disk", { "Gamma.txt": utf8.encode("gamma\r") });
const A = new Station("A", [0x02, 0, 0, 0, 0, 0x0a], new VolumeHost(alphaShared, alphaLocked));
const B = new Station("B", [0x02, 0, 0, 0, 0, 0x0b], new VolumeHost(betaDisk));
const C = new Station("C", [0x02, 0, 0, 0, 0, 0x0c], new VolumeHost(gammaDisk));
stations.push(A, B, C);

const H = (handle) => new Writer().u32(handle);
const pstr = (s) => [s.length, ...utf8.encode(s)];
const parseEntities = (r) => Array.from({ length: r.u16() }, () => ({ object: r.str(), type: r.str(), zone: r.str(), network: r.u16(), node: r.u8(), socket: r.u8() }));
const req = (station, op, payload = new Uint8Array(), label = "request") => pumpUntil(station.request(op, payload), label);
const all = (promises, label) => pumpUntil(Promise.all(promises), label);

async function connect(station, server) {
  const r = ok(await req(station, OP.clientConnect, new Writer().u16(server.network).u8(server.node).u8(server.socket).done(), "connect"), "connect");
  return { handle: r.u32(), name: r.str() };
}
async function mount(station, server, volume) {
  const session = await connect(station, server);
  ok(await req(station, OP.clientLoginGuest, H(session.handle).done(), "login"), "login");
  ok(await req(station, OP.clientOpenVolume, H(session.handle).str(volume).done(), "open volume"), "open volume");
  return session.handle;
}
async function serverStart(station, name, volumes) {
  const w = new Writer().str(name).u16(volumes.length);
  for (const [id, flags, volume] of volumes) w.u16(id).u8(flags).str(volume);
  const r = ok(await req(station, OP.serverStart, w.done(), "serverStart"), "serverStart");
  return { network: r.u16(), node: r.u8() };
}

let failed = false;
try {
  const servers = {};
  await step("A, B and C start their servers (Alpha, Beta, Gamma)", async () => {
    servers.alpha = await serverStart(A, "Alpha", [[1, 0, "Shared"], [2, 1, "Locked"]]);
    servers.beta = await serverStart(B, "Beta", [[1, 0, "Beta Disk"]]);
    servers.gamma = await serverStart(C, "Gamma", [[1, 0, "Gamma Disk"]]);
    return Object.entries(servers).map(([n, a]) => `${n} ${a.network}.${a.node}`).join(", ");
  });

  const at = {};
  await step("C discovers Alpha, Beta and itself (Gamma) while its server runs", async () => {
    const r = ok(await req(C, OP.discover, new Writer().u32(1500).str("AFPServer").done(), "discover"), "discover");
    const found = parseEntities(r);
    assert.deepEqual(found.map((e) => e.object), ["Alpha", "Beta", "Gamma"]);
    for (const e of found) at[e.object] = e;
    assert.equal(at.Gamma.node, servers.gamma.node, "C's own entry carries its own node");
    return found.map((e) => `${e.object}@${e.network}.${e.node}.${e.socket}`).join(", ");
  });

  const h = {};
  await step("C connects to Alpha and Beta concurrently (guest), opens a volume on each", async () => {
    const [alpha, beta] = await all([mount(C, at.Alpha, "Shared"), mount(C, at.Beta, "Beta Disk")], "concurrent mounts");
    h.alpha = alpha; h.beta = beta;
    assert.notEqual(alpha, beta);
    return `handles alpha=${alpha} beta=${beta}`;
  });

  // D sniffs C's session socket with Alpha from the traffic below.
  const sniffed = new Set();
  const sniffedSession = new Map();  // C's socket → its ASP session with Alpha
  const sniffer = {
    promiscuous: true, mac: Buffer.alloc(6),
    onFrame(f) {
      if (f.subarray(17, 22).toString("hex") !== "080007809b" || !f.subarray(6, 12).equals(C.mac) || !f.subarray(0, 6).equals(A.mac)) return;
      const ddp = f.subarray(22);
      if (ddp[12] !== 3 || ddp[10] !== at.Alpha.socket) return;
      // An ASP Command or Write (the SSS is the SLS here): note its session.
      const fn = ddp[13 + 4];
      if ((ddp[13] & 0xc0) === 0x40 && (fn === 2 || fn === 6)) sniffedSession.set(ddp[11], { sid: ddp[13 + 5], sss: ddp[10] });
      sniffed.add(ddp[11]);
    },
  };

  let aOnGamma;
  await step("Interleaved: C reads/writes/lists on Alpha and Beta while A mounts Gamma and reads/writes there", async () => {
    taps.push(sniffer);
    aOnGamma = await mount(A, at.Gamma, "Gamma Disk");
    const upload = Uint8Array.from({ length: 6000 }, (_, i) => (i * 3) & 0xff);
    const inFlight = [];
    const track = (label, promise) => { inFlight.push(label); return promise.then((r) => ({ label, r })); };
    // Every request is issued before the pump runs: all are in flight together.
    const results = await all([
      track("C read Alpha Big File", C.request(OP.clientRead, H(h.alpha).str("Big File").done())),
      track("C write Beta Up.bin", C.request(OP.clientWrite, H(h.beta).str("Up.bin").bytes(upload).done())),
      track("C list Alpha", C.request(OP.clientList, H(h.alpha).str("").done())),
      track("C read Beta Beta.txt", C.request(OP.clientRead, H(h.beta).str("Beta.txt").done())),
      track("A write Gamma From A", A.request(OP.clientWrite, H(aOnGamma).str("From A").bytes(utf8.encode("hello gamma")).done())),
      track("A read Gamma Gamma.txt", A.request(OP.clientRead, H(aOnGamma).str("Gamma.txt").done())),
      track("C read Alpha Read Me", C.request(OP.clientRead, H(h.alpha).str("Read Me").done())),
    ], "interleaved");
    taps.pop();
    for (const { label, r } of results) ok(r, label);
    const by = Object.fromEntries(results.map(({ label, r }) => [label, new Reader(r.payload)]));
    assert.deepEqual(Buffer.from(by["C read Alpha Big File"].rest()), Buffer.from(big));
    assert.deepEqual(Buffer.from(by["C read Beta Beta.txt"].rest()), Buffer.from(utf8.encode("beta\r")));
    assert.deepEqual(Buffer.from(by["A read Gamma Gamma.txt"].rest()), Buffer.from(utf8.encode("gamma\r")));
    assert.deepEqual(Buffer.from(betaDisk.find("Up.bin").data), Buffer.from(upload));
    assert.equal(text.decode(gammaDisk.find("From A").data), "hello gamma");
    return `${inFlight.length} requests in flight at once on 3 sessions (2 stations)`;
  });

  await step("Two sessions from C to Alpha and one to C's own server (loopback), reads on all at once", async () => {
    h.alpha2 = await mount(C, at.Alpha, "Shared");
    h.self = await mount(C, at.Gamma, "Gamma Disk");
    const [r1, r2, r3] = await all([
      C.request(OP.clientRead, H(h.alpha).str("Big File").done()),
      C.request(OP.clientRead, H(h.alpha2).str("Big File").done()),
      C.request(OP.clientRead, H(h.self).str("Gamma.txt").done()),
    ], "three reads");
    assert.deepEqual(Buffer.from(ok(r1, "alpha 1").rest()), Buffer.from(big));
    assert.deepEqual(Buffer.from(ok(r2, "alpha 2").rest()), Buffer.from(big));
    assert.equal(text.decode(ok(r3, "self").rest()), "gamma\r");
    const s = ok(await req(C, OP.clientSessions, new Uint8Array(), "sessions"), "sessions");
    const list = Array.from({ length: s.u16() }, () => ({ handle: s.u32(), state: s.u8(), net: s.u16(), node: s.u8(), socket: s.u8(), name: s.str() }));
    assert.deepEqual(list.map((x) => x.name), ["Alpha", "Beta", "Alpha", "Gamma"]);
    assert.ok(list.every((x) => x.state === 1));
    return list.map((x) => `${x.handle}:${x.name}`).join(", ");
  });

  // D, a fake classic Mac on net 0xFF00, answers AARP for itself. It does
  // not probe, so it takes a node number no station acquired.
  // D's MAC changes when it "restarts" below; everything reads it here.
  let macD = Buffer.from([0xb2, 0, 0, 0, 0, 0x0d]);
  const taken = new Set(Object.values(servers).map((a) => a.node));
  const netD = 0xff00, nodeD = [1, 2, 3, 4].find((n) => !taken.has(n)), socketD = 0xfd;
  const snap = (dst, proto, payload) =>
    Buffer.from([...dst, ...macD, (8 + payload.length) >> 8, (8 + payload.length) & 0xff, 0xaa, 0xaa, 0x03, ...proto, ...payload]);
  const DDP = [0x08, 0x00, 0x07, 0x80, 0x9b], AARP = [0x00, 0x00, 0x00, 0x80, 0xf3];
  const ddpFrame = (dstMac, dstNet, dstNode, dstSocket, type, payload, src = { net: netD, node: nodeD, socket: socketD }) => {
    const len = 13 + payload.length;
    return snap(dstMac, DDP, [(len >> 8) & 3, len & 0xff, 0, 0, dstNet >> 8, dstNet & 0xff, src.net >> 8, src.net & 0xff, dstNode, src.node, dstSocket, src.socket, type, ...payload]);
  };
  const deliverTo = (mac, frame) => stations.find((s) => s.mac.equals(Buffer.from(mac))).inFrames.push(frame);
  const fakeMac = {
    get mac() { return macD; }, replies: [], seen: [],
    onFrame(f) {
      const proto = f.subarray(17, 22).toString("hex");
      if (proto === "00000080f3" && ((f[28] << 8) | f[29]) === 1 && ((f[47] << 8) | f[48]) === netD && f[49] === nodeD) {
        const resp = [0x00, 0x01, 0x80, 0x9b, 6, 4, 0x00, 0x02, ...macD, 0, netD >> 8, netD & 0xff, nodeD, ...f.subarray(30, 36), ...f.subarray(36, 40)];
        deliverTo(f.subarray(6, 12), snap(f.subarray(6, 12), AARP, resp));
      }
      if (proto === "080007809b" && f.subarray(0, 6).equals(macD)) {
        this.seen.push(f);
        if (f[22 + 12] === 0x02) this.replies.push(f);
      }
    },
  };
  taps.push(fakeMac);

  await step("D's Chooser lookup =:AFPServer@* gets replies from Alpha, Beta and Gamma", async () => {
    const nbp = [0x21, 0x42, netD >> 8, netD & 0xff, nodeD, socketD, 0x00, ...pstr("="), ...pstr("AFPServer"), ...pstr("*")];
    const frame = ddpFrame([0x09, 0x00, 0x07, 0xff, 0xff, 0xff], 0, 0xff, 0x02, 0x02, nbp);
    for (const s of stations) s.inFrames.push(frame);
    await pumpUntil(new Promise((resolve) => { const t = setInterval(() => fakeMac.replies.length >= 3 && (clearInterval(t), resolve()), 5); }), "chooser", 5000);
    const names = fakeMac.replies.map((f) => {
      const nbpReply = f.subarray(22 + 13);
      assert.equal(nbpReply[0] >> 4, 3);
      assert.equal(nbpReply[1], 0x42, "same NBP id");
      assert.equal(f[22 + 10], socketD, "to the requester's socket");
      return text.decode(nbpReply.subarray(8, 8 + nbpReply[7]));
    }).sort();
    assert.deepEqual(names, ["Alpha", "Beta", "Gamma"]);
    return `unicast replies: ${names.join(", ")}`;
  });

  await step("D forges CloseSess (every session ID) to C's Alpha session socket and to Alpha: the session survives", async () => {
    assert.equal(sniffed.size, 1, `sniffed sockets ${[...sniffed]}`);
    const wss = [...sniffed][0];
    for (let id = 1; id <= 255; id++) {
      const atp = [0x40, 0x01, 0x10, id, 0x01, id, 0x00, 0x00];  // TReq, CloseSess, session id
      C.inFrames.push(ddpFrame(C.mac, servers.gamma.network, servers.gamma.node, wss, 0x03, atp));
      A.inFrames.push(ddpFrame(A.mac, servers.alpha.network, servers.alpha.node, at.Alpha.socket, 0x03, atp));
      // Claiming to come from C's own node (its server's socket), on
      // network 0 and on C's network: the node drops both from the wire.
      for (const net of [0, servers.gamma.network]) {
        C.inFrames.push(ddpFrame(C.mac, servers.gamma.network, servers.gamma.node, wss, 0x03, atp, { net, node: servers.gamma.node, socket: 250 }));
      }
    }
    await pumpUntil(new Promise((r) => setTimeout(r, 300)), "forged");
    assert.deepEqual(C.lost, [], "a forged CloseSess ended a session");
    const r = ok(await req(C, OP.clientRead, H(h.alpha).str("Read Me").done(), "read after forgery"), "read after forgery");
    assert.equal(text.decode(r.rest()), "alpha\r");
    return `1020 forged CloseSess (from D, and claiming C's own node on net 0 and its own net) to socket ${wss} and to Alpha's SLS ignored; the session still reads`;
  });

  await step("D forges ASP commands in C's Alpha session from D's MAC mid-read: no reply reaches D, C's read completes", async () => {
    const wss = [...sniffed][0];
    const session = sniffedSession.get(wss);
    assert.ok(session, `no command from C's socket ${wss} to Alpha was seen`);
    A.holdVolume = true;  // keep C's read of Big File in flight
    const read = C.request(OP.clientRead, H(h.alpha).str("Big File").done());
    await pumpUntil(new Promise((r) => setTimeout(r, 100)), "read in flight");
    fakeMac.seen.length = 0;
    const forged = { net: servers.gamma.network, node: servers.gamma.node, socket: wss };
    // FPLogout (and FPCloseVol) as ASP Commands naming C's session, every
    // sequence number 0-63, exactly-once, to both of Alpha's sockets.
    let count = 0;
    for (const sock of new Set([session.sss, at.Alpha.socket])) {
      for (let seq = 0; seq < 64; seq++) {
        for (const afp of [[0x14, 0x00], [0x02, 0x00, 0x00, 0x01]]) {
          A.inFrames.push(ddpFrame(A.mac, servers.alpha.network, servers.alpha.node, sock, 0x03,
            [0x60, 0x01, 0x7e, (seq << 1) | afp.length, 0x02, session.sid, 0x00, seq, ...afp], forged));
          count++;
        }
      }
    }
    await pumpUntil(new Promise((r) => setTimeout(r, 300)), "forged commands");
    const atp = fakeMac.seen.filter((f) => f[22 + 12] === 3);
    // Control: the same command from D's own address parses and is refused
    // with aspSessClosed (-1077) at D's MAC, so the silence above is the
    // session's hardware binding, not a dropped frame.
    A.inFrames.push(ddpFrame(A.mac, servers.alpha.network, servers.alpha.node, at.Alpha.socket, 0x03,
      [0x60, 0x01, 0x7f, 0x77, 0x02, session.sid, 0x00, 0x00, 0x14, 0x00]));
    await pumpUntil(new Promise((resolve) => { const t = setInterval(() => fakeMac.seen.some((f) => f[22 + 12] === 3) && (clearInterval(t), resolve()), 5); }), "control reply", 5000);
    const control = fakeMac.seen.find((f) => f[22 + 12] === 3);
    assert.deepEqual([...control.subarray(35 + 2, 35 + 8)], [0x7f, 0x77, 0xff, 0xff, 0xfb, 0xcb], "aspSessClosed reply to the control");
    A.holdVolume = false;
    assert.deepEqual(Buffer.from(ok(await pumpUntil(read, "read after forged commands"), "in-flight read").rest()), Buffer.from(big));
    assert.equal(atp.length, 0, `${atp.length} ATP datagrams reached D's MAC`);
    assert.deepEqual(C.lost, [], "a forged command ended a session");
    const again = ok(await req(C, OP.clientRead, H(h.alpha).str("Read Me").done(), "read after"), "read after");
    assert.equal(text.decode(again.rest()), "alpha\r");
    return `${count} forged commands (session ${session.sid}, SSS ${session.sss}) from D's MAC claiming C's address: 0 ATP datagrams to D (the same command from D's own address: -1077 at D's MAC); C's 10 KB read and a later read completed`;
  });

  // A newcomer that boots from the same disk state as a Mac already on the
  // LAN AARP-probes that Mac's node number before settling elsewhere. Here
  // C (in session with Alpha) is that Mac, and D the newcomer.
  const probeFrame = (net, node) => snap([0x09, 0x00, 0x07, 0xff, 0xff, 0xff], AARP,
    [0x00, 0x01, 0x80, 0x9b, 6, 4, 0x00, 0x03, ...macD, 0, net >> 8, net & 0xff, node, 0, 0, 0, 0, 0, 0, 0, net >> 8, net & 0xff, node]);
  await step("D probes C's node number mid-session, then settles elsewhere: Alpha's replies and C's lookups still reach C", async () => {
    A.holdVolume = true;  // keep a read from C in flight on Alpha
    const read = C.request(OP.clientRead, H(h.alpha2).str("Big File").done());
    await pumpUntil(new Promise((r) => setTimeout(r, 100)), "read in flight");
    fakeMac.seen.length = 0;
    const defended = [];
    const defense = { mac: macD, onFrame(f) {
      if (f.subarray(17, 22).toString("hex") === "00000080f3" && ((f[28] << 8) | f[29]) === 2 && f[39] === servers.gamma.node) defended.push(f);
    } };
    taps.push(defense);
    for (let i = 0; i < 10; i++) for (const s of stations) s.inFrames.push(probeFrame(servers.gamma.network, servers.gamma.node));
    await pumpUntil(new Promise((r) => setTimeout(r, 200)), "probes");
    taps.pop();
    A.holdVolume = false;
    const r = await pumpUntil(read, "read after probes");
    assert.deepEqual(Buffer.from(ok(r, "in-flight read").rest()), Buffer.from(big));
    const found = parseEntities(ok(await req(C, OP.discover, new Writer().u32(600).str("AFPServer").done(), "lookup after probes"), "lookup after probes")).map((e) => e.object);
    assert.ok(found.includes("Alpha") && found.includes("Gamma"), `C's lookup found ${found}`);
    const misdelivered = fakeMac.seen.filter((f) => f[22 + 8] === servers.gamma.node);
    assert.equal(misdelivered.length, 0, `${misdelivered.length} datagrams for C went to D's MAC`);
    assert.ok(defended.length > 0, "C did not defend its address");
    return `10 probes for ${servers.gamma.network}.${servers.gamma.node} from D: C defended (${defended.length} responses), its in-flight 10 KB read and its lookup (${found.join(", ")}) completed, 0 datagrams for C at D's MAC`;
  });

  await step("D forges frames claiming C's address (broadcast lookup, unicast GetStatus) mid-read: C's traffic stays at C", async () => {
    const forged = { net: servers.gamma.network, node: servers.gamma.node, socket: [...sniffed][0] };
    A.holdVolume = true;
    const read = C.request(OP.clientRead, H(h.alpha).str("Big File").done());
    await pumpUntil(new Promise((r) => setTimeout(r, 100)), "read in flight");
    fakeMac.seen.length = 0;
    const lookup = [0x21, 0x61, forged.net >> 8, forged.net & 0xff, forged.node, forged.socket, 0x00, ...pstr("="), ...pstr("AFPServer"), ...pstr("*")];
    for (const s of stations) s.inFrames.push(ddpFrame([0x09, 0x00, 0x07, 0xff, 0xff, 0xff], 0, 0xff, 0x02, 0x02, lookup, forged));
    A.inFrames.push(ddpFrame(A.mac, servers.alpha.network, servers.alpha.node, at.Alpha.socket, 0x03, [0x40, 0x01, 0x22, 0x22, 0x03, 0, 0, 0], forged));
    await pumpUntil(new Promise((r) => setTimeout(r, 200)), "forged");
    A.holdVolume = false;
    assert.deepEqual(Buffer.from(ok(await pumpUntil(read, "read after forgery"), "in-flight read").rest()), Buffer.from(big));
    const forC = fakeMac.seen.filter((f) => f[22 + 8] === servers.gamma.node);
    // Replies to D's own frames go to D's MAC (the frame they answer): the
    // LkUp-Replies and the GetStatus reply (tid 0x2222). Nothing else.
    const direct = forC.filter((f) => f[22 + 12] === 0x02 || (f[22 + 12] === 0x03 && f[37] === 0x22 && f[38] === 0x22));
    assert.equal(forC.length - direct.length, 0, `${forC.length - direct.length} other datagrams for C reached D's MAC`);
    const more = ok(await req(C, OP.clientRead, H(h.alpha).str("Read Me").done(), "read after"), "read after");
    assert.equal(text.decode(more.rest()), "alpha\r");
    return `C's in-flight read and a later read completed; at D's MAC only ${direct.length} replies to D's own forged lookup and GetStatus (direct replies)`;
  });

  await step("D restarts with a new MAC on the same node: Alpha's replies reach the new MAC", async () => {
    const lookupFrom = (id) => ddpFrame([0x09, 0x00, 0x07, 0xff, 0xff, 0xff], 0, 0xff, 0x02, 0x02,
      [0x21, id, netD >> 8, netD & 0xff, nodeD, socketD, 0x00, ...pstr("Alpha"), ...pstr("AFPServer"), ...pstr("*")]);
    fakeMac.replies.length = 0;
    A.inFrames.push(lookupFrom(0x51));
    await pumpUntil(new Promise((resolve) => { const t = setInterval(() => fakeMac.replies.length && (clearInterval(t), resolve()), 5); }), "lookup 1", 5000);
    const oldMac = Buffer.from(macD);
    macD = Buffer.from([0xb2, 0, 0, 0, 0, 0x2d]);  // new hardware, same node
    for (let i = 0; i < 10; i++) A.inFrames.push(probeFrame(netD, nodeD));
    fakeMac.replies.length = 0;
    A.inFrames.push(lookupFrom(0x52));
    await pumpUntil(new Promise((resolve) => { const t = setInterval(() => fakeMac.replies.length && (clearInterval(t), resolve()), 5); }), "lookup 2", 5000);
    assert.ok(fakeMac.replies[0].subarray(0, 6).equals(macD), "reply went to the old MAC");
    return `Alpha's LkUp-Reply went to ${oldMac.toString("hex")}, then after the restart to ${macD.toString("hex")}`;
  });

  await step("C disconnects one Alpha session: Beta, the other Alpha session and C's server are unaffected", async () => {
    ok(await req(C, OP.clientDisconnect, H(h.alpha).done(), "disconnect alpha"), "disconnect alpha");
    const [b, a2, g] = await all([
      C.request(OP.clientRead, H(h.beta).str("Beta.txt").done()),
      C.request(OP.clientRead, H(h.alpha2).str("Read Me").done()),
      A.request(OP.clientRead, H(aOnGamma).str("Gamma.txt").done()),
    ], "after disconnect");
    ok(b, "beta"); ok(a2, "alpha 2"); ok(g, "A on Gamma");
    const stale = await req(C, OP.clientRead, H(h.alpha).str("Read Me").done(), "stale");
    assert.equal(stale.status, STATUS.noSession);
    assert.deepEqual(C.lost, []);
    return `released handle ${h.alpha} → status ${stale.status}`;
  });

  await step("B stops its server mid-request: the command in progress is answered first, then C's Beta handle alone gets sessionLost", async () => {
    B.holdVolume = true;  // B's disk stalls: C's read waits on the server
    const pending = C.request(OP.clientRead, H(h.beta).str("Beta.txt").done());
    await pumpUntil(new Promise((r) => setTimeout(r, 200)), "read pending");
    assert.ok(B.volumeCalls.length > 0, "the read never reached B's disk");
    // The stop lets the AFP command in progress finish and reply before
    // CloseSess (a workstation drops every pending reply when CloseSess
    // arrives), so it waits for the held volume call: neither the stop nor
    // C's read completes, and C's session is not lost, until the host answers.
    let stopped = false, readDone = false;
    const stopping = B.request(OP.serverStop).then((r) => { stopped = true; return r; });
    pending.then(() => { readDone = true; });
    await pumpUntil(new Promise((r) => setTimeout(r, 300)), "stop waits for the held call");
    assert.equal(stopped, false, "serverStop completed with a volume call unanswered");
    assert.equal(readDone, false, "the read ended before its command was answered");
    assert.equal(C.lost.length, 0, "CloseSess went out before the command in progress was answered");
    B.holdVolume = false;
    const stop = await pumpUntil(stopping, "serverStop after the held call is answered");
    const read = await pumpUntil(pending, "the read ends");
    B.volumeCalls.length = 0;
    ok(stop, "serverStop");
    // clientRead is several AFP commands: the one in progress was answered;
    // the next one arrived after the stop began (ServerGoingDown), unless
    // the session's CloseSess came first (sessionLost).
    assert.ok([AFP.serverGoingDown, STATUS.sessionLost].includes(read.status), `pending read status ${read.status}`);
    await pumpUntil(new Promise((r) => setTimeout(r, 100)), "settle");
    assert.equal(C.lost.length, 1);
    assert.equal(C.lost[0].handle, h.beta);
    assert.equal(C.lost[0].reason, 1, "closed by server");
    assert.equal(C.lost[0].status, STATUS.sessionLost);
    const again = await req(C, OP.clientList, H(h.beta).str("").done(), "lost handle");
    assert.equal(again.status, STATUS.sessionLost);
    const fine = await all([
      C.request(OP.clientRead, H(h.alpha2).str("Read Me").done()),
      C.request(OP.clientRead, H(h.self).str("Gamma.txt").done()),
      A.request(OP.clientRead, H(aOnGamma).str("Gamma.txt").done()),
    ], "others after loss");
    fine.forEach((r, i) => ok(r, `other session ${i}`));
    return `event: handle ${C.lost[0].handle} reason ${C.lost[0].reason}; pending read ${read.status} (its command in progress answered before CloseSess); other sessions fine`;
  });

  await step("Repeated discovery while sessions are busy", async () => {
    const results = await all([
      C.request(OP.discover, new Writer().u32(800).str("AFPServer").done()),
      C.request(OP.clientRead, H(h.alpha2).str("Big File").done()),
      A.request(OP.discover, new Writer().u32(800).str("AFPServer").done()),
    ], "discover + read");
    const fromC = parseEntities(ok(results[0], "C discover")).map((e) => e.object);
    assert.deepEqual(Buffer.from(ok(results[1], "read").rest()), Buffer.from(big));
    const fromA = parseEntities(ok(results[2], "A discover")).map((e) => e.object);
    const second = parseEntities(ok(await req(C, OP.discover, new Writer().u32(600).str("AFPServer").done(), "again"), "again")).map((e) => e.object);
    assert.deepEqual(fromC, ["Alpha", "Gamma"]);
    assert.deepEqual(fromA, ["Alpha", "Gamma"]);
    assert.deepEqual(second, ["Alpha", "Gamma"]);
    return `C: ${fromC.join(", ")}; A: ${fromA.join(", ")}; again: ${second.join(", ")}`;
  });

  await step("Stale and malformed handles return defined statuses", async () => {
    ok(await req(C, OP.clientDisconnect, H(h.beta).done(), "release lost"), "release lost");
    const codes = [];
    for (const [op, payload] of [
      [OP.clientRead, H(h.beta).str("x").done()],
      [OP.clientList, H(0x7fffffff).str("").done()],
      [OP.clientDisconnect, H(h.beta).done()],
      [OP.clientLoginGuest, new Uint8Array([1, 2])],
    ]) codes.push((await req(C, op, payload, "stale")).status);
    assert.deepEqual(codes, [STATUS.noSession, STATUS.noSession, STATUS.noSession, STATUS.malformed]);
    return `statuses ${codes.join(", ")}`;
  });

  await step("C idle with its server and two idle sessions: at_poll is sleepable", async () => {
    // Settle past cancelled deadline timers (a frame wait's 1 s, a
    // WriteContinue retry's 2 s), which stay queued as no-op jobs.
    await pumpUntil(new Promise((r) => setTimeout(r, 2500)), "settle");
    const before = C.zeroPolls;
    const polls = [];
    for (let i = 0; i < 5; i++) { C.turn(); polls.push(C.wait); await new Promise((r) => setTimeout(r, 20)); }
    assert.equal(C.zeroPolls, before, "at_poll returned 0 while idle");
    assert.ok(polls.every((w) => w === -1 || w > 1000), `C at_poll() = ${polls}`);
    return `C at_poll() = ${polls.join(", ")} ms`;
  });

  await step("C reopens (closing server and sessions); its old server is gone from the LAN", async () => {
    C.reopen();
    const r = ok(await req(A, OP.discover, new Writer().u32(800).str("AFPServer").done(), "after reopen"), "after reopen");
    const names = parseEntities(r).map((e) => e.object);
    assert.deepEqual(names, ["Alpha"]);
    const lost = await req(A, OP.clientRead, H(aOnGamma).str("Gamma.txt").done(), "read from gone Gamma");
    assert.notEqual(lost.status, 0, "a read from a closed station succeeded");
    return `A sees ${names.join(", ")}; A's read from the vanished Gamma: status ${lost.status}`;
  });

  for (const s of stations) say(`poll: ${s.pollStats()}`);
  say(`frames: ${stations.map((s) => `${s.name} in ${s.framesIn} out ${s.framesOut}`).join(", ")}`);
} catch {
  failed = true;
}
say(`RESULT ${steps.filter(([, s]) => s === "PASS").length}/${steps.length} steps passed${failed ? " (stopped at the first failure)" : ""}`);
process.exit(failed ? 1 : 0);
