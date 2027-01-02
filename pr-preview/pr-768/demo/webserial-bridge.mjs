// webserial-bridge.mjs
// Browser WebSerial (`navigator.serial`) bridge for the AfterTalk browser demo.
//
// Supports two independent USB-serial hardware modes without any native install:
// 1. ARAP Dial-In Modem (`arap`): opens a WebSerial port (default 57,600 bps,
//    8N1, optional RTS/CTS hardware flow control) and streams raw bytes
//    bidirectionally between `port.readable`/`port.writable` and `AfterTalkGUI.wasm`
//    (`aftertalk_serial_rx` / `aftertalk_serial_tx`).
// 2. TashTalk / LocalTalk Hardware Bridge (`tashtalk`): opens a TashTalk USB-serial
//    adapter (default 1,000,000 bps, 8N1, RTS/CTS), speaks the authentic TashTalk
//    UART framing protocol (`0x00` 1024-byte NOP reset, `0x01` raw LLAP+FCS TX,
//    `0x02` 32-byte 256-bit node-ID bitmap, `0x00`-escaped RX stream with local
//    SDLC CRC-16 FCS residue `0xF0B8` validation), and bridges physical LocalTalk
//    LLAP Short/Long DDP frames onto the browser's `L2EthernetSwitch` as EtherTalk
//    Phase 2 (IEEE 802.3 LLC/SNAP `0x809B` DDP + `0x80F3` AARP proxy).
//
// Authoritative Specifications:
// - W3C Web Serial API (`navigator.serial`, `SerialPort.open/readable/writable`)
// - Apple Computer, "Inside AppleTalk, Second Edition" (1990):
//   - Ch. 1 (LLAP, pp. 1-4..1-15), Appendix B (LLAP & SDLC CRC-16 FCS pp. B-20..B-22)
//   - Ch. 2 (AARP, pp. 2-15..2-22), Ch. 3 (EtherTalk Phase 2 LLC/SNAP, pp. 3-3..3-12)
//   - Ch. 4 (Short & Long DDP headers, pp. 4-14..4-19)
// - TashTalk UART Protocol (`lampmerchant/tashtalk/documentation/protocol.md`,
//   matching `Sources/AppleTalkCore/TashTalk/TashTalkWire.swift`)

// MARK: - Feature Detection & Constants

/** Static feature detection flag for browser WebSerial API availability. */
export const supported = typeof navigator !== 'undefined' && 'serial' in navigator;

/** Default async serial baud rate for Classic Mac ARAP / PPP dial-in links. */
export const ARAP_DEFAULT_BAUD_RATE = 57_600;

/** Default TashTalk host UART baud rate (1 Mbps, 8N1, RTS/CTS per protocol.md). */
export const TASHTALK_DEFAULT_BAUD_RATE = 1_000_000;

/** TashTalk Host -> Adapter UART command bytes (`protocol.md`, "Commands"). */
export const TASHTALK_CMD_NOP = 0x00;
export const TASHTALK_CMD_TRANSMIT_FRAME = 0x01;
export const TASHTALK_CMD_SET_NODE_IDS = 0x02;
export const TASHTALK_CMD_SET_FEATURES = 0x03;

/** Number of `0x00` NOP bytes required to resynchronize TashTalk's UART state machine. */
export const TASHTALK_RESET_NOP_COUNT = 1024;

/** TashTalk Adapter -> Host in-band `0x00` escape bytes (`protocol.md`, "Escape Sequences"). */
export const TASHTALK_ESC_PREFIX = 0x00;
export const TASHTALK_ESC_LITERAL_ZERO = 0xFF;
export const TASHTALK_ESC_FRAME_DONE = 0xFD;
export const TASHTALK_ESC_FRAMING_ERROR = 0xFE;
export const TASHTALK_ESC_FRAME_ABORTED = 0xFA;
export const TASHTALK_ESC_CRC_FAILED = 0xFC;

/** LocalTalk Link Access Protocol (LLAP) type constants (Inside AppleTalk Ch. 1 p. 1-5). */
export const LLAP_TYPE_DDP_SHORT = 0x01;
export const LLAP_TYPE_DDP_LONG = 0x02;
export const LLAP_TYPE_ENQ = 0x81;
export const LLAP_TYPE_ACK = 0x82;
export const LLAP_TYPE_RTS = 0x84;
export const LLAP_TYPE_CTS = 0x85;

/** LLAP framing length limits (Inside AppleTalk Appendix B p. B-3 & Appendix C p. C-3). */
export const LLAP_HEADER_SIZE = 3;
export const LLAP_FCS_SIZE = 2;
export const LLAP_MIN_FRAME_WITH_FCS = LLAP_HEADER_SIZE + LLAP_FCS_SIZE; // 5
export const LLAP_MAX_PAYLOAD = 600;
export const LLAP_MAX_FRAME_WITHOUT_FCS = LLAP_HEADER_SIZE + LLAP_MAX_PAYLOAD; // 603
export const LLAP_MAX_FRAME_WITH_FCS = LLAP_MAX_FRAME_WITHOUT_FCS + LLAP_FCS_SIZE; // 605

/** EtherTalk Phase 2 broadcast multicast MAC (`09:00:07:ff:ff:ff`, Inside AppleTalk Ch. 3 p. 3-7). */
const ETHERTALK_BROADCAST_MAC = new Uint8Array([0x09, 0x00, 0x07, 0xff, 0xff, 0xff]);
/** IEEE 802.2 LLC/SNAP header for AppleTalk DDP (OUI 08:00:07, PID 0x809B). */
const SNAP_DDP = new Uint8Array([0xaa, 0xaa, 0x03, 0x08, 0x00, 0x07, 0x80, 0x9b]);
/** IEEE 802.2 LLC/SNAP header for AARP (OUI 00:00:00, PID 0x80F3). */
const SNAP_AARP = new Uint8Array([0xaa, 0xaa, 0x03, 0x00, 0x00, 0x00, 0x80, 0xf3]);

/**
 * Checks whether WebSerial is supported using either an injected mock provider
 * or the browser's `navigator.serial`.
 * @param {object|null|undefined} [serialProvider]
 * @returns {boolean}
 */
export function isWebSerialSupported(serialProvider = undefined) {
  const provider = serialProvider !== undefined
    ? serialProvider
    : (typeof navigator !== 'undefined' && 'serial' in navigator ? navigator.serial : null);
  return Boolean(provider && typeof provider.requestPort === 'function');
}

