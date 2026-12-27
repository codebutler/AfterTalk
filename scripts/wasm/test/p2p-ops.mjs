// Two AfterTalkEmbed.wasm stations on completely isolated Ethernet LANs
// (LAN-A and LAN-B), both occupying the colliding AppleTalk startup network
// range 65280..65534 (0xFF00..0xFFFE), bridged solely through an AfterTalk
// forward-secret encrypted P2P tunnel with RFC 1504-style Network Number
// Remapping into 40000..64999.
//
// Wire-format parity with Sources/AppleTalkP2P/:
// - Pairwise topic: SHA-256("aftertalk.pair.v1:<lo>:<hi>") (scripts/wasm/web/p2p-client.js)
// - Ephemeral X25519 ECDH punch handshake: [0xAF, 0x50, pub32, tag16] (PeerTransport.swift)
// - Directional HKDF-SHA256 keys ("lo->hi" / "hi->lo") + AES-256-GCM framing:
//   [0xAF, 0x54, seq(8B BE), ciphertext([ch(1B), subSeq(4B BE), payload]), tag(16B)]
// - 64-bit sliding anti-replay window (ReplayWindow in PeerTransport.swift)
// - Bidirectional NetworkNumberRemapper rewriting DDP headers, DDP checksums,
//   and NBP tuples into 40000..64999 (NetworkNumberRemapper.swift)
// - Passive RTMP Data router learning + NBP BrRq -> LkUp -> LkUp-Reply +
//   full ASP/AFP file transfer across the two isolated WASM stations.
//
//   node scripts/wasm/test/p2p-ops.mjs AfterTalkEmbed.wasm

import assert from "node:assert/strict";
import crypto from "node:crypto";
import {
  OP, AFP, utf8, text, Writer, Reader, MemoryVolume, VolumeHost, Station,
  step, steps, ok, say, wasiCalls,
} from "./harness.mjs";

// ── Constants matching AppleTalk & Sources/AppleTalkP2P ───────────────
const AT_BCAST_MAC = Buffer.from([0x09, 0x00, 0x07, 0xff, 0xff, 0xff]);
const SNAP_DDP = Buffer.from([0xaa, 0xaa, 0x03, 0x08, 0x00, 0x07, 0x80, 0x9b]);
const SNAP_AARP = Buffer.from([0xaa, 0xaa, 0x03, 0x00, 0x00, 0x00, 0x80, 0xf3]);

const STARTUP_RANGE = { start: 0xff00, end: 0xfffe }; // 65280..65534 (width 254)
const ALIAS_POOL_START = 40000;
const ALIAS_POOL_END = 64999;

const MAGIC_PUNCH = Buffer.from([0xaf, 0x50]);
const MAGIC_DATA = Buffer.from([0xaf, 0x54]);
const CH_DDP = 0x01;
const CH_CTRL = 0x02;
const CH_CTRL_ACK = 0x03;

const X25519_SPKI_PREFIX = Buffer.from("302a300506032b656e032100", "hex");

// ── ReplayWindow (64-bit sliding window, PeerTransport.swift) ───────────
class ReplayWindow {
  constructor() {
    this.highestSeq = 0n;
    this.bitmap = 0n;
  }
  checkAndAccept(seq) {
    if (seq <= 0n) return false;
    if (seq > this.highestSeq) {
      const shift = seq - this.highestSeq;
      this.bitmap = shift >= 64n ? 1n : ((this.bitmap << shift) & 0xffffffffffffffffn) | 1n;
      this.highestSeq = seq;
      return true;
    }
    const delta = this.highestSeq - seq;
    if (delta >= 64n) return false;
    const mask = 1n << delta;
    if ((this.bitmap & mask) !== 0n) return false;
    this.bitmap |= mask;
    return true;
  }
}

