// l2-switch.mjs
// Pure-JavaScript IEEE 802.1D transparent L2 learning Ethernet switch for the
// AfterTalk browser virtual AppleTalk LAN.
//
// Bridges raw Ethernet II and IEEE 802.3 LLC/SNAP frames (without FCS) between
// `AfterTalkGUI.wasm` (QueuedFrameDevice) and 1+ live Classic Mac emulator
// Workers (Basilisk II / SheepShaver).
//
// Why a pure L2 switch instead of lwIP/tcpip.js:
// - EtherTalk Phase 2 (Inside AppleTalk, 2nd Ed., Ch. 3, pp. 3-3–3-12) uses
//   IEEE 802.3 length framing + LLC/SNAP (AA:AA:03, OUI 08:00:07 PID 0x809B for
//   DDP; OUI 00:00:00 PID 0x80F3 for AARP) and Ethernet multicast `09:00:07:ff:ff:ff`
//   (plus zone multicasts `09:00:07:00:00:xx`).
// - Forwarding purely on 48-bit Ethernet MAC addresses (learning unicast srcMac,
//   unicasting known dstMac, flooding unknown unicast / broadcast / multicast
//   `(dst[0] & 1) === 1` without echoing back to sender) handles EtherTalk Phase 2,
//   AARP, NBP, ATP, ASP, AFP, PAP, ADSP, and MacIP natively with zero L3 assumptions.

/**
 * Formats 6 bytes starting at `offset` as lowercase colon-separated hex MAC.
 * @param {Uint8Array} bytes
 * @param {number} [offset=0]
 * @returns {string}
 */
export function formatMac(bytes, offset = 0) {
  let out = '';
  for (let i = 0; i < 6; i++) {
    if (i > 0) out += ':';
    out += bytes[offset + i].toString(16).padStart(2, '0');
  }
  return out;
}

/**
 * Heuristically identifies a Printer Access Protocol (PAP) or AppleTalk Session
 * Protocol (ASP / AFP) packet carried inside an ATP datagram (DDP type 3), per
 * Inside AppleTalk, 2nd Ed.:
 * - Ch. 9 (ATP header, Fig. 9-7 p. 9-14: 8 bytes at DDP payload offset 0..7)
 * - Ch. 10 (PAP over ATP, Figs. 10-3..10-6 pp. 10-12..10-16: u0=ConnID, u1=1..9)
 * - Ch. 11 (ASP over ATP, pp. 11-1..11-39: u0=1..8 SPFunction, TResp CmdResult/OpenSessReply)
 * - Ch. 13 (AFP over ASP, AFP error codes -5063..-5000)
 *
 * Excludes ZIP-over-ATP on socket 6 (ZIS, Ch. 8 p. 8-6). Matches AfterTalk's
 * `PacketDecoder+PAP.swift` and `PacketDecoder+ATP_ASP.swift` dissector rules.
 *
 * @param {Uint8Array} frame Raw EtherTalk Phase 2 Ethernet frame
 * @param {number} typeOrLen IEEE 802.3 length field (bytes 12..13)
 * @returns {'pap'|'asp'|null}
 */