// MARK: - SDLC / HDLC LocalTalk CRC-16 FCS (Inside AppleTalk Appendix B pp. B-20..B-22)

/** Expected reflected CRC register residue after feeding frame + 2 trailing FCS bytes. */
export const LOCALTALK_FCS_VALID_RESIDUE = 0xF0B8;

/** Precomputed 256-entry reflected CRC-16 lookup table for `x^16 + x^12 + x^5 + 1` (`0x8408`). */
const FCS_TABLE = (() => {
  const lut = new Uint16Array(256);
  for (let i = 0; i < 256; i++) {
    let crc = i;
    for (let bit = 0; bit < 8; bit++) {
      crc = (crc & 0x0001) !== 0 ? ((crc >>> 1) ^ 0x8408) : (crc >>> 1);
    }
    lut[i] = crc & 0xFFFF;
  }
  return lut;
})();

/**
 * Computes the inverted 16-bit SDLC/LocalTalk FCS over `bytes` (without trailing FCS).
 * Wire byte order is little-endian: `[fcs & 0xFF, (fcs >>> 8) & 0xFF]`.
 * @param {Uint8Array} bytes
 * @returns {number}
 */
export function computeLocalTalkFCS(bytes) {
  let reg = 0xFFFF;
  for (let i = 0; i < bytes.length; i++) {
    reg = (FCS_TABLE[(reg ^ bytes[i]) & 0xFF] ^ (reg >>> 8)) & 0xFFFF;
  }
  return (reg ^ 0xFFFF) & 0xFFFF;
}

/**
 * Verifies a complete LLAP frame including its 2 trailing little-endian SDLC FCS bytes
 * against the standard `0xF0B8` residue.
 * @param {Uint8Array} frameWithFCS
 * @returns {boolean}
 */
export function verifyLocalTalkFCS(frameWithFCS) {
  if (!frameWithFCS || frameWithFCS.length < LLAP_MIN_FRAME_WITH_FCS) return false;
  let reg = 0xFFFF;
  for (let i = 0; i < frameWithFCS.length; i++) {
    reg = (FCS_TABLE[(reg ^ frameWithFCS[i]) & 0xFF] ^ (reg >>> 8)) & 0xFFFF;
  }
  return reg === LOCALTALK_FCS_VALID_RESIDUE;
}

// MARK: - TashTalk UART Command Encoders & Streaming RX Decoder

/**
 * Encodes the 1024-byte `0x00` NOP sequence returning TashTalk to command state.
 * @returns {Uint8Array}
 */
export function encodeTashTalkReset() {
  return new Uint8Array(TASHTALK_RESET_NOP_COUNT); // zero-filled
}

/**
 * Encodes command `0x02` (Set Node IDs) with a 32-byte LSB-first 256-bit bitmap.
 * Per `protocol.md`, bits 0 and 255 are invalid LocalTalk node IDs and are always clear.
 * @param {Iterable<number>} nodeIds
 * @returns {Uint8Array}
 */
export function encodeTashTalkSetNodeIDs(nodeIds = []) {
  const out = new Uint8Array(33);
  out[0] = TASHTALK_CMD_SET_NODE_IDS;
  for (const rawId of nodeIds) {
    const id = Number(rawId) | 0;
    if (id >= 1 && id <= 254) {
      out[1 + (id >>> 3)] |= (1 << (id & 7));
    }
  }
  return out;
}

/**
 * Validates and encodes an LLAP frame with its 2-byte SDLC FCS appended.
 * @param {{ destinationNode: number, sourceNode: number, lapType: number, payload?: Uint8Array }} frame
 * @returns {Uint8Array}
 */
export function encodeLLAPWithFCS(frame) {
  const dst = frame.destinationNode & 0xFF;
  const src = frame.sourceNode & 0xFF;
  const lapType = frame.lapType & 0xFF;
  const payload = frame.payload instanceof Uint8Array
    ? frame.payload
    : (frame.payload ? new Uint8Array(frame.payload) : new Uint8Array(0));
  const isControl = (lapType & 0x80) !== 0;

  if (isControl) {
    if (payload.length !== 0) {
      throw new Error(`LLAP control frame must have 0 payload bytes (got ${payload.length})`);
    }
  } else {
    if (payload.length < 2 || payload.length > LLAP_MAX_PAYLOAD) {
      throw new Error(`LLAP data frame payload must be 2..600 bytes (got ${payload.length})`);
    }
    const declaredLen = ((payload[0] & 0x03) << 8) | payload[1];
    if (declaredLen !== payload.length) {
      throw new Error(`LLAP data length field (${declaredLen}) != payload length (${payload.length})`);
    }
  }

  const raw = new Uint8Array(LLAP_HEADER_SIZE + payload.length);
  raw[0] = dst;
  raw[1] = src;
  raw[2] = lapType;
  if (payload.length > 0) raw.set(payload, LLAP_HEADER_SIZE);

  const fcs = computeLocalTalkFCS(raw);
  const withFCS = new Uint8Array(raw.length + LLAP_FCS_SIZE);
  withFCS.set(raw, 0);
  withFCS[raw.length] = fcs & 0xFF;
  withFCS[raw.length + 1] = (fcs >>> 8) & 0xFF;
  return withFCS;
}

/**
 * Encodes a Host -> TashTalk `0x01` Transmit Frame command: `[0x01][LLAP][2B FCS]`.
 * @param {{ destinationNode: number, sourceNode: number, lapType: number, payload?: Uint8Array }} frame
 * @returns {Uint8Array}
 */
export function encodeTashTalkTransmit(frame) {
  const withFCS = encodeLLAPWithFCS(frame);
  const out = new Uint8Array(1 + withFCS.length);
  out[0] = TASHTALK_CMD_TRANSMIT_FRAME;
  out.set(withFCS, 1);
  return out;
}

/**
 * Encodes an LLAP frame into TashTalk -> Host escaped UART bytes (`0x00` -> `0x00 0xFF`,
 * terminated by `0x00 0xFD`), matching `TashTalkFrameCodec.encodeEscapedRXFrame`.
 * @param {{ destinationNode: number, sourceNode: number, lapType: number, payload?: Uint8Array }} frame
 * @param {number} [terminator=TASHTALK_ESC_FRAME_DONE]
 * @returns {Uint8Array}
 */