// ── P2PWireFrame crypto (PeerTransport.swift) ───────────────────────────
function sha256(buf) {
  return crypto.createHash("sha256").update(buf).digest();
}
function pairwiseTopic(peerA, peerB) {
  const [lo, hi] = [peerA.toLowerCase(), peerB.toLowerCase()].sort();
  return sha256(`aftertalk.pair.v1:${lo}:${hi}`).toString("hex");
}
function fingerprint(peerID) {
  const h = sha256(peerID).toString("hex");
  return `${h.slice(0, 4).toUpperCase()}-${h.slice(4, 8).toUpperCase()}`;
}
function generateX25519() {
  const { publicKey, privateKey } = crypto.generateKeyPairSync("x25519");
  const spki = publicKey.export({ type: "spki", format: "der" });
  const rawPub32 = Buffer.from(spki.subarray(spki.length - 32));
  assert.equal(rawPub32.length, 32);
  return { privateKey, rawPub32 };
}
function buildPunch(ephemeralPub32, sessionTag16) {
  return Buffer.concat([MAGIC_PUNCH, ephemeralPub32.subarray(0, 32), sessionTag16.subarray(0, 16)]);
}
function parsePunch(buf) {
  if (buf.length < 50 || buf[0] !== MAGIC_PUNCH[0] || buf[1] !== MAGIC_PUNCH[1]) return null;
  return { ephemeralPub: buf.subarray(2, 34), sessionTag: buf.subarray(34, 50) };
}
function deriveSessionKeys(myPrivate, peerRawPub32, localPeerID, remotePeerID, sessionNonce) {
  const peerKey = crypto.createPublicKey({
    key: Buffer.concat([X25519_SPKI_PREFIX, peerRawPub32]),
    format: "der",
    type: "spki",
  });
  const sharedSecret = crypto.diffieHellman({ privateKey: myPrivate, publicKey: peerKey });
  const a = localPeerID.toLowerCase(), b = remotePeerID.toLowerCase();
  const [lo, hi] = a <= b ? [a, b] : [b, a];
  const salt = Buffer.from(`aftertalk.datachannel.v1:${lo}:${hi}:${sessionNonce}`, "utf8");
  const loToHi = Buffer.from(crypto.hkdfSync("sha256", sharedSecret, salt, Buffer.from("lo->hi", "utf8"), 32));
  const hiToLo = Buffer.from(crypto.hkdfSync("sha256", sharedSecret, salt, Buffer.from("hi->lo", "utf8"), 32));
  return a <= b ? { txKey: loToHi, rxKey: hiToLo } : { txKey: hiToLo, rxKey: loToHi };
}
function sealPacket(channel, subSeq, payload, seq, key) {
  const nonce = Buffer.alloc(12, 0);
  nonce.writeBigUInt64BE(seq, 4);
  const inner = Buffer.alloc(5 + payload.length);
  inner[0] = channel;
  inner.writeUInt32BE(subSeq >>> 0, 1);
  Buffer.from(payload).copy(inner, 5);
  const cipher = crypto.createCipheriv("aes-256-gcm", key, nonce);
  const ciphertext = Buffer.concat([cipher.update(inner), cipher.final()]);
  const tag = cipher.getAuthTag();
  const seqBuf = Buffer.alloc(8);
  seqBuf.writeBigUInt64BE(seq, 0);
  return Buffer.concat([MAGIC_DATA, seqBuf, ciphertext, tag]);
}
function openPacket(buf, key) {
  if (buf.length < 2 + 8 + 5 + 16 || buf[0] !== MAGIC_DATA[0] || buf[1] !== MAGIC_DATA[1]) {
    throw new Error("invalid P2P data frame header");
  }
  const seq = buf.readBigUInt64BE(2);
  const nonce = Buffer.alloc(12, 0);
  buf.copy(nonce, 4, 2, 10);
  const ciphertext = buf.subarray(10, buf.length - 16);
  const tag = buf.subarray(buf.length - 16);
  const decipher = crypto.createDecipheriv("aes-256-gcm", key, nonce);
  decipher.setAuthTag(tag);
  const inner = Buffer.concat([decipher.update(ciphertext), decipher.final()]);
  if (inner.length < 5) throw new Error("truncated inner P2P payload");
  return {
    seq,
    channel: inner[0],
    subSeq: inner.readUInt32BE(1),
    payload: inner.subarray(5),
  };
}

// ── DDP / EtherTalk / AARP / RTMP helpers ───────────────────────────────
function computeDDPChecksum(longDdp) {
  let sum = 0;
  for (let i = 4; i < longDdp.length; i++) {
    sum = (sum + longDdp[i]) & 0xffff;
    sum = ((sum << 1) | (sum >>> 15)) & 0xffff;
  }
  return sum === 0 ? 0xffff : sum;
}
function parseDDP(buf) {
  if (buf.length < 13) return null;
  const word0 = buf.readUInt16BE(0);
  const hopCount = (word0 >> 10) & 0x0f;
  const length = word0 & 0x03ff;
  if (length < 13 || length > buf.length) return null;
  return {
    hopCount,
    length,
    checksum: buf.readUInt16BE(2),
    dstNet: buf.readUInt16BE(4),
    srcNet: buf.readUInt16BE(6),
    dstNode: buf[8],
    srcNode: buf[9],
    dstSocket: buf[10],
    srcSocket: buf[11],
    protocolType: buf[12],
    payload: Buffer.from(buf.subarray(13, length)),
  };
}
function buildDDP(d) {
  const length = 13 + d.payload.length;
  const out = Buffer.alloc(length);
  out.writeUInt16BE(((d.hopCount & 0x0f) << 10) | (length & 0x03ff), 0);
  out.writeUInt16BE(0, 2);
  out.writeUInt16BE(d.dstNet & 0xffff, 4);
  out.writeUInt16BE(d.srcNet & 0xffff, 6);
  out[8] = d.dstNode & 0xff;
  out[9] = d.srcNode & 0xff;
  out[10] = d.dstSocket & 0xff;
  out[11] = d.srcSocket & 0xff;
  out[12] = d.protocolType & 0xff;
  d.payload.copy(out, 13);
  if (d.checksum !== 0) out.writeUInt16BE(computeDDPChecksum(out), 2);
  return out;
}
function buildSnapFrame(dstMac, srcMac, snap, payload) {
  const ethLen = 8 + payload.length;
  const header = Buffer.alloc(14);
  dstMac.copy(header, 0, 0, 6);
  srcMac.copy(header, 6, 0, 6);
  header.writeUInt16BE(ethLen, 12);
  return Buffer.concat([header, snap, payload]);
}
function parseSnapFrame(frame) {
  if (frame.length < 22) return null;
  const dstMac = frame.subarray(0, 6);
  const srcMac = frame.subarray(6, 12);
  const ethLen = frame.readUInt16BE(12);
  if (ethLen < 8 || 14 + ethLen > frame.length) return null;
  const snap = frame.subarray(14, 22);
  const payload = frame.subarray(22, 14 + ethLen);
  if (snap.equals(SNAP_DDP)) return { kind: "ddp", dstMac, srcMac, payload };
  if (snap.equals(SNAP_AARP)) return { kind: "aarp", dstMac, srcMac, payload };
  return null;
}
function buildAARPResponse(srcMac, srcProto, dstMac, dstProto) {
  const p = Buffer.alloc(28);
  p.writeUInt16BE(0x0001, 0); // Ethernet
  p.writeUInt16BE(0x809b, 2); // AppleTalk
  p[4] = 6; p[5] = 4;
  p.writeUInt16BE(2, 6); // Response
  srcMac.copy(p, 8);
  Buffer.from(srcProto).copy(p, 14);
  dstMac.copy(p, 18);
  Buffer.from(dstProto).copy(p, 24);
  return p;
}
function buildRTMPData(routerNet, routerNode, rangeStart, rangeEnd) {
  // Extended RTMP Data header (10 bytes, Inside AppleTalk Ch. 5 p. 5-15)
  const p = Buffer.alloc(10);
  p.writeUInt16BE(routerNet, 0);
  p[2] = 0x08; // 8-bit node ID
  p[3] = routerNode;
  p.writeUInt16BE(rangeStart, 4);
  p[6] = 0x80; // extended range flag | distance 0
  p.writeUInt16BE(rangeEnd, 7);
  p[9] = 0x82; // RTMP version
  return p;
}