function classifyAtpSubProtocol(frame, typeOrLen) {
  // Long DDP header is 13 bytes at offset 22..34; ATP header is 8 bytes at offset 35..42.
  if (frame.byteLength < 43) return null;

  const dstSocket = frame[32];
  const srcSocket = frame[33];
  // Socket 6 is ZIP Information Socket (ZIS) — never classify ZIP-over-ATP as ASP or PAP.
  if (srcSocket === 6 || dstSocket === 6) return null;

  // Determine effective DDP byte length (handling synthetic test frames with zeroed DDP length).
  const declaredDdpLen = ((frame[22] & 0x03) << 8) | frame[23];
  const maxDdpAvail = Math.min(Math.max(0, typeOrLen - 8), frame.byteLength - 22);
  const ddpLen = declaredDdpLen >= 21 ? Math.min(declaredDdpLen, maxDdpAvail) : maxDdpAvail;
  if (ddpLen < 21) return null;

  const atpBodyLen = ddpLen - 21; // 13-byte Long DDP + 8-byte ATP header
  const ctrl = frame[35];
  const ctrlType = ctrl & 0xc0; // 0x40=TReq, 0x80=TResp, 0xC0=TRel
  const isTReq = ctrlType === 0x40;
  const isTResp = ctrlType === 0x80;
  const xo = (ctrl & 0x20) !== 0;
  const eom = (ctrl & 0x10) !== 0;
  const bitmapOrSeq = frame[36];
  const u0 = frame[39];
  const u1 = frame[40];
  const u2 = frame[41];
  const u3 = frame[42];

  // 1. PAP-over-ATP detection (Inside AppleTalk Ch. 10, Figs. 10-3..10-6)
  if (u1 >= 1 && u1 <= 9) {
    if (u1 === 1 && isTReq && u2 === 0 && u3 === 0 && atpBodyLen === 4) {
      // OpenConn: body = [Rw, FlowQuantum (1..8), WaitTime(2)]
      const flowQuantum = frame[44];
      if (flowQuantum >= 1 && flowQuantum <= 8) return 'pap';
    } else if (u1 === 2 && isTResp && u2 === 0 && u3 === 0 && atpBodyLen >= 5) {
      // OpenConnReply: body = [Rs, FlowQuantum, Result(0x0000|0xFFFF), PascalStatus]
      const resultCode = (frame[45] << 8) | frame[46];
      if (resultCode === 0x0000 || resultCode === 0xffff) return 'pap';
    } else if (u1 === 3 && isTReq && xo && atpBodyLen === 0) {
      // SendData (avoid colliding with ASP OpenSess u0=4,u2..u3=0x0100 or CloseSess u0=1,u2..u3=0)
      const looksLikeAspOpen = u0 === 4 && u2 === 0x01 && u3 === 0x00 && bitmapOrSeq === 0x01;
      const looksLikeAspClose = u0 === 1 && u2 === 0 && u3 === 0 && bitmapOrSeq === 0x01;
      if (!looksLikeAspOpen && !looksLikeAspClose) return 'pap';
    } else if (u1 === 4 && isTResp && bitmapOrSeq < 8 && u3 === 0 && u2 <= 1 && atpBodyLen <= 512) {
      // Data (empty packet valid only when EOF flag u2 == 1)
      if (atpBodyLen > 0 || u2 === 1) return 'pap';
    } else if (u1 === 5 && isTReq && !xo && bitmapOrSeq === 0 && u2 === 0 && u3 === 0 && atpBodyLen === 0 && u0 !== 5) {
      // PAP Tickle (distinct from ASP Tickle where u0 == 5)
      return 'pap';
    } else if (u1 === 6 && isTReq && !xo && bitmapOrSeq === 0x01 && u2 === 0 && u3 === 0 && atpBodyLen === 0 && u0 !== 8) {
      // PAP CloseConn (distinct from ASP Attention where u0 == 8)
      return 'pap';
    } else if (u1 === 7 && isTResp && eom && bitmapOrSeq === 0 && u2 === 0 && u3 === 0 && atpBodyLen === 0) {
      // PAP CloseConnReply
      return 'pap';
    } else if (u1 === 8 && isTReq && u0 === 0 && u2 === 0 && u3 === 0 && atpBodyLen === 0) {
      // PAP SendStatus
      return 'pap';
    } else if (u1 === 9 && isTResp && u0 === 0 && u2 === 0 && u3 === 0 && atpBodyLen >= 5) {
      // PAP Status
      return 'pap';
    }
  }

  // 2. ASP / AFP-over-ATP detection (Inside AppleTalk Ch. 11 & Ch. 13)
  if (isTReq && u0 >= 1 && u0 <= 8) {
    if (u0 === 1 && u2 === 0 && u3 === 0 && atpBodyLen === 0) return 'asp'; // CloseSess
    if (u0 === 2 && atpBodyLen > 0) return 'asp'; // Command (AFP)
    if (u0 === 3 && u1 === 0 && u2 === 0 && u3 === 0 && atpBodyLen === 0) return 'asp'; // GetStatus
    if (u0 === 4 && u2 === 0x01 && u3 === 0x00 && atpBodyLen === 0) return 'asp'; // OpenSess v1.0
    if (u0 === 5 && !xo && bitmapOrSeq === 0 && u2 === 0 && u3 === 0 && atpBodyLen === 0) return 'asp'; // Tickle
    if (u0 === 6 && atpBodyLen > 0) return 'asp'; // Write (AFP)
    if (u0 === 7 && atpBodyLen === 2) return 'asp'; // WriteCont
    if (u0 === 8 && atpBodyLen === 0) return 'asp'; // Attention
  }

  if (isTResp) {
    // 32-bit signed CmdResult for AFP error codes (-5063..-5000) or 0 (NoErr) with body
    const cmdResult = ((u0 << 24) | (u1 << 16) | (u2 << 8) | u3) | 0;
    if (cmdResult >= -5063 && cmdResult <= -5000) return 'asp';
    if (cmdResult === 0 && atpBodyLen > 0) return 'asp';
    // OpenSessReply: empty body, non-zero SSS (>= 128) & SessionID (> 0), ErrorCode 0 or ASP error (-1075..-1066)
    const openErrRaw = (u2 << 8) | u3;
    const openErr = openErrRaw >= 0x8000 ? openErrRaw - 0x10000 : openErrRaw;
    if (atpBodyLen === 0 && u0 >= 128 && u1 > 0 && (openErr === 0 || (openErr >= -1075 && openErr <= -1066))) {
      return 'asp';
    }
  }

  return null;
}