export function encodeTashTalkEscapedRX(frame, terminator = TASHTALK_ESC_FRAME_DONE) {
  const withFCS = encodeLLAPWithFCS(frame);
  const buf = [];
  for (let i = 0; i < withFCS.length; i++) {
    const b = withFCS[i];
    if (b === TASHTALK_ESC_PREFIX) {
      buf.push(TASHTALK_ESC_PREFIX, TASHTALK_ESC_LITERAL_ZERO);
    } else {
      buf.push(b);
    }
  }
  buf.push(TASHTALK_ESC_PREFIX, terminator & 0xFF);
  return new Uint8Array(buf);
}

/**
 * Streaming TashTalk -> Host UART RX unescaping & SDLC FCS verification state machine
 * (matching `TashTalkFrameCodec.RXDecoder` in `TashTalkWire.swift`).
 */
export class TashTalkRXDecoder {
  constructor() {
    this.maxBufferedBytes = 1024;
    /** @type {number[]} */
    this.buffer = [];
    this.crc = 0xFFFF;
    this.inEscape = false;
    this.overflowed = false;
    this.framesReceived = 0;
    this.crcErrors = 0;
    this.framingErrors = 0;
    this.abortedFrames = 0;
  }

  reset() {
    this.buffer.length = 0;
    this.crc = 0xFFFF;
    this.inEscape = false;
    this.overflowed = false;
  }

  _resetFrame() {
    this.buffer.length = 0;
    this.crc = 0xFFFF;
    this.overflowed = false;
  }

  _appendByte(b) {
    if (this.buffer.length < this.maxBufferedBytes) {
      this.buffer.push(b);
      this.crc = (FCS_TABLE[(this.crc ^ b) & 0xFF] ^ (this.crc >>> 8)) & 0xFFFF;
    } else {
      this.overflowed = true;
    }
  }

  /**
   * Feeds an arbitrary chunk of TashTalk UART bytes and returns decoded events.
   * @param {Uint8Array} chunk
   * @returns {Array<{ type: 'frame', frame: { destinationNode: number, sourceNode: number, lapType: number, payload: Uint8Array } } | { type: 'crcError' | 'framingError' | 'frameAborted' }>}
   */
  feed(chunk) {
    const events = [];
    for (let i = 0; i < chunk.length; i++) {
      const byte = chunk[i];
      if (this.inEscape) {
        this.inEscape = false;
        if (byte === TASHTALK_ESC_LITERAL_ZERO) {
          // 0x00 0xFF -> literal 0x00 data byte
          this._appendByte(0x00);
        } else if (byte === TASHTALK_ESC_FRAME_DONE) {
          // 0x00 0xFD -> Frame Done; verify length and SDLC FCS residue 0xF0B8
          const len = this.buffer.length;
          if (!this.overflowed
              && len >= LLAP_MIN_FRAME_WITH_FCS
              && len <= LLAP_MAX_FRAME_WITH_FCS
              && this.crc === LOCALTALK_FCS_VALID_RESIDUE) {
            const dst = this.buffer[0];
            const src = this.buffer[1];
            const lapType = this.buffer[2];
            const payloadLen = len - LLAP_HEADER_SIZE - LLAP_FCS_SIZE;
            const isControl = (lapType & 0x80) !== 0;
            const validShape = isControl ? (payloadLen === 0) : (payloadLen >= 2);
            if (validShape) {
              const payload = new Uint8Array(this.buffer.slice(LLAP_HEADER_SIZE, len - LLAP_FCS_SIZE));
              this.framesReceived++;
              events.push({
                type: 'frame',
                frame: { destinationNode: dst, sourceNode: src, lapType, payload },
              });
            } else {
              this.crcErrors++;
              events.push({ type: 'crcError' });
            }
          } else {
            this.crcErrors++;
            events.push({ type: 'crcError' });
          }
          this._resetFrame();
        } else if (byte === TASHTALK_ESC_FRAMING_ERROR) {
          this.framingErrors++;
          events.push({ type: 'framingError' });
          this._resetFrame();
        } else if (byte === TASHTALK_ESC_FRAME_ABORTED) {
          this.abortedFrames++;
          events.push({ type: 'frameAborted' });
          this._resetFrame();
        } else if (byte === TASHTALK_ESC_CRC_FAILED) {
          this.crcErrors++;
          events.push({ type: 'crcError' });
          this._resetFrame();
        }
      } else if (byte === TASHTALK_ESC_PREFIX) {
        this.inEscape = true;
      } else {
        this._appendByte(byte);
      }
    }
    return events;
  }
}

// MARK: - LLAP <-> EtherTalk Phase 2 Bridge (`l2-switch.mjs` integration)

/**
 * Generates a deterministic locally administered unicast Ethernet MAC for a
 * physical LocalTalk node ID (`02:54:54:00:00:<node>`, ASCII "TT").
 * @param {number} node
 * @returns {Uint8Array}
 */
export function syntheticLocalTalkMac(node) {
  return new Uint8Array([0x02, 0x54, 0x54, 0x00, 0x00, node & 0xFF]);
}

function buildEtherTalkSNAPFrame(dstMac, srcMac, snapHeader, payload) {
  const llcLen = snapHeader.length + payload.length;
  const rawLen = 14 + llcLen;
  const frameLen = Math.max(60, rawLen);
  const out = new Uint8Array(frameLen);
  out.set(dstMac, 0);
  out.set(srcMac, 6);
  out[12] = (llcLen >>> 8) & 0xFF;
  out[13] = llcLen & 0xFF;
  out.set(snapHeader, 14);
  out.set(payload, 22);
  return out;
}

/**
 * Pure-JS LLAP <-> EtherTalk Phase 2 bridge connecting a physical TashTalk
 * LocalTalk bus directly onto `L2EthernetSwitch`:
 * - Translates LLAP Short DDP (`0x01`) and Long DDP (`0x02`) into IEEE 802.3
 *   LLC/SNAP EtherTalk Phase 2 DDP (`OUI 08:00:07, PID 0x809B`).
 * - Responds to EtherTalk AARP Probes/Requests (`OUI 00:00:00, PID 0x80F3`) on
 *   behalf of observed physical LocalTalk nodes using synthetic MAC `02:54:54:00:00:<node>`.
 * - Translates inbound EtherTalk Phase 2 DDP frames from `L2EthernetSwitch` into
 *   LLAP Long DDP (`0x02`) frames and tracks virtual LAN node IDs for TashTalk's
 *   `0x02` Set Node IDs bitmap so hardware firmware answers LocalTalk RTS/ENQ.
 */