// ── RFC 1504-style NetworkNumberRemapper (NetworkNumberRemapper.swift) ──
function rangeContains(r, net) { return net >= r.start && net <= r.end; }
function rangesOverlap(a, b) { return a.start <= b.end && b.start <= a.end; }

class NetworkNumberRemapper {
  constructor() {
    this.aliases = [];
  }
  updateMappings(remoteRanges, occupiedRanges) {
    const claimed = [...occupiedRanges];
    const next = [];
    for (const remote of remoteRanges) {
      const existing = this.aliases.find((a) => a.remoteRange.start === remote.start && a.remoteRange.end === remote.end);
      if (existing && !claimed.some((c) => rangesOverlap(existing.localAliasRange, c))) {
        next.push(existing);
        claimed.push(existing.localAliasRange);
        continue;
      }
      if (!claimed.some((c) => rangesOverlap(remote, c))) {
        next.push({ remoteRange: remote, localAliasRange: remote, isIdentity: true });
        claimed.push(remote);
        continue;
      }
      const width = remote.end - remote.start;
      let start = ALIAS_POOL_START;
      let allocated = null;
      while (start + width <= ALIAS_POOL_END) {
        const cand = { start, end: start + width };
        const blocker = claimed.find((c) => rangesOverlap(cand, c));
        if (!blocker) { allocated = cand; break; }
        if (blocker.end >= ALIAS_POOL_END) break;
        start = Math.max(start + 1, blocker.end + 1);
      }
      const alias = allocated ?? remote;
      next.push({
        remoteRange: remote,
        localAliasRange: alias,
        isIdentity: alias.start === remote.start && alias.end === remote.end,
      });
      claimed.push(alias);
    }
    this.aliases = next;
    return next;
  }
  mapToLocal(net) {
    for (const a of this.aliases) {
      if (!a.isIdentity && rangeContains(a.remoteRange, net)) {
        return a.localAliasRange.start + (net - a.remoteRange.start);
      }
    }
    return null;
  }
  mapToRemote(net) {
    for (const a of this.aliases) {
      if (!a.isIdentity && rangeContains(a.localAliasRange, net)) {
        return a.remoteRange.start + (net - a.localAliasRange.start);
      }
    }
    return null;
  }
  rewriteNBPTuples(payload, mapFn) {
    if (payload.length < 2) return null;
    const tupleCount = payload[0] & 0x0f;
    if (tupleCount === 0) return null;
    const out = Buffer.from(payload);
    let offset = 2, modified = false;
    for (let t = 0; t < tupleCount; t++) {
      if (offset + 5 > out.length) break;
      const net = out.readUInt16BE(offset);
      const mapped = mapFn(net);
      if (mapped !== null) {
        out.writeUInt16BE(mapped, offset);
        modified = true;
      }
      offset += 5;
      for (let f = 0; f < 3; f++) {
        if (offset >= out.length) break;
        offset += 1 + out[offset];
      }
    }
    return modified ? out : null;
  }
  // Bidirectional RFC 1504 NAT-style rewriting across colliding ranges:
  // - Ingress (Remote → Local): `srcNet` and inbound NBP tuples belong to the
  //   remote peer's address space (map remoteRange → localAliasRange), while
  //   `dstNet` already names our local LAN and must stay untouched.
  // - Egress (Local → Remote): `dstNet` names the remote peer's local alias
  //   (map localAliasRange → remoteRange), while `srcNet` names our local LAN
  //   and will be remapped by the remote peer's ingress remapper.
  rewriteIngress(ddp) {
    const active = this.aliases.filter((a) => !a.isIdentity);
    if (active.length === 0) return ddp;
    let changed = false;
    let srcNet = ddp.srcNet, payload = ddp.payload;
    const mSrc = this.mapToLocal(srcNet);
    if (mSrc !== null) { srcNet = mSrc; changed = true; }
    if (ddp.protocolType === 2) {
      const nbp = this.rewriteNBPTuples(payload, (n) => this.mapToLocal(n));
      if (nbp) { payload = nbp; changed = true; }
    }
    return changed ? { ...ddp, srcNet, payload } : ddp;
  }
  rewriteEgress(ddp) {
    const active = this.aliases.filter((a) => !a.isIdentity);
    if (active.length === 0) return ddp;
    let changed = false;
    let dstNet = ddp.dstNet, payload = ddp.payload;
    const mDst = this.mapToRemote(dstNet);
    if (mDst !== null) { dstNet = mDst; changed = true; }
    if (ddp.protocolType === 2) {
      const nbp = this.rewriteNBPTuples(payload, (n) => this.mapToRemote(n));
      if (nbp) { payload = nbp; changed = true; }
    }
    return changed ? { ...ddp, dstNet, payload } : ddp;
  }
}