/**
 * Classifies an Ethernet frame for live virtual-LAN telemetry (AARP, DDP/NBP/ATP/ASP/AFP/PAP).
 * Does not affect L2 forwarding decisions.
 * @param {Uint8Array} frame
 */
export function classifyFrame(frame) {
  if (frame.byteLength < 14) {
    return { kind: 'runt', ddpType: null, nbpFunc: null, aarpFunc: null, atpSubProto: null };
  }
  const typeOrLen = (frame[12] << 8) | frame[13];

  // IEEE 802.3 + LLC/SNAP (EtherTalk Phase 2, Inside AppleTalk Ch. 3 pp. 3-4–3-5)
  if (typeOrLen <= 1500 && frame.byteLength >= 22) {
    if (frame[14] === 0xaa && frame[15] === 0xaa && frame[16] === 0x03) {
      const oui0 = frame[17];
      const oui1 = frame[18];
      const oui2 = frame[19];
      const pid = (frame[20] << 8) | frame[21];

      // AARP over SNAP: OUI 00:00:00, PID 0x80F3 (Inside AppleTalk Ch. 2 p. 2-19)
      if (oui0 === 0x00 && oui1 === 0x00 && oui2 === 0x00 && pid === 0x80f3) {
        const aarpFunc = frame.byteLength >= 30 ? ((frame[28] << 8) | frame[29]) : null;
        return { kind: 'aarp', ddpType: null, nbpFunc: null, aarpFunc, atpSubProto: null };
      }

      // AppleTalk DDP over SNAP: OUI 08:00:07, PID 0x809B (Inside AppleTalk Ch. 3 p. 3-5)
      if (oui0 === 0x08 && oui1 === 0x00 && oui2 === 0x07 && pid === 0x809b) {
        // Long DDP header is 13 bytes at offset 22..34; protocol type is byte 34 (22 + 12)
        const ddpType = frame.byteLength >= 35 ? frame[34] : null;
        // NBP (DDP type 2): function nibble is upper 4 bits of first payload byte (offset 35)
        const nbpFunc = (ddpType === 2 && frame.byteLength >= 36) ? (frame[35] >> 4) : null;
        // ATP (DDP type 3): classify upper-layer ASP/AFP vs PAP packets
        const atpSubProto = ddpType === 3 ? classifyAtpSubProtocol(frame, typeOrLen) : null;
        return { kind: 'ddp', ddpType, nbpFunc, aarpFunc: null, atpSubProto };
      }
    }
    return { kind: '802.3', ddpType: null, nbpFunc: null, aarpFunc: null, atpSubProto: null };
  }

  // Ethernet II frames
  if (typeOrLen === 0x80f3) {
    const aarpFunc = frame.byteLength >= 22 ? ((frame[20] << 8) | frame[21]) : null;
    return { kind: 'aarp', ddpType: null, nbpFunc: null, aarpFunc, atpSubProto: null };
  }
  if (typeOrLen === 0x809b) {
    return { kind: 'ethertalk-p1', ddpType: null, nbpFunc: null, aarpFunc: null, atpSubProto: null };
  }
  if (typeOrLen === 0x0806) return { kind: 'arp', ddpType: null, nbpFunc: null, aarpFunc: null, atpSubProto: null };
  if (typeOrLen === 0x0800) return { kind: 'ipv4', ddpType: null, nbpFunc: null, aarpFunc: null, atpSubProto: null };
  return { kind: `0x${typeOrLen.toString(16).padStart(4, '0')}`, ddpType: null, nbpFunc: null, aarpFunc: null, atpSubProto: null };
}