export class TashTalkEtherTalkBridge {
  /**
   * @param {object} options
   * @param {number} [options.defaultNetwork=0xFF00] Startup/cable network used when upgrading Short DDP
   * @param {(frame: Uint8Array) => void} options.sendEtherTalk Callback injecting an Ethernet frame into `L2EthernetSwitch`
   * @param {(llapFrame: { destinationNode: number, sourceNode: number, lapType: number, payload: Uint8Array }) => void} options.sendLLAP Callback transmitting an LLAP frame to TashTalk
   * @param {(nodeIds: Set<number>) => void} [options.onBitmapChange] Callback when claimed EtherTalk node IDs change
   */
  constructor({ defaultNetwork = 0xFF00, sendEtherTalk, sendLLAP, onBitmapChange = null }) {
    this.bridgeNetwork = defaultNetwork & 0xFFFF;
    this.sendEtherTalk = sendEtherTalk;
    this.sendLLAP = sendLLAP;
    this.onBitmapChange = onBitmapChange;

    /** Physical LocalTalk nodes observed from TashTalk: node -> { net, mac } */
    this.localTalkNodes = new Map();
    /** Virtual LAN EtherTalk nodes learned from `L2EthernetSwitch`: node -> { net, mac } */
    this.etherTalkNodes = new Map();
    /** Node IDs currently claimed in TashTalk's 256-bit `0x02` bitmap */
    this.claimedEtherTalkNodes = new Set();

    this.framesFromLocalTalk = 0;
    this.framesToLocalTalk = 0;
  }

  _noteLocalTalkNode(node, net) {
    if (node < 1 || node > 254) return;
    const effectiveNet = net && net !== 0 ? net : this.bridgeNetwork;
    this.localTalkNodes.set(node, { net: effectiveNet, mac: syntheticLocalTalkMac(node) });
    // Never claim a physical LocalTalk Mac's node ID in TashTalk's bitmap.
    if (this.claimedEtherTalkNodes.delete(node)) {
      this.onBitmapChange?.(new Set(this.claimedEtherTalkNodes));
    }
  }

  /**
   * Learns the cable's own network number, which Short DDP packets from LocalTalk lack.
   *
   * Only AARP and RTMP name it: AARP never leaves a cable (*Inside AppleTalk, 2nd Ed.*, Ch. 2), and
   * a router sends RTMP data packets from its address on the cable (Ch. 5). Any other packet may
   * come from another network through a router or a peer.
   */
  _noteCableNetwork(net, srcMac) {
    // Our own synthetic LocalTalk MACs only repeat what we have told them.
    if (srcMac[0] === 0x02 && srcMac[1] === 0x54 && srcMac[2] === 0x54) return;
    if (net !== 0) this.bridgeNetwork = net;
  }

  /**
   * The physical LocalTalk Mac with this address. An AppleTalk node is known by its network and node number
   * together (*Inside AppleTalk, 2nd Ed.*, Ch. 4): another network can have the same node number.
   */
  _localTalkNode(net, node) {
    const known = this.localTalkNodes.get(node);
    return known && (net === 0 || net === known.net || net === this.bridgeNetwork) ? known : null;
  }

  _noteEtherTalkNode(node, net, srcMac) {
    if (node < 1 || node > 254) return;
    // Ignore frames sourced by our own synthetic LocalTalk MACs.
    if (srcMac[0] === 0x02 && srcMac[1] === 0x54 && srcMac[2] === 0x54) return;
    this.etherTalkNodes.set(node, { net: net || this.bridgeNetwork, mac: srcMac.slice(0, 6) });
    if (!this.localTalkNodes.has(node) && !this.claimedEtherTalkNodes.has(node)) {
      this.claimedEtherTalkNodes.add(node);
      this.onBitmapChange?.(new Set(this.claimedEtherTalkNodes));
    }
  }

  /**
   * Handles one verified LLAP frame received from TashTalk and forwards DDP traffic
   * onto `L2EthernetSwitch` as EtherTalk Phase 2.
   * @param {{ destinationNode: number, sourceNode: number, lapType: number, payload: Uint8Array }} llap
   * @returns {boolean} True if forwarded to EtherTalk
   */
  handleLLAPFromTashTalk(llap) {
    if (!llap) return false;
    if (llap.lapType !== LLAP_TYPE_DDP_SHORT && llap.lapType !== LLAP_TYPE_DDP_LONG) {
      return false;
    }

    let longDDP;
    let srcNet = this.bridgeNetwork;
    let dstNet = this.bridgeNetwork;
    let srcNode = llap.sourceNode & 0xFF;
    let dstNode = llap.destinationNode & 0xFF;

    if (llap.lapType === LLAP_TYPE_DDP_SHORT) {
      // Short DDP header (5 bytes, Inside AppleTalk Ch. 4 p. 4-14):
      // [0..1]: 10-bit length, [2]: dstSocket, [3]: srcSocket, [4]: ddpType, [5..]: data
      if (llap.payload.length < 5) return false;
      const ddpLen = ((llap.payload[0] & 0x03) << 8) | llap.payload[1];
      if (ddpLen < 5 || ddpLen > llap.payload.length) return false;
      const dataLen = ddpLen - 5;
      const longLen = 13 + dataLen;
      longDDP = new Uint8Array(longLen);
      longDDP[0] = (longLen >>> 8) & 0x03;
      longDDP[1] = longLen & 0xFF;
      // Checksum = 0 (uncomputed)
      longDDP[2] = 0x00;
      longDDP[3] = 0x00;
      longDDP[4] = (dstNet >>> 8) & 0xFF;
      longDDP[5] = dstNet & 0xFF;
      longDDP[6] = (srcNet >>> 8) & 0xFF;
      longDDP[7] = srcNet & 0xFF;
      longDDP[8] = dstNode;
      longDDP[9] = srcNode;
      longDDP[10] = llap.payload[2]; // dstSocket
      longDDP[11] = llap.payload[3]; // srcSocket
      longDDP[12] = llap.payload[4]; // ddpType
      if (dataLen > 0) {
        longDDP.set(llap.payload.subarray(5, 5 + dataLen), 13);
      }
    } else {
      // Long DDP header (13 bytes, Inside AppleTalk Ch. 4 p. 4-16)
      if (llap.payload.length < 13) return false;
      const ddpLen = ((llap.payload[0] & 0x03) << 8) | llap.payload[1];
      if (ddpLen < 13 || ddpLen > llap.payload.length) return false;
      longDDP = llap.payload.slice(0, ddpLen);
      dstNet = (longDDP[4] << 8) | longDDP[5];
      srcNet = (longDDP[6] << 8) | longDDP[7];
      dstNode = longDDP[8];
      srcNode = longDDP[9];
      if (srcNet === 0) {
        srcNet = this.bridgeNetwork;
        longDDP[6] = (srcNet >>> 8) & 0xFF;
        longDDP[7] = srcNet & 0xFF;
        // Clear checksum after rewriting network field.
        longDDP[2] = 0x00;
        longDDP[3] = 0x00;
      }
      if (dstNet === 0) {
        dstNet = this.bridgeNetwork;
        longDDP[4] = (dstNet >>> 8) & 0xFF;
        longDDP[5] = dstNet & 0xFF;
        longDDP[2] = 0x00;
        longDDP[3] = 0x00;
      }
    }

    this._noteLocalTalkNode(srcNode, srcNet);
    const srcMac = syntheticLocalTalkMac(srcNode);
    const knownDst = dstNode !== 0xFF ? this.etherTalkNodes.get(dstNode) : null;
    const dstMac = knownDst?.net === dstNet ? knownDst.mac : ETHERTALK_BROADCAST_MAC;

    const ethFrame = buildEtherTalkSNAPFrame(dstMac, srcMac, SNAP_DDP, longDDP);
    this.framesFromLocalTalk++;
    this.sendEtherTalk(ethFrame);
    return true;
  }