// ── Encrypted P2P Gateway bridging one isolated LAN to its remote peer ──
class P2PGateway {
  constructor({ name, peerID, displayName, zoneName, routerMac, routerNet, routerNode, localRange, localStation }) {
    this.name = name;
    this.peerID = peerID;
    this.displayName = displayName;
    this.zoneName = zoneName;
    this.routerMac = Buffer.from(routerMac);
    this.routerNet = routerNet;
    this.routerNode = routerNode;
    this.routerProto = [0, routerNet >> 8, routerNet & 0xff, routerNode];
    this.localRange = localRange;
    this.localStation = localStation;
    this.ephemeral = generateX25519();
    this.remapper = new NetworkNumberRemapper();
    this.replayWindow = new ReplayWindow();
    this.txKey = null;
    this.rxKey = null;
    this.txSeq = 0n;
    this.ctrlSubSeq = 0;
    this.connected = false;
    this.remotePeer = null;
    this.peerWireSink = null; // (encryptedWireBytes) => void
    this.stationMacTable = new Map(); // "net.node" -> Buffer(6)
    this.receivedCtrl = [];
    this.acksReceived = 0;
    this.ddpTxEncrypted = 0;
    this.ddpRxEncrypted = 0;
    this.remappedIngressCount = 0;
    this.remappedEgressCount = 0;
    this.goodbyeReceived = false;
  }

  announceRouter() {
    const rtmp = buildRTMPData(this.routerNet, this.routerNode, this.localRange.start, this.localRange.end);
    const ddp = buildDDP({
      hopCount: 0, checksum: 0,
      dstNet: 0, dstNode: 0xff, dstSocket: 1,
      srcNet: this.routerNet, srcNode: this.routerNode, srcSocket: 1,
      protocolType: 1, payload: rtmp,
    });
    this.localStation.inFrames.push(buildSnapFrame(AT_BCAST_MAC, this.routerMac, SNAP_DDP, ddp));
  }

  sendPunch(sessionNonce) {
    const tag16 = sha256(`punch:${sessionNonce}`).subarray(0, 16);
    const punch = buildPunch(this.ephemeral.rawPub32, tag16);
    this.peerWireSink(punch);
    return punch;
  }

  receivePunch(punchBuf, remotePeerID, sessionNonce) {
    const parsed = parsePunch(punchBuf);
    assert.ok(parsed, `${this.name}: malformed punch frame`);
    const expectedTag = sha256(`punch:${sessionNonce}`).subarray(0, 16);
    assert.deepEqual(parsed.sessionTag, expectedTag, `${this.name}: session tag mismatch`);
    const keys = deriveSessionKeys(this.ephemeral.privateKey, parsed.ephemeralPub, this.peerID, remotePeerID, sessionNonce);
    this.txKey = keys.txKey;
    this.rxKey = keys.rxKey;
    this.connected = true;
  }

  sendEncrypted(channel, subSeq, payload) {
    assert.ok(this.connected && this.txKey, `${this.name}: tunnel not connected`);
    this.txSeq += 1n;
    const wire = sealPacket(channel, subSeq, payload, this.txSeq, this.txKey);
    if (channel === CH_DDP) this.ddpTxEncrypted++;
    this.peerWireSink(wire);
    return wire;
  }

  sendControl(obj) {
    this.ctrlSubSeq += 1;
    const payload = Buffer.from(JSON.stringify(obj), "utf8");
    return this.sendEncrypted(CH_CTRL, this.ctrlSubSeq, payload);
  }