/**
 * Pure-JS IEEE 802.1D transparent L2 learning Ethernet switch.
 */
export class L2EthernetSwitch {
  /**
   * @param {object} [options]
   * @param {number} [options.macAgingMs=300000] MAC forwarding table aging time in ms
   * @param {number} [options.maxMacEntries=256] Maximum learned MAC entries
   * @param {((info: object) => void)|null} [options.onFrame=null] Optional telemetry callback
   * @param {((fromPortId: string, toPortIds: string[], frame: Uint8Array) => void)|null} [options.onMirrorFrame=null] Optional passive mirror callback for unicast EtherTalk DDP frames
   * @param {((event: { type: 'port_attached'|'port_detached'|'mac_learned', portId: string, mac?: string }) => void)|null} [options.onTopologyChange=null] Optional port/MAC topology callback
   */
  constructor(options = {}) {
    this.macAgingMs = options.macAgingMs ?? 300_000;
    this.maxMacEntries = options.maxMacEntries ?? 256;
    this.onFrame = options.onFrame ?? null;
    this.onMirrorFrame = options.onMirrorFrame ?? null;
    this.onTopologyChange = options.onTopologyChange ?? null;

    /** @type {Map<string, (frame: Uint8Array) => void>} */
    this.ports = new Map();
    /** @type {Map<string, { portId: string, lastSeen: number }>} */
    this.macTable = new Map();

    this.stats = {
      totalFrames: 0,
      unicastFrames: 0,
      broadcastFrames: 0,
      multicastFrames: 0,
      unknownUnicastFloods: 0,
      aarpFrames: 0,
      ddpFrames: 0,
      nbpFrames: 0,
      atpFrames: 0,
      aspAfpFrames: 0,
      papFrames: 0,
      perPortTx: {},
      perPortRx: {},
    };
  }

  /**
   * Attaches a virtual NIC port to the switch.
   * @param {string} portId Unique port identifier (e.g. 'aftertalk', 'system-7.5.5')
   * @param {(frame: Uint8Array) => void} deliver Callback invoked when a frame is switched to this port
   * @returns {() => void} Detach function
   */
  attach(portId, deliver) {
    if (!portId || typeof deliver !== 'function') {
      throw new Error('L2EthernetSwitch.attach requires (portId, deliverFn)');
    }
    const isNewPort = !this.ports.has(portId);
    this.ports.set(portId, deliver);
    if (!(portId in this.stats.perPortTx)) this.stats.perPortTx[portId] = 0;
    if (!(portId in this.stats.perPortRx)) this.stats.perPortRx[portId] = 0;
    if (isNewPort) {
      this.onTopologyChange?.({ type: 'port_attached', portId });
    }
    return () => this.detach(portId);
  }

  /**
   * Detaches a port and flushes all MAC entries learned on that port.
   * @param {string} portId
   */
  detach(portId) {
    const existed = this.ports.delete(portId);
    for (const [mac, entry] of this.macTable.entries()) {
      if (entry.portId === portId) {
        this.macTable.delete(mac);
      }
    }
    if (existed) {
      this.onTopologyChange?.({ type: 'port_detached', portId });
    }
  }