  /**
   * Handles one EtherTalk Phase 2 Ethernet frame arriving from `L2EthernetSwitch`:
   * - Learns EtherTalk nodes from AARP/DDP and replies to AARP requests for known
   *   physical LocalTalk nodes.
   * - Translates EtherTalk DDP frames into LLAP Long DDP frames sent via TashTalk.
   * @param {Uint8Array} ethFrame
   * @returns {boolean} True if translated and transmitted to TashTalk (or answered via AARP)
   */
  handleEtherTalkFromSwitch(ethFrame) {
    if (!(ethFrame instanceof Uint8Array) || ethFrame.length < 22) return false;
    const lenOrType = (ethFrame[12] << 8) | ethFrame[13];
    if (lenOrType > 1500) return false;
    if (ethFrame[14] !== 0xaa || ethFrame[15] !== 0xaa || ethFrame[16] !== 0x03) return false;

    const srcMac = ethFrame.subarray(6, 12);
    const oui0 = ethFrame[17];
    const oui1 = ethFrame[18];
    const oui2 = ethFrame[19];
    const pid = (ethFrame[20] << 8) | ethFrame[21];

    // 1. AARP over SNAP (OUI 00:00:00, PID 0x80F3, 28-byte packet at offset 22..49)
    if (oui0 === 0x00 && oui1 === 0x00 && oui2 === 0x00 && pid === 0x80f3) {
      if (ethFrame.length < 50) return false;
      const func = (ethFrame[28] << 8) | ethFrame[29];
      const srcProtoNet = (ethFrame[37] << 8) | ethFrame[38];
      const srcProtoNode = ethFrame[39];
      const dstProtoNet = (ethFrame[47] << 8) | ethFrame[48];
      const dstProtoNode = ethFrame[49];

      // Learn EtherTalk peer from AARP Request (1) or Response (2) (not unconfirmed Probe).
      if (func === 1 || func === 2) {
        // Without a router, each Mac on EtherTalk picks its own network in the startup range (Ch. 4). Moving the
        // LocalTalk Mac with the same node number to that network would give both the same address.
        if (!this.localTalkNodes.has(srcProtoNode)) this._noteCableNetwork(srcProtoNet, srcMac);
        this._noteEtherTalkNode(srcProtoNode, srcProtoNet, srcMac);
      }

      // Proxy AARP Response (func=2) for any physical LocalTalk node we know about.
      const lt = func === 1 || func === 3 ? this._localTalkNode(dstProtoNet, dstProtoNode) : null;
      if (lt) {
        const aarpReply = new Uint8Array(28);
        aarpReply.set([0x00, 0x01, 0x80, 0x9b, 0x06, 0x04, 0x00, 0x02], 0); // hw=1, proto=0x809B, hlen=6, plen=4, func=2 (Response)
        aarpReply.set(lt.mac, 8);
        aarpReply[14] = 0x00;
        aarpReply[15] = (dstProtoNet >>> 8) & 0xFF;
        aarpReply[16] = dstProtoNet & 0xFF;
        aarpReply[17] = dstProtoNode & 0xFF;
        aarpReply.set(srcMac, 18);
        aarpReply[24] = 0x00;
        aarpReply[25] = (srcProtoNet >>> 8) & 0xFF;
        aarpReply[26] = srcProtoNet & 0xFF;
        aarpReply[27] = srcProtoNode & 0xFF;
        const replyFrame = buildEtherTalkSNAPFrame(srcMac, lt.mac, SNAP_AARP, aarpReply);
        this.sendEtherTalk(replyFrame);
        return true;
      }
      return false;
    }

    // 2. EtherTalk Phase 2 DDP over SNAP (OUI 08:00:07, PID 0x809B)
    if (oui0 === 0x08 && oui1 === 0x00 && oui2 === 0x07 && pid === 0x809b) {
      const payloadAvail = Math.min(lenOrType - 8, ethFrame.length - 22);
      if (payloadAvail < 13) return false;
      const ddpStart = 22;
      const ddpLen = ((ethFrame[ddpStart] & 0x03) << 8) | ethFrame[ddpStart + 1];
      if (ddpLen < 13 || ddpLen > payloadAvail || ddpLen > LLAP_MAX_PAYLOAD) return false;

      const longDDP = ethFrame.slice(ddpStart, ddpStart + ddpLen);
      const srcNet = (longDDP[6] << 8) | longDDP[7];
      const dstNode = longDDP[8];
      const srcNode = longDDP[9];

      // RTMP data packet: DDP type 1 between the RTMP sockets (Inside AppleTalk, 2nd Ed., Ch. 5).
      if (longDDP[12] === 1 && longDDP[10] === 1 && longDDP[11] === 1) {
        this._noteCableNetwork(srcNet, srcMac);
      }
      this._noteEtherTalkNode(srcNode, srcNet, srcMac);

      // Don't loop packets sourced by a physical LocalTalk node back onto LocalTalk.
      if (this._localTalkNode(srcNet, srcNode)) return false;

      const llap = {
        destinationNode: dstNode,
        sourceNode: srcNode,
        lapType: LLAP_TYPE_DDP_LONG,
        payload: longDDP,
      };
      this.framesToLocalTalk++;
      this.sendLLAP(llap);
      return true;
    }

    return false;
  }
}