  receiveEncrypted(wireBuf) {
    if (!this.connected || !this.rxKey) return false;
    const pkt = openPacket(wireBuf, this.rxKey);
    if (!this.replayWindow.checkAndAccept(pkt.seq)) {
      throw new Error("replay rejected");
    }
    if (pkt.channel === CH_CTRL) {
      const msg = JSON.parse(pkt.payload.toString("utf8"));
      this.receivedCtrl.push(msg);
      this.sendEncrypted(CH_CTRL_ACK, pkt.subSeq, Buffer.alloc(0));
      if (msg.type === "routesSync") {
        const remoteRanges = msg.routes.map((r) => ({ start: r.networkStart, end: r.networkEnd }));
        this.remapper.updateMappings(remoteRanges, [this.localRange]);
      } else if (msg.type === "goodbye") {
        this.goodbyeReceived = true;
        this.connected = false;
      }
      return true;
    }
    if (pkt.channel === CH_CTRL_ACK) {
      this.acksReceived++;
      return true;
    }
    if (pkt.channel === CH_DDP) {
      this.ddpRxEncrypted++;
      const parsed = parseDDP(pkt.payload);
      if (!parsed) return false;
      const remapped = this.remapper.rewriteIngress(parsed);
      if (remapped !== parsed) this.remappedIngressCount++;
      const nextHop = { ...remapped, hopCount: Math.min(15, remapped.hopCount + 1) };
      const dstMac = nextHop.dstNode === 0xff
        ? AT_BCAST_MAC
        : (this.stationMacTable.get(`${nextHop.dstNet}.${nextHop.dstNode}`) ?? this.localStation.mac);
      this.localStation.inFrames.push(buildSnapFrame(dstMac, this.routerMac, SNAP_DDP, buildDDP(nextHop)));
      return true;
    }
    return false;
  }

  // Handle one Ethernet frame emitted by this gateway's local WASM station.
  handleLocalFrame(frame) {
    const parsed = parseSnapFrame(frame);
    if (!parsed) return;
    if (parsed.kind === "aarp") {
      if (parsed.payload.length < 28) return;
      const fn = parsed.payload.readUInt16BE(6);
      const srcProto = parsed.payload.subarray(14, 18);
      const dstProto = parsed.payload.subarray(24, 28);
      const srcNet = (srcProto[1] << 8) | srcProto[2], srcNode = srcProto[3];
      if (srcNet !== 0 && srcNode !== 0) {
        this.stationMacTable.set(`${srcNet}.${srcNode}`, Buffer.from(parsed.srcMac));
      }
      // Answer AARP Request (1) targeting this gateway's router address (65280.254).
      if (fn === 1 && dstProto[1] === this.routerProto[1] && dstProto[2] === this.routerProto[2] && dstProto[3] === this.routerProto[3]) {
        const resp = buildAARPResponse(this.routerMac, this.routerProto, parsed.srcMac, srcProto);
        this.localStation.inFrames.push(buildSnapFrame(parsed.srcMac, this.routerMac, SNAP_AARP, resp));
      }
      return;
    }

    // DDP frame from local station
    const ddp = parseDDP(parsed.payload);
    if (!ddp) return;
    this.stationMacTable.set(`${ddp.srcNet}.${ddp.srcNode}`, Buffer.from(parsed.srcMac));
    if (!this.connected) return;

    // 1. NBP BrRq (func=1) sent to this router's NIS -> convert to LkUp (func=2)
    //    and forward across the encrypted P2P tunnel to the remote LAN.
    if (
      ddp.protocolType === 2 &&
      ddp.dstNet === this.routerNet &&
      ddp.dstNode === this.routerNode &&
      ddp.dstSocket === 2 &&
      ddp.payload.length >= 2 &&
      (ddp.payload[0] >> 4) === 1
    ) {
      const lkupPayload = Buffer.from(ddp.payload);
      lkupPayload[0] = (2 << 4) | (lkupPayload[0] & 0x0f); // BrRq (1) -> LkUp (2)
      const fwd = {
        ...ddp,
        dstNet: 0,
        dstNode: 0xff,
        dstSocket: 2,
        payload: lkupPayload,
      };
      this.sendEncrypted(CH_DDP, 0, buildDDP(fwd));
      return;
    }

    // 2. Unicast DDP addressed to a remapped remote network (in 40000..64999)
    //    and sent to our router MAC -> rewrite egress back to remote's real range
    //    and send encrypted over the P2P tunnel!
    const isForRouter = parsed.dstMac.equals(this.routerMac);
    if (isForRouter && this.remapper.mapToRemote(ddp.dstNet) !== null) {
      const rewritten = this.remapper.rewriteEgress(ddp);
      if (rewritten !== ddp) this.remappedEgressCount++;
      this.sendEncrypted(CH_DDP, 0, buildDDP(rewritten));
    }
  }
}

// ── Isolated two-LAN setup (ZERO shared Ethernet switch!) ───────────────
const readMe = utf8.encode("Hello over encrypted P2P WebAssembly AppleTalk!\r");
const big = Uint8Array.from({ length: 10_000 }, (_, i) => (i * 11 + 3) & 0xff);
const upload = Uint8Array.from({ length: 7_000 }, (_, i) => (i * 17 + 9) & 0xff);

const bobShared = new MemoryVolume(1, "P2P Shared", {
  "Read Me": readMe,
  "Big File": big,
  "Folder/Inside": utf8.encode("nested across P2P"),
});
const bobLocked = new MemoryVolume(2, "Locked", { "Notes": utf8.encode("read-only over P2P") });

// Two real AfterTalkEmbed.wasm instances on separate isolated LANs.
const Alice = new Station("Alice", [0x02, 0xaa, 0x00, 0x00, 0x00, 0x01], null);
const Bob = new Station("Bob", [0x02, 0xbb, 0x00, 0x00, 0x00, 0x02], new VolumeHost(bobShared, bobLocked));
const isolatedStations = [Alice, Bob];

const alicePeerID = crypto.randomBytes(32).toString("hex");
const bobPeerID = crypto.randomBytes(32).toString("hex");
const sessionNonce = crypto.randomBytes(16).toString("hex");