  /**
   * Injects one raw Ethernet frame (without FCS) from `fromPortId` and switches it.
   * @param {string} fromPortId
   * @param {Uint8Array} frame
   * @param {number} [now=Date.now()]
   * @returns {string[]} List of port IDs the frame was delivered to
   */
  send(fromPortId, frame, now = Date.now()) {
    if (!this.ports.has(fromPortId)) return [];
    if (!(frame instanceof Uint8Array) || frame.byteLength < 14) return [];

    const dstMac = formatMac(frame, 0);
    const srcMac = formatMac(frame, 6);

    // 1. Source MAC learning: learn only unicast source addresses (I/G bit 0 == 0).
    let learnedNewMac = false;
    if ((frame[6] & 0x01) === 0) {
      const existingMac = this.macTable.get(srcMac);
      learnedNewMac = !existingMac || existingMac.portId !== fromPortId;
      if (this.macTable.size >= this.maxMacEntries && !existingMac) {
        const oldestKey = this.macTable.keys().next().value;
        if (oldestKey !== undefined) this.macTable.delete(oldestKey);
      }
      this.macTable.set(srcMac, { portId: fromPortId, lastSeen: now });
    }

    // 2. Determine destination ports (broadcast / multicast flood vs learned unicast).
    const isBroadcast =
      frame[0] === 0xff && frame[1] === 0xff && frame[2] === 0xff &&
      frame[3] === 0xff && frame[4] === 0xff && frame[5] === 0xff;
    const isGroup = (frame[0] & 0x01) === 1; // Broadcast + all L2 multicast incl. EtherTalk 09:00:07:ff:ff:ff

    const targets = [];
    if (isGroup) {
      if (isBroadcast) this.stats.broadcastFrames++;
      else this.stats.multicastFrames++;
      for (const pid of this.ports.keys()) {
        if (pid !== fromPortId) targets.push(pid);
      }
    } else {
      this.stats.unicastFrames++;
      const learned = this.macTable.get(dstMac);
      if (learned && now - learned.lastSeen <= this.macAgingMs && this.ports.has(learned.portId)) {
        // Never hairpin/echo a frame back out its ingress port.
        if (learned.portId !== fromPortId) {
          targets.push(learned.portId);
        }
      } else {
        if (learned && now - learned.lastSeen > this.macAgingMs) {
          this.macTable.delete(dstMac);
        }
        this.stats.unknownUnicastFloods++;
        for (const pid of this.ports.keys()) {
          if (pid !== fromPortId) targets.push(pid);
        }
      }
    }

    // 3. Telemetry & protocol accounting.
    this.stats.totalFrames++;
    this.stats.perPortTx[fromPortId] = (this.stats.perPortTx[fromPortId] || 0) + 1;
    const proto = classifyFrame(frame);
    if (proto.kind === 'aarp') this.stats.aarpFrames++;
    else if (proto.kind === 'ddp') {
      this.stats.ddpFrames++;
      if (proto.ddpType === 2) this.stats.nbpFrames++;
      else if (proto.ddpType === 3) {
        this.stats.atpFrames++;
        if (proto.atpSubProto === 'asp') this.stats.aspAfpFrames++;
        else if (proto.atpSubProto === 'pap') this.stats.papFrames++;
      }
    }

    // 4. Deliver isolated copies to each target port.
    for (const pid of targets) {
      const deliver = this.ports.get(pid);
      if (!deliver) continue;
      this.stats.perPortRx[pid] = (this.stats.perPortRx[pid] || 0) + 1;
      deliver(frame.slice());
    }

    // 4b. Passively mirror unicast EtherTalk DDP (0x809B) frames to an optional observer
    //     (used by AfterTalk's Network Map for direct Node A -> Node B peer pulses)
    //     without modifying IEEE 802.1D forwarding targets or per-port RX stats.
    if (
      this.onMirrorFrame
      && !isGroup
      && (proto.kind === 'ddp' || proto.kind === 'ethertalk-p1')
    ) {
      this.onMirrorFrame(fromPortId, targets, frame);
    }

    if (learnedNewMac) {
      this.onTopologyChange?.({ type: 'mac_learned', portId: fromPortId, mac: srcMac });
    }

    if (this.onFrame) {
      this.onFrame({
        fromPortId,
        toPortIds: targets,
        dstMac,
        srcMac,
        byteLength: frame.byteLength,
        ...proto,
      });
    }

    return targets;
  }

  /**
   * Returns a JSON-safe snapshot of switch stats and learned MAC table.
   */
  snapshot() {
    const macs = {};
    for (const [mac, entry] of this.macTable.entries()) {
      macs[mac] = entry.portId;
    }
    return {
      ports: Array.from(this.ports.keys()),
      macTable: macs,
      stats: {
        ...this.stats,
        perPortTx: { ...this.stats.perPortTx },
        perPortRx: { ...this.stats.perPortRx },
      },
    };
  }
}