// MARK: - Managed WebSerial Port Session (Clean Read/Write & Unplug Teardown)

function describeSerialPort(port, fallbackLabel) {
  try {
    const info = typeof port?.getInfo === 'function' ? port.getInfo() : null;
    if (info && (info.usbVendorId !== undefined || info.usbProductId !== undefined)) {
      const vid = Number(info.usbVendorId || 0).toString(16).padStart(4, '0');
      const pid = Number(info.usbProductId || 0).toString(16).padStart(4, '0');
      return `${fallbackLabel} (USB ${vid}:${pid})`;
    }
  } catch {}
  return fallbackLabel;
}

/** How long a new adapter may take to accept the first bytes. */
const FIRST_WRITE_LIMIT_MS = 3000;
/** How long closing waits for bytes that are still being sent, and for the port itself. */
const CLOSE_LIMIT_MS = 1000;

/** Waits for `promise`, but at most `ms`. Resolves to whether it ended in time. */
async function endsWithin(promise, ms) {
  let timer;
  try {
    return await Promise.race([
      promise.then(() => true),
      new Promise((resolve) => { timer = setTimeout(resolve, ms, false); }),
    ]);
  } finally {
    clearTimeout(timer);
  }
}

class ManagedSerialPort {
  constructor({
    mode,
    serialProvider,
    port,
    baudRate,
    hardwareFlowControl,
    onData,
    onDisconnect,
  }) {
    this.mode = mode;
    this.serialProvider = serialProvider;
    this.port = port;
    this.baudRate = baudRate;
    this.hardwareFlowControl = hardwareFlowControl;
    this.onData = onData;
    this.onDisconnect = onDisconnect;

    this.label = describeSerialPort(port, mode === 'tashtalk' ? 'TashTalk WebSerial' : 'WebSerial Modem');
    this.isOpen = false;
    this.isClosing = false;
    this.reader = null;
    this.writer = null;
    this.readPromise = null;
    this.writeQueue = Promise.resolve();
    this.rxBytes = 0;
    this.txBytes = 0;
    this.lineErrors = 0;

    this._onSerialDisconnect = (ev) => {
      const disconnectedPort = ev?.target || ev?.port;
      if (!disconnectedPort || disconnectedPort === this.port) {
        void this.close('USB serial device disconnected.');
      }
    };
  }

  async open() {
    const openOpts = {
      baudRate: this.baudRate,
      dataBits: 8,
      stopBits: 1,
      parity: 'none',
      flowControl: this.hardwareFlowControl ? 'hardware' : 'none',
    };
    await this.port.open(openOpts);
    this.isOpen = true;
    this.isClosing = false;

    this.serialProvider?.addEventListener?.('disconnect', this._onSerialDisconnect);
    this.port?.addEventListener?.('disconnect', this._onSerialDisconnect);

    if (this.port.writable) {
      this.writer = this.port.writable.getWriter();
    }
    if (this.port.readable) {
      this.reader = this.port.readable.getReader();
      this.readPromise = this._runReadLoop();
    }
  }

  async _runReadLoop() {
    let reason = 'Serial stream closed.';
    try {
      while (!this.isClosing && this.reader) {
        let result;
        try {
          result = await this.reader.read();
        } catch (err) {
          // After a line error (framing, parity, break, overrun) the port stays open and has a new
          // stream; after a fatal error `readable` is null (Web Serial API, §4.4 "readable").
          try { this.reader?.releaseLock(); } catch {}
          if (this.isClosing || !this.port.readable) throw err;
          this.lineErrors++;
          this.reader = this.port.readable.getReader();
          continue;
        }
        const { value, done } = result;
        if (done) break;
        if (value && value.byteLength > 0) {
          const bytes = value instanceof Uint8Array
            ? value
            : new Uint8Array(value.buffer, value.byteOffset, value.byteLength);
          this.rxBytes += bytes.byteLength;
          this.onData?.(bytes);
        }
      }
    } catch (err) {
      if (!this.isClosing) {
        reason = err?.message ? `Serial read error: ${err.message}` : 'Serial device unplugged.';
      }
    } finally {
      if (!this.isClosing) {
        await this.close(reason);
      }
    }
  }

  write(bytes) {
    if (!this.isOpen || this.isClosing || !this.writer) {
      return Promise.resolve(false);
    }
    const copy = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes);
    if (copy.byteLength === 0) return Promise.resolve(true);

    const task = this.writeQueue.then(async () => {
      if (!this.isOpen || this.isClosing || !this.writer) return false;
      await this.writer.write(copy);
      this.txBytes += copy.byteLength;
      return true;
    });
    // Keep queue alive after a transient write failure; caller sees the rejection if desired.
    this.writeQueue = task.catch(() => false);
    return task;
  }

  /**
   * Sends the first bytes. With hardware flow control nothing leaves until the device raises CTS,
   * which the wrong adapter, or one without power, never does.
   */
  async writeFirst(bytes) {
    if (await endsWithin(this.write(bytes), FIRST_WRITE_LIMIT_MS)) return;
    throw new Error(
      `${this.label} does not accept data. Check that it is the right adapter and that it has power.`,
    );
  }

  async close(reason = 'Closed') {
    if (this.isClosing) return;
    this.isClosing = true;
    const wasOpen = this.isOpen;
    this.isOpen = false;

    try { this.serialProvider?.removeEventListener?.('disconnect', this._onSerialDisconnect); } catch {}
    try { this.port?.removeEventListener?.('disconnect', this._onSerialDisconnect); } catch {}

    const reader = this.reader;
    this.reader = null;
    if (reader) {
      try { await reader.cancel(); } catch {}
      try { reader.releaseLock(); } catch {}
    }

    const writer = this.writer;
    this.writer = null;
    if (writer) {
      // Closing waits for what is still being sent, which may never end. Aborting drops it (Web
      // Serial API, §4.5 "writable").
      try {
        if (!await endsWithin(writer.close(), CLOSE_LIMIT_MS)) {
          await endsWithin(writer.abort(), CLOSE_LIMIT_MS);
        }
      } catch {}
      try { writer.releaseLock(); } catch {}
    }

    try { await endsWithin(Promise.resolve(this.port?.close?.()), CLOSE_LIMIT_MS); } catch {}

    if (wasOpen) {
      try { this.onDisconnect?.(reason); } catch {}
    }
  }
}

// MARK: - Unified WebSerialBridge (ARAP Dial-In + TashTalk Hardware LocalTalk)