const gwA = new P2PGateway({
  name: "gwA",
  peerID: alicePeerID,
  displayName: "Alice Web",
  zoneName: "AliceZone",
  routerMac: [0x02, 0x50, 0x32, 0x50, 0x00, 0x0a],
  routerNet: 0xff00,
  routerNode: 0xfe,
  localRange: STARTUP_RANGE,
  localStation: Alice,
});
const gwB = new P2PGateway({
  name: "gwB",
  peerID: bobPeerID,
  displayName: "Bob Web",
  zoneName: "BobZone",
  routerMac: [0x02, 0x50, 0x32, 0x50, 0x00, 0x0b],
  routerNet: 0xff00,
  routerNode: 0xfe,
  localRange: STARTUP_RANGE,
  localStation: Bob,
});

// Wire queues between gwA and gwB carry ONLY P2P wire packets (punch / AES-GCM).
const wireAtoB = [];
const wireBtoA = [];
let wirePacketsAtoB = 0;
let wirePacketsBtoA = 0;
gwA.peerWireSink = (pkt) => { wirePacketsAtoB++; wireAtoB.push(pkt); };
gwB.peerWireSink = (pkt) => { wirePacketsBtoA++; wireBtoA.push(pkt); };

function routeIsolated() {
  let moved = 0;
  for (const frame of Alice.outFrames.splice(0)) {
    moved++;
    gwA.handleLocalFrame(frame);
  }
  for (const frame of Bob.outFrames.splice(0)) {
    moved++;
    gwB.handleLocalFrame(frame);
  }
  for (const wire of wireAtoB.splice(0)) {
    moved++;
    gwB.receiveEncrypted(wire);
  }
  for (const wire of wireBtoA.splice(0)) {
    moved++;
    gwA.receiveEncrypted(wire);
  }
  return moved;
}

async function pumpP2P(promise, label, limitMs = 30000) {
  let settled = false, value;
  promise.then((v) => { settled = true; value = v; });
  const end = performance.now() + limitMs;
  while (!settled) {
    if (performance.now() > end) throw new Error(`${label}: no response after ${limitMs} ms`);
    for (const s of isolatedStations) s.turn();
    const moved = routeIsolated();
    const busy = moved > 0 || wireAtoB.length > 0 || wireBtoA.length > 0
      || isolatedStations.some((s) => s.inFrames.length || s.volumeReplies.length || s.wait === 0);
    await new Promise((r) => (busy ? setImmediate(r) : setTimeout(r, Math.max(1, Math.min(50, ...isolatedStations.map((s) => (s.wait < 0 ? 50 : s.wait)))))));
  }
  return value;
}