/**
 * Coordinates both WebSerial hardware modes for AfterTalk in the browser:
 * - `arap`: raw bidirectional async byte stream to/from WASI `ARAPServer`
 * - `tashtalk`: TashTalk UART framing + LLAP <-> EtherTalk Phase 2 bridge onto `L2EthernetSwitch`
 */
export class WebSerialBridge {
  /**
   * @param {object} [options]
   * @param {object|null} [options.serialProvider] Optional mockable `navigator.serial` provider
   * @param {(bytes: Uint8Array) => void} [options.onArapRx] Invoked with raw bytes received from ARAP modem
   * @param {(reason: string) => void} [options.onArapDisconnect] Invoked when ARAP port closes/unplugs
   * @param {object|null} [options.ethSwitch] Shared `L2EthernetSwitch` instance for TashTalk bridging
   * @param {string} [options.tashTalkPortId='tashtalk-webserial'] Switch port ID for TashTalk bridge
   * @param {(status: object) => void} [options.onStateChange] Invoked whenever port open/close/byte state updates
   */
  constructor(options = {}) {
    this._injectedProvider = options.serialProvider !== undefined ? options.serialProvider : undefined;
    this.onArapRx = options.onArapRx || null;
    this.onArapDisconnect = options.onArapDisconnect || null;
    this.ethSwitch = options.ethSwitch || null;
    this.tashTalkPortId = options.tashTalkPortId || 'tashtalk-webserial';
    this.onStateChange = options.onStateChange || null;

    this._lastArapPort = null;
    this._arapClosing = null;
    this.arapSession = null;
    this.tashTalkSession = null;
    this.tashTalkDecoder = new TashTalkRXDecoder();
    this.tashTalkBridge = null;
    this._detachSwitch = null;

    // Cumulative counters persisted across reopens for diagnostics
    this._arapRxBytesClosed = 0;
    this._arapTxBytesClosed = 0;
    this._tashTalkRxBytesClosed = 0;
    this._tashTalkTxBytesClosed = 0;
    this._tashTalkFramesRxClosed = 0;
    this._tashTalkFramesTxClosed = 0;
  }

  _resolveProvider() {
    if (this._injectedProvider !== undefined) return this._injectedProvider;
    return (typeof navigator !== 'undefined' && 'serial' in navigator) ? navigator.serial : null;
  }

  isSupported() {
    return isWebSerialSupported(this._resolveProvider());
  }

  _emitState() {
    this.onStateChange?.(this.getStatus());
  }

  // MARK: ARAP Dial-In Modem Mode

  /**
   * Requests (or uses an injected) WebSerial port and opens it for ARAP Dial-In.
   * @param {object} [options]
   * @param {number} [options.baudRate=57600]
   * @param {boolean} [options.hardwareFlowControl=true]
   * @param {object|null} [options.port=null] Optional pre-selected `SerialPort`
   * @param {boolean} [options.again=false] Takes the port that was open last, without asking the user
   * @param {Array} [options.filters] Optional WebSerial USB filters
   */
  async openArap({
    baudRate = ARAP_DEFAULT_BAUD_RATE,
    hardwareFlowControl = true,
    port = null,
    again = false,
    filters = [],
  } = {}) {
    if (again) {
      port = this._lastArapPort;
      if (!port) throw new Error('No serial port was open before.');
    }
    const provider = this._resolveProvider();
    if (!port && !isWebSerialSupported(provider)) {
      throw new Error('Dial-In over WebSerial requires a Chromium-based browser (Chrome, Edge, Brave).');
    }

    await this.closeArap('Reopening serial port', { quietly: true });
    // A port that is still closing can't be opened.
    await this._arapClosing;

    const chosenPort = port || await provider.requestPort(filters.length > 0 ? { filters } : {});
    this._lastArapPort = chosenPort;
    const session = new ManagedSerialPort({
      mode: 'arap',
      serialProvider: provider,
      port: chosenPort,
      baudRate: Number(baudRate) || ARAP_DEFAULT_BAUD_RATE,
      hardwareFlowControl: Boolean(hardwareFlowControl),
      onData: (bytes) => {
        this.onArapRx?.(bytes);
        this._emitState();
      },
      onDisconnect: (reason) => {
        if (!session._accounted) {
          session._accounted = true;
          this._arapRxBytesClosed += session.rxBytes;
          this._arapTxBytesClosed += session.txBytes;
        }
        if (this.arapSession === session) {
          this.arapSession = null;
        }
        if (!session.closesQuietly) this.onArapDisconnect?.(reason);
        this._emitState();
      },
    });

    this.arapSession = session;
    try {
      await session.open();
    } catch (err) {
      this.arapSession = null;
      await session.close('Open failed');
      throw err;
    }

    this._emitState();
    return {
      label: `${session.label} (${session.baudRate} bps)`,
      baudRate: session.baudRate,
      hardwareFlowControl: session.hardwareFlowControl,
    };
  }

  /**
   * Writes raw outbound bytes from WASI `ARAPServer` to the open ARAP WebSerial port.
   * @param {Uint8Array} bytes
   */
  async writeArap(bytes) {
    if (!this.arapSession?.isOpen) return false;
    const ok = await this.arapSession.write(bytes);
    if (ok) this._emitState();
    return ok;
  }

  /**
   * Closes the active ARAP WebSerial port cleanly without throwing.
   * @param {string} [reason='Closed']
   * @param {boolean} [options.quietly=false] Leaves out `onArapDisconnect`, for a caller that knows. The notice comes
   *   when the port has closed, and would then be taken for the end of the next call.
   */
  async closeArap(reason = 'Closed', { quietly = false } = {}) {
    const session = this.arapSession;
    if (!session) return;
    session.closesQuietly = quietly;
    this.arapSession = null;
    if (!session._accounted) {
      session._accounted = true;
      this._arapRxBytesClosed += session.rxBytes;
      this._arapTxBytesClosed += session.txBytes;
    }
    this._arapClosing = session.close(reason);
    await this._arapClosing;
    this._emitState();
  }

  // MARK: TashTalk / LocalTalk Hardware Bridge Mode

  /**
   * Opens a TashTalk USB-serial LocalTalk adapter (default 1,000,000 bps, 8N1, RTS/CTS),
   * sends the 1024-byte NOP reset + initial empty node bitmap, and attaches an
   * LLAP <-> EtherTalk Phase 2 bridge directly onto `ethSwitch`.
   * @param {object} [options]
   * @param {number} [options.baudRate=1000000]
   * @param {boolean} [options.hardwareFlowControl=true]
   * @param {number} [options.defaultNetwork=0xFF00]
   * @param {object|null} [options.port=null] Optional pre-selected `SerialPort`
   * @param {Array} [options.filters] Optional WebSerial USB filters
   */
  async openTashTalk({
    baudRate = TASHTALK_DEFAULT_BAUD_RATE,
    hardwareFlowControl = true,
    defaultNetwork = 0xFF00,
    port = null,
    filters = [],
  } = {}) {
    const provider = this._resolveProvider();
    if (!port && !isWebSerialSupported(provider)) {
      throw new Error('TashTalk over WebSerial requires a Chromium-based browser (Chrome, Edge, Brave).');
    }

    await this.closeTashTalk('Reopening TashTalk port');

    const chosenPort = port || await provider.requestPort(filters.length > 0 ? { filters } : {});
    this.tashTalkDecoder = new TashTalkRXDecoder();

    const session = new ManagedSerialPort({
      mode: 'tashtalk',
      serialProvider: provider,
      port: chosenPort,
      baudRate: Number(baudRate) || TASHTALK_DEFAULT_BAUD_RATE,
      hardwareFlowControl: Boolean(hardwareFlowControl),
      onData: (chunk) => {
        const events = this.tashTalkDecoder.feed(chunk);
        for (const ev of events) {
          if (ev.type === 'frame') {
            this.tashTalkBridge?.handleLLAPFromTashTalk(ev.frame);
          }
        }
        this._emitState();
      },
      onDisconnect: () => {
        if (this.tashTalkSession === session) {
          this._cleanupTashTalkState(session);
          this._emitState();
        }
      },
    });

    const bridge = new TashTalkEtherTalkBridge({
      defaultNetwork,
      sendEtherTalk: (ethFrame) => {
        this.ethSwitch?.send(this.tashTalkPortId, ethFrame);
      },
      sendLLAP: (llapFrame) => {
        try {
          const cmd = encodeTashTalkTransmit(llapFrame);
          void session.write(cmd);
        } catch {}
      },
      onBitmapChange: (claimedNodes) => {
        const cmd = encodeTashTalkSetNodeIDs(claimedNodes);
        void session.write(cmd);
      },
    });

    this.tashTalkSession = session;
    this.tashTalkBridge = bridge;

    try {
      await session.open();
      // 1. Send 1024x 0x00 NOP resync + empty 0x02 node-ID bitmap per TashTalk protocol.md.
      await session.writeFirst(encodeTashTalkReset());
      await session.writeFirst(encodeTashTalkSetNodeIDs([]));
      // 2. Attach bridge port directly onto `L2EthernetSwitch`.
      if (this.ethSwitch) {
        this._detachSwitch = this.ethSwitch.attach(this.tashTalkPortId, (ethFrame) => {
          bridge.handleEtherTalkFromSwitch(ethFrame);
          this._emitState();
        });
      }
    } catch (err) {
      this._cleanupTashTalkState(session);
      await session.close('Open failed');
      throw err;
    }

    this._emitState();
    return {
      label: `${session.label} (${session.baudRate} bps)`,
      baudRate: session.baudRate,
      hardwareFlowControl: session.hardwareFlowControl,
    };
  }

  _cleanupTashTalkState(session) {
    if (this._detachSwitch) {
      try { this._detachSwitch(); } catch {}
      this._detachSwitch = null;
    }
    if (session) {
      this._tashTalkRxBytesClosed += session.rxBytes;
      this._tashTalkTxBytesClosed += session.txBytes;
    }
    if (this.tashTalkBridge) {
      this._tashTalkFramesRxClosed += this.tashTalkBridge.framesFromLocalTalk;
      this._tashTalkFramesTxClosed += this.tashTalkBridge.framesToLocalTalk;
      this.tashTalkBridge = null;
    }
    this.tashTalkSession = null;
  }

  /**
   * Closes the active TashTalk WebSerial bridge cleanly without throwing.
   * @param {string} [reason='Closed']
   */
  async closeTashTalk(reason = 'Closed') {
    const session = this.tashTalkSession;
    if (!session) return;
    // Best-effort clear 256-bit node-ID bitmap before releasing the port.
    try { await endsWithin(session.write(encodeTashTalkSetNodeIDs([])), CLOSE_LIMIT_MS); } catch {}
    this._cleanupTashTalkState(session);
    await session.close(reason);
    this._emitState();
  }

  /** Closes both ARAP and TashTalk WebSerial ports cleanly. */
  async closeAll() {
    await Promise.all([
      this.closeArap('Shutdown'),
      this.closeTashTalk('Shutdown'),
    ]);
  }

  /** Returns a JSON-safe live status snapshot for diagnostics and WASI sync. */
  getStatus() {
    const arapRxBytes = this._arapRxBytesClosed + (this.arapSession?.rxBytes || 0);
    const arapTxBytes = this._arapTxBytesClosed + (this.arapSession?.txBytes || 0);
    const tashtalkRxBytes = this._tashTalkRxBytesClosed + (this.tashTalkSession?.rxBytes || 0);
    const tashtalkTxBytes = this._tashTalkTxBytesClosed + (this.tashTalkSession?.txBytes || 0);
    const tashtalkFramesRx = this._tashTalkFramesRxClosed + (this.tashTalkBridge?.framesFromLocalTalk || 0);
    const tashtalkFramesTx = this._tashTalkFramesTxClosed + (this.tashTalkBridge?.framesToLocalTalk || 0);
    return {
      supported: this.isSupported(),
      arapPortOpen: Boolean(this.arapSession?.isOpen),
      tashtalkPortOpen: Boolean(this.tashTalkSession?.isOpen),
      arapLabel: this.arapSession?.label || null,
      tashtalkLabel: this.tashTalkSession?.label || null,
      arapBaudRate: this.arapSession?.baudRate || null,
      tashtalkBaudRate: this.tashTalkSession?.baudRate || null,
      arapRxBytes,
      arapTxBytes,
      tashtalkRxBytes,
      tashtalkTxBytes,
      rxBytes: arapRxBytes + tashtalkRxBytes,
      txBytes: arapTxBytes + tashtalkTxBytes,
      tashtalkFramesRx,
      tashtalkFramesTx,
      localTalkNodes: this.tashTalkBridge ? Array.from(this.tashTalkBridge.localTalkNodes.keys()) : [],
      etherTalkNodes: this.tashTalkBridge ? Array.from(this.tashTalkBridge.etherTalkNodes.keys()) : [],
    };
  }
}