// ── The Proof ───────────────────────────────────────────────────────────
let failed = false;
try {
  await step("Pairwise topic & ephemeral X25519 ECDH + HKDF-SHA256 handshake", async () => {
    const topicA = pairwiseTopic(alicePeerID, bobPeerID);
    const topicB = pairwiseTopic(bobPeerID, alicePeerID);
    assert.equal(topicA, topicB);
    assert.equal(topicA.length, 64);

    const punchA = gwA.sendPunch(sessionNonce);
    const punchB = gwB.sendPunch(sessionNonce);
    assert.equal(punchA.length, 50);
    assert.equal(punchB.length, 50);
    // Drain punch frames from wire queues into the peer's handshake receiver.
    gwB.receivePunch(wireAtoB.shift(), alicePeerID, sessionNonce);
    gwA.receivePunch(wireBtoA.shift(), bobPeerID, sessionNonce);

    // Directional key symmetry: Alice txKey === Bob rxKey, Alice rxKey === Bob txKey, and tx !== rx.
    assert.deepEqual(gwA.txKey, gwB.rxKey);
    assert.deepEqual(gwA.rxKey, gwB.txKey);
    assert.notDeepEqual(gwA.txKey, gwA.rxKey);
    return `topic=${topicA.slice(0, 12)}… fpA=${fingerprint(alicePeerID)} fpB=${fingerprint(bobPeerID)}`;
  });

  await step("Encrypted ctrl hello + routesSync with colliding 65280..65534 → alias 40000..40254", async () => {
    gwA.sendControl({ type: "hello", peerID: alicePeerID, displayName: gwA.displayName, zoneName: gwA.zoneName });
    gwB.sendControl({ type: "hello", peerID: bobPeerID, displayName: gwB.displayName, zoneName: gwB.zoneName });
    // Both peers advertise the colliding startup range 65280..65534 AND a non-colliding range 200..202.
    gwA.sendControl({
      type: "routesSync",
      routes: [
        { networkStart: 200, networkEnd: 202, distance: 1, zones: ["NonColliding"] },
        { networkStart: STARTUP_RANGE.start, networkEnd: STARTUP_RANGE.end, distance: 1, zones: ["AliceZone"] },
      ],
    });
    gwB.sendControl({
      type: "routesSync",
      routes: [
        { networkStart: 200, networkEnd: 202, distance: 1, zones: ["NonColliding"] },
        { networkStart: STARTUP_RANGE.start, networkEnd: STARTUP_RANGE.end, distance: 1, zones: ["BobZone"] },
      ],
    });
    while (routeIsolated() > 0) {}

    assert.equal(gwA.acksReceived, 2);
    assert.equal(gwB.acksReceived, 2);

    const aliasA = gwA.remapper.aliases.find((a) => a.remoteRange.start === STARTUP_RANGE.start);
    const aliasB = gwB.remapper.aliases.find((a) => a.remoteRange.start === STARTUP_RANGE.start);
    const idA = gwA.remapper.aliases.find((a) => a.remoteRange.start === 200);
    assert.ok(aliasA && !aliasA.isIdentity, "gwA must remap colliding startup range");
    assert.ok(aliasB && !aliasB.isIdentity, "gwB must remap colliding startup range");
    assert.ok(idA && idA.isIdentity, "non-colliding range 200..202 must stay identity");
    assert.equal(aliasA.localAliasRange.start, 40000);
    assert.equal(aliasA.localAliasRange.end, 40254);
    assert.equal(aliasB.localAliasRange.start, 40000);
    assert.equal(aliasB.localAliasRange.end, 40254);
    return `65280..65534 → ${aliasA.localAliasRange.start}..${aliasA.localAliasRange.end} (200..202 kept identity)`;
  });

  await step("AES-256-GCM tamper detection & 64-bit ReplayWindow reject forged/replayed wire frames", async () => {
    const validWire = gwA.sendControl({ type: "keepalive" });
    // Take the wire packet before routing so we can test tampering + replay directly.
    const captured = wireAtoB.pop();
    assert.deepEqual(captured, validWire);

    // 1. Tampered ciphertext bit must fail AES-256-GCM auth tag verification.
    const tampered = Buffer.from(captured);
    tampered[tampered.length - 1] ^= 0x01;
    assert.throws(() => gwB.receiveEncrypted(tampered), /unable to authenticate|Unsupported state|bad decrypt/i);

    // 2. Authentic packet is accepted once, and replaying the same seq is rejected.
    assert.equal(gwB.receiveEncrypted(captured), true);
    assert.throws(() => gwB.receiveEncrypted(captured), /replay rejected/);
    while (routeIsolated() > 0) {}
    return "tampered tag rejected; duplicate seq rejected by 64-bit ReplayWindow";
  });

  let bobServer;
  await step("Boot Bob (WASM AFP server on LAN-B) & Alice (WASM client on LAN-A) + RTMP router learning", async () => {
    const r = ok(
      await pumpP2P(
        Bob.request(
          OP.serverStart,
          new Writer().str("Bob P2P Server").u16(2).u16(1).u8(0).str("P2P Shared").u16(2).u8(1).str("Locked").done(),
        ),
        "Bob serverStart",
      ),
      "Bob serverStart",
    );
    bobServer = { network: r.u16(), node: r.u8() };
    assert.ok(rangeContains(STARTUP_RANGE, bobServer.network), `Bob network ${bobServer.network} outside startup range`);

    // Warm up Alice's AppleTalk node so it completes AARP acquisition on isolated LAN-A.
    const warmup = ok(
      await pumpP2P(Alice.request(OP.discover, new Writer().u32(250).str("WarmupNone").done()), "Alice warmup"),
      "Alice warmup",
    );
    assert.equal(warmup.u16(), 0);

    // Broadcast standard extended RTMP Data on each isolated LAN so both WASM stations
    // passively learn their local P2P gateway (65280.254) as A-ROUTER for 65280..65534.
    gwA.announceRouter();
    gwB.announceRouter();
    for (let i = 0; i < 4; i++) {
      for (const s of isolatedStations) s.turn();
      routeIsolated();
    }
    return `Bob at ${bobServer.network}.${bobServer.node} on LAN-B; both stations learned A-ROUTER 65280.254`;
  });

  let found;
  const expectedAliasNetB = ALIAS_POOL_START + (bobServer.network - STARTUP_RANGE.start);
  await step("Alice discovers Bob over encrypted P2P with remapped network in 40000..64999", async () => {
    const r = ok(
      await pumpP2P(Alice.request(OP.discover, new Writer().u32(2500).str("AFPServer").done()), "P2P discover"),
      "P2P discover",
    );
    const n = r.u16();
    const entities = Array.from({ length: n }, () => ({
      object: r.str(), type: r.str(), zone: r.str(), network: r.u16(), node: r.u8(), socket: r.u8(),
    }));
    assert.equal(entities.length, 1, `expected 1 P2P server, got ${entities.length}`);
    found = entities[0];
    assert.equal(found.object, "Bob P2P Server");
    assert.equal(found.node, bobServer.node);
    assert.equal(found.network, expectedAliasNetB, `expected remapped net ${expectedAliasNetB}, got ${found.network}`);
    assert.ok(found.network >= ALIAS_POOL_START && found.network <= ALIAS_POOL_END);
    assert.notEqual(found.network, bobServer.network);
    return `${found.object}:${found.type}@${found.zone} at ${found.network}.${found.node}.${found.socket} (remapped from ${bobServer.network}.${bobServer.node})`;
  });

  let handle;
  const H = () => new Writer().u32(handle);
  await step("Alice clientConnect + Guest login to Bob's remapped P2P alias address", async () => {
    const r = ok(
      await pumpP2P(
        Alice.request(OP.clientConnect, new Writer().u16(found.network).u8(found.node).u8(found.socket).done()),
        "P2P connect",
      ),
      "P2P connect",
    );
    handle = r.u32();
    const name = r.str(), machine = r.str();
    const versions = Array.from({ length: r.u8() }, () => r.str());
    const uams = Array.from({ length: r.u8() }, () => r.str());
    assert.equal(name, "Bob P2P Server");
    assert.ok(uams.includes("No User Authent"));

    ok(await pumpP2P(Alice.request(OP.clientLoginGuest, H().done()), "P2P guest login"), "P2P guest login");
    return `${name} / ${machine} / ${versions.join(", ")}`;
  });

  await step("AFP over encrypted P2P: list volumes, enumerate, download 10 KB, upload 7 KB, rename, delete", async () => {
    const volsR = ok(await pumpP2P(Alice.request(OP.clientVolumes, H().done()), "volumes"), "volumes");
    const volNames = Array.from({ length: volsR.u16() }, () => (volsR.u8(), volsR.str()));
    assert.deepEqual(volNames, ["P2P Shared", "Locked"]);

    ok(await pumpP2P(Alice.request(OP.clientOpenVolume, H().str("P2P Shared").done()), "openVolume"), "openVolume");

    const listR = ok(await pumpP2P(Alice.request(OP.clientList, H().str("").done()), "list root"), "list root");
    const items = Array.from({ length: listR.u16() }, () => ({ dir: listR.u8() === 1, data: listR.u64(), rsrc: listR.u64(), name: listR.str() }));
    assert.deepEqual(items.map((i) => i.name).sort(), ["Big File", "Folder", "Read Me"]);

    const rmR = ok(await pumpP2P(Alice.request(OP.clientRead, H().str("Read Me").done()), "read Read Me"), "read Read Me");
    assert.deepEqual(Buffer.from(rmR.rest()), Buffer.from(readMe));

    const bigR = ok(await pumpP2P(Alice.request(OP.clientRead, H().str("Big File").done()), "read Big File"), "read Big File");
    assert.deepEqual(Buffer.from(bigR.rest()), Buffer.from(big));

    ok(await pumpP2P(Alice.request(OP.clientWrite, H().str("Upload.bin").bytes(upload).done()), "upload"), "upload");
    assert.deepEqual(Buffer.from(bobShared.find("Upload.bin").data), Buffer.from(upload));

    ok(await pumpP2P(Alice.request(OP.clientRename, H().str("Upload.bin").str("Renamed.bin").done()), "rename"), "rename");
    assert.equal(bobShared.find("Upload.bin"), undefined);
    assert.deepEqual(Buffer.from(bobShared.find("Renamed.bin").data), Buffer.from(upload));

    ok(await pumpP2P(Alice.request(OP.clientDelete, H().str("Renamed.bin").done()), "delete"), "delete");
    assert.equal(bobShared.find("Renamed.bin"), undefined);

    // Verify read-only volume enforcement across P2P tunnel
    ok(await pumpP2P(Alice.request(OP.clientOpenVolume, H().str("Locked").done()), "open Locked"), "open Locked");
    const denied = await pumpP2P(Alice.request(OP.clientWrite, H().str("Nope").bytes(utf8.encode("x")).done()), "write Locked");
    assert.equal(denied.status, AFP.volLocked);

    return `Read Me (${readMe.length} B), Big File (${big.length} B), Upload/Rename/Delete (${upload.length} B), Locked → ${denied.status}`;
  });

  await step("Encrypted wire audit + clean P2P teardown & goodbye", async () => {
    ok(await pumpP2P(Alice.request(OP.clientDisconnect, H().done()), "disconnect"), "disconnect");
    gwA.sendControl({ type: "goodbye" });
    while (routeIsolated() > 0) {}
    assert.equal(gwB.goodbyeReceived, true);
    assert.equal(gwB.connected, false);

    assert.ok(gwA.ddpTxEncrypted >= 25, `expected >= 25 encrypted DDP TX from gwA, got ${gwA.ddpTxEncrypted}`);
    assert.ok(gwB.ddpTxEncrypted >= 25, `expected >= 25 encrypted DDP TX from gwB, got ${gwB.ddpTxEncrypted}`);
    assert.equal(gwA.ddpTxEncrypted, gwB.ddpRxEncrypted);
    assert.equal(gwB.ddpTxEncrypted, gwA.ddpRxEncrypted);
    assert.ok(gwA.remappedIngressCount > 0 && gwA.remappedEgressCount > 0, "gwA must remap both ingress & egress");
    assert.ok(gwB.remappedIngressCount > 0 && gwB.remappedEgressCount > 0, "gwB must remap both ingress & egress");

    ok(await pumpP2P(Bob.request(OP.serverStop), "Bob serverStop"), "Bob serverStop");
    return `AES-256-GCM DDP pkts A→B=${gwA.ddpTxEncrypted}, B→A=${gwB.ddpTxEncrypted}; remapped ingress/egress A=(${gwA.remappedIngressCount}/${gwA.remappedEgressCount}), B=(${gwB.remappedIngressCount}/${gwB.remappedEgressCount})`;
  });
} catch {
  failed = true;
}

say(`── summary: ${steps.filter(([, s]) => s === "PASS").length}/${steps.length} passed ──`);
for (const s of isolatedStations) say(s.pollStats());
say(`wire packets: A→B=${wirePacketsAtoB}, B→A=${wirePacketsBtoA}`);
say(`WASI calls: ${Object.entries(wasiCalls).map(([k, v]) => `${k}=${v}`).join(", ") || "none"}`);
process.exit(failed ? 1 : 0);
