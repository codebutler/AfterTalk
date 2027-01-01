// MNP4Framing.swift
// ARAPServer
//
// Pure-Swift, WASI-safe Apple AR2 / MNP4 asynchronous octet-oriented framing,
// CRC-16-IBM frame check sequence, Link Protocol Data Unit (LPDU) codec
// (LR, LD, LT 0x04/0x84, LA, LN, LNA), and reliable 3-way link state machine.
//
// Authoritative Specifications & Verified Binary Citations:
// - Apple Open Transport Remote Access 3.1.3 (`OpenTpt Remote Access`, resource
//   `cd10` #10 `OTLib$AR2`, `OTLib_AR2.pef`, PowerPC PEF, SHA-256 `990e8cf5...`):
//   - TX async framer: `FUN_100004f4` (`0x100004f4..0x10000738`) — `0x01 0x1B 0x02`
//     (`SOH ESC STX`), escape `0x1B` -> `0x1B 0x1B`, end `0x1B 0x03` (`ESC ETX`),
//     unstuffed 2-byte LSB-first CRC-16-IBM (`0xA001`) over unstuffed LPDU + `0x03`.
//   - CRC-16-IBM nibble tables: `FUN_10001060`, `PackedData + 0x338` / `+0x358`.
//   - Role & asymmetric `LT` type bit: `FUN_100000c0`, `FUN_100020ec` — Originator
//     (Client, `+0xa1 != 0`) transmits `0x84` and accepts `0x04`; Answerer
//     (Server, `+0xa1 == 0`) transmits `0x04` and accepts `0x84`.
//   - `LR` TLV parser/builder: `FUN_100018cc`, `FUN_100033bc` (TLV 4 LE16,
//     TLV 8 bit 1 fixed headers, omitting TLV 9 & TLV 14 disables V.42bis).
//   - 3-way `LR` -> `LR` -> `LA` handshake & timers: `FUN_10001210`, `FUN_10001408`,
//     `FUN_100014f8`, `FUN_10002290`, `FUN_10002838`, `FUN_10002e04`, `FUN_10003824`.
// - ITU-T Recommendation V.42 (03/2002), Annex A ("Alternative error-correcting
//   procedure", MNP Classes 2–4), §§A.4–A.6 & Tables A.1–A.6.

public import Foundation

// MARK: - Apple AR2 / MNP4 Framing & Protocol Constants

/// Wire constants for Apple `OTLib$AR2` asynchronous octet-oriented framing and MNP4 LPDU
/// parameters per `OTLib_AR2.pef` (`FUN_100004f4`, `FUN_100018cc`, `FUN_10001210`) and
/// ITU-T Recommendation V.42 Annex A (§A.4 & §A.5).
///
/// **Important Apple Proprietary Framing Quirk (`OTLib_AR2.pef` `FUN_100004f4`):**
/// Apple intentionally replaced standard MNP4 `SYN DLE STX` (`0x16 0x10 0x02`) and `DLE`
/// (`0x10`) with **`SOH ESC STX` (`0x01 0x1B 0x02`)** and **`ESC` (`0x1B`)** so software
/// `OTLib$AR2` framing never collides with hardware MNP4 modems or serial `XON`/`XOFF`
/// flow control.
public enum MNP4Constants {
    /// ASCII `SOH` (Start of Heading, `0x01`) — first byte of Apple `OTLib$AR2`'s 3-byte
    /// async start-of-frame delimiter `SOH ESC STX` (`OTLib_AR2.pef` `FUN_100004f4`).
    public static let soh: UInt8 = 0x01

    /// ASCII `ESC` (Escape, `0x1B`) — Apple `OTLib$AR2` transparency escape octet used in
    /// start (`SOH ESC STX`), end (`ESC ETX`), and byte-stuffing (`ESC ESC`)
    /// (`OTLib_AR2.pef` `FUN_100004f4`).
    public static let esc: UInt8 = 0x1B

    /// ASCII `STX` (Start of Text, `0x02`) — third byte of `SOH ESC STX`,
    /// immediately preceding the unstuffed LPDU octets (`OTLib_AR2.pef` `FUN_100004f4`).
    public static let stx: UInt8 = 0x02

    /// ASCII `ETX` (End of Text, `0x03`) — second byte of `ESC ETX`, marking the
    /// end of the LPDU body; included in the CRC-16-IBM FCS calculation
    /// (`OTLib_AR2.pef` `FUN_100004f4` & ITU-T V.42 Annex A §A.4.2).
    public static let etx: UInt8 = 0x03

    /// CRC-16-IBM (ANSI) reflected generator polynomial (`0xA001`, representing
    /// $x^{16} + x^{15} + x^2 + 1$ bit-reversed for LSB-first async transmission),
    /// verified bit-exact against `OTLib_AR2.pef` `PackedData + 0x338`/`+0x358`
    /// and `FUN_10001060` (matching ITU-T V.42 Annex A §A.4.2).
    public static let crc16PolynomialReflected: UInt16 = 0xA001

    /// Default maximum information field length (`N401 = 256` octets) negotiated
    /// by Apple `OTLib$AR2` / MNP4 links (`OTLib_AR2.pef` `FUN_100018cc @ 0x10001e78`).
    public static let defaultMaxInfoLength: Int = 256

    /// Conservative MNP2/MNP3 baseline maximum information field length (`64` octets)
    /// used if the peer does not advertise 256-octet support (`OTLib_AR2.pef` `FUN_100018cc`).
    public static let minimumMaxInfoLength: Int = 64

    /// Upper bound for an unstuffed LPDU accepted by the streaming framer to guard
    /// against unbounded memory growth on noisy serial lines.
    public static let maxFrameLength: Int = 2048

    /// Default sliding-window size `k = 8` outstanding `LT` frames
    /// (`OTLib_AR2.pef` `FUN_100018cc`, TLV Type 3).
    public static let defaultWindowSize: UInt8 = 8

    /// MNP4 Constant Parameter 1 octet (`0x02`) immediately following the `LR` PDU type
    /// byte (`OTLib_AR2.pef` `FUN_100018cc` rejects `LR` if missing; V.42 Annex A Table A.1).
    public static let lrConstantParam1: UInt8 = 0x02

    /// MNP4 Constant Parameter 2 value (TLV Type 1, length 6) identifying
    /// MNP Classes 2–4 link capability (`01 00 00 00 00 FF`, `OTLib_AR2.pef` `FUN_100033bc`).
    public static let lrConstantParam2: [UInt8] = [0x01, 0x00, 0x00, 0x00, 0x00, 0xFF]

    /// Framing Mode value `0x02`: octet-oriented asynchronous framing
    /// (`OTLib_AR2.pef` `FUN_100018cc @ 0x10001de8`, TLV Type 2; mandatory).
    public static let framingModeOctetOriented: UInt8 = 0x02

    /// Framing Mode value `0x03`: bit-oriented synchronous framing
    /// (ITU-T V.42 Annex A Table A.1/V.42, Parameter Type 2).
    public static let framingModeBitOriented: UInt8 = 0x03

    /// Data Phase Optimization bitmask (TLV Type 8, `OTLib_AR2.pef` `FUN_100018cc @ 0x10001b30`):
    /// bit 0 (`0x01`) = 256-octet max info field; bit 1 (`0x02`) = fixed 3B `LT` / 4B `LA` headers.
    public static let optimizationMaxInfo256: UInt8 = 0x01
    public static let optimizationFixedHeaders: UInt8 = 0x02

    /// Answerer initial wait-for-`LR` timeout: 40,000 ms (`OTLib_AR2.pef` `FUN_100000c0`),
    /// accommodating the 3.0 s post-`CONNECT` `pause 30` in stock Apple CCL scripts.
    public static let initialLRTimeoutMilliseconds: Int = 40_000

    /// `LR` retransmit timer: 3,000 ms, up to 15 retries (`OTLib_AR2.pef` `FUN_100014f8`).
    public static let lrRetransmitIntervalMilliseconds: Int = 3_000
    public static let lrMaxRetries: Int = 15

    /// `LT` retransmit timer `T401`: 2,000 ms at >= 38,400 bps (3,000 ms at 19.2–38.4k,
    /// 4,000 ms at < 19.2k), up to 32 retries before `LD(reason=4)` (`OTLib_AR2.pef`
    /// `FUN_10001210`, `FUN_10001408`).
    public static let ltRetransmitIntervalMilliseconds: Int = 2_000
    public static let ltMaxRetries: Int = 32

    /// `LT` retransmit timer `T401` for a line speed: 2,000 ms at >= 38,400 bps, 3,000 ms at
    /// 19,200–38,399 bps, 4,000 ms below (`OTLib_AR2.pef` `FUN_10001210`, `FUN_10001408`).
    public static func ltRetransmitInterval(bitsPerSecond: UInt32) -> Int {
        if bitsPerSecond >= 38_400 { return ltRetransmitIntervalMilliseconds }
        return bitsPerSecond >= 19_200 ? 3_000 : 4_000
    }

    /// Link inactivity timer `T403`: 180,000 ms (3 minutes) before `LD(reason=5)`
    /// (`OTLib_AR2.pef` `FUN_10002e04`).
    public static let inactivityTimeoutMilliseconds: Int = 180_000
}

// MARK: - CRC-16-IBM (`OTLib_AR2.pef` `FUN_100004f4` / `FUN_10001060`)

/// CRC-16-IBM (ANSI) calculator used as the 16-bit Frame Check Sequence (FCS) for
/// Apple `OTLib$AR2` / MNP4 asynchronous frames per `OTLib_AR2.pef` (`FUN_100004f4`,
/// `FUN_10001060`, nibble tables at `PackedData + 0x338` and `+0x358`) and ITU-T V.42
/// Annex A §A.4.2.
///
/// Generator polynomial: $g(x) = x^{16} + x^{15} + x^2 + 1$ (`0x8005`, reflected `0xA001`).
/// Initial accumulator: `0x0000`. No final inversion.
/// Coverage: all unstuffed LPDU octets from the first byte after `SOH ESC STX` through
/// the end of the LPDU, **plus** the terminating `ETX` (`0x03`) delimiter octet.
/// Wire order: 2 raw unstuffed octets immediately following `ESC ETX`, little-endian
/// (LSB first, MSB second).
public enum MNP4CRC16 {
    /// Precomputed 256-entry reflected lookup table for polynomial `0xA001`
    /// (bit-exact match with the 16-entry low/high nibble tables in `OTLib_AR2.pef`).
    private static let table: [UInt16] = {
        var tbl = [UInt16](repeating: 0, count: 256)
        for i in 0..<256 {
            var crc = UInt16(i)
            for _ in 0..<8 {
                if (crc & 0x0001) != 0 {
                    crc = (crc >> 1) ^ MNP4Constants.crc16PolynomialReflected
                } else {
                    crc >>= 1
                }
            }
            tbl[i] = crc
        }
        return tbl
    }()

    /// Advance a running CRC-16-IBM accumulator by one octet (`OTLib_AR2.pef` `FUN_10001060`).
    public static func update(_ crc: UInt16, byte: UInt8) -> UInt16 {
        // Reflected table step: XOR incoming byte with LSB of accumulator and shift right 8.
        let index = Int((crc ^ UInt16(byte)) & 0x00FF)
        return (crc >> 8) ^ table[index]
    }

    /// Compute the complete Apple AR2 / MNP4 async FCS over an unstuffed LPDU payload,
    /// automatically folding in the trailing `ETX` (`0x03`) byte as mandated by
    /// `OTLib_AR2.pef` `FUN_100004f4` and ITU-T V.42 Annex A §A.4.2.
    public static func computeForFrame<S: Sequence>(_ unstuffedLPDU: S) -> UInt16 where S.Element == UInt8 {
        // Accumulator starts at 0x0000, folds every unstuffed LPDU octet (excluding
        // SOH/ESC/STX and excluding stuffed ESC escape octets), and finally folds the
        // ETX (0x03) terminator byte (excluding the ESC before ETX).
        var crc: UInt16 = 0x0000
        for b in unstuffedLPDU {
            crc = update(crc, byte: b)
        }
        crc = update(crc, byte: MNP4Constants.etx)
        return crc
    }
}

// MARK: - Apple AR2 / MNP4 Async Byte-Stuffing Framer (`OTLib_AR2.pef` `FUN_100004f4`)

/// Framing errors reported by `MNP4AsyncFramer` while scanning an asynchronous serial stream.
public enum MNP4FramingError: Error, Equatable, Sendable {
    /// The 16-bit CRC-16-IBM FCS trailing `ESC ETX` did not match the computed FCS.
    case crcMismatch(expected: UInt16, actual: UInt16)
    /// Unstuffed frame exceeded `MNP4Constants.maxFrameLength` before `ESC ETX` arrived.
    case frameTooLong
    /// An unexpected control byte followed `ESC` (`0x1B`) inside an active frame body.
    case unexpectedEscapeByte(UInt8)
    /// Frame ended with zero LPDU bytes between `SOH ESC STX` and `ESC ETX`.
    case emptyFrame
}

/// Event yielded by `MNP4AsyncFramer.feed(_:)` for each frame boundary encountered.
public enum MNP4FramerEvent: Equatable, Sendable {
    /// A complete, CRC-verified unstuffed LPDU ready for `MNP4LPDU.decode(_:)`.
    case frame(Data)
    /// A recoverable framing or checksum error; the framer automatically resets to `.waitSOH`.
    case error(MNP4FramingError)
}

/// Incremental, byte-by-byte asynchronous Apple AR2 / MNP4 framing encoder & decoder per
/// `OTLib_AR2.pef` (`FUN_100004f4`, `0x100004f4..0x10000738`).
///
/// Authentic Classic Mac OS `OTLib$AR2` async wire frame format:
/// ```
/// +------+------+------+-------------------------+------+------+---------+---------+
/// | 0x01 | 0x1B | 0x02 |   Stuffed LPDU bytes    | 0x1B | 0x03 | CRC LSB | CRC MSB |
/// | SOH  | ESC  | STX  | (0x1B -> 0x1B 0x1B)     | ESC  | ETX  | (raw, unstuffed)  |
/// +------+------+------+-------------------------+------+------+---------+---------+
/// ```
///
/// Feeding arbitrarily fragmented chunks (including 1 byte at a time) yields identical
/// `MNP4FramerEvent` sequences. Any noise bytes preceding `SOH ESC STX` are silently discarded.
public struct MNP4AsyncFramer: Sendable {
    private enum State: Equatable {
        case waitSOH
        case waitESC
        case waitSTX
        case inFrame
        case afterESC
        case readCRCLow
        case readCRCHigh(low: UInt8)
    }

    private var state: State = .waitSOH
    private var buffer: [UInt8] = []
    private var runningCRC: UInt16 = 0

    /// Create a fresh async framer positioned at `.waitSOH`.
    public init() {}

    /// Reset all parser state and discard any partially received frame.
    public mutating func reset() {
        state = .waitSOH
        buffer.removeAll(keepingCapacity: true)
        runningCRC = 0
    }

    /// True if the framer is currently positioned mid-frame (after receiving `SOH ESC STX`).
    public var isInFrame: Bool {
        switch state {
        case .waitSOH, .waitESC, .waitSTX:
            return false
        case .inFrame, .afterESC, .readCRCLow, .readCRCHigh:
            return true
        }
    }

    /// Encode an unstuffed LPDU into an Apple `OTLib$AR2` asynchronous
    /// `SOH ESC STX ... ESC ETX CRC16` frame (`OTLib_AR2.pef` `FUN_100004f4`).
    public static func encodeFrame(_ lpdu: Data) -> Data {
        // Reserve worst-case space without reallocation for typical frames.
        var out = Data()
        out.reserveCapacity(lpdu.count + 16)

        // Start-of-frame delimiter: SOH (0x01) ESC (0x1B) STX (0x02) (OTLib_AR2.pef FUN_100004f4).
        out.append(MNP4Constants.soh)
        out.append(MNP4Constants.esc)
        out.append(MNP4Constants.stx)

        // Compute running CRC-16-IBM over unstuffed LPDU bytes while byte-stuffing ESC (0x1B).
        var crc: UInt16 = 0x0000
        for byte in lpdu {
            crc = MNP4CRC16.update(crc, byte: byte)
            if byte == MNP4Constants.esc {
                // OTLib_AR2.pef FUN_100004f4: transparency stuffing — duplicate ESC (0x1B)
                // on the wire; only a single 0x1B enters the FCS calculation.
                out.append(MNP4Constants.esc)
                out.append(MNP4Constants.esc)
            } else {
                out.append(byte)
            }
        }

        // End-of-frame delimiter: ESC (0x1B) ETX (0x03); ETX enters the FCS, ESC does not.
        out.append(MNP4Constants.esc)
        out.append(MNP4Constants.etx)
        crc = MNP4CRC16.update(crc, byte: MNP4Constants.etx)

        // Append 16-bit FCS raw (unstuffed), little-endian (LSB first, MSB second).
        out.append(UInt8(crc & 0x00FF))
        out.append(UInt8((crc >> 8) & 0x00FF))
        return out
    }

    /// Feed a chunk of incoming raw serial/TCP bytes into the state machine and return
    /// every complete verified frame or framing error detected in this chunk.
    public mutating func feed<S: Sequence>(_ bytes: S) -> [MNP4FramerEvent] where S.Element == UInt8 {
        var events: [MNP4FramerEvent] = []
        for byte in bytes {
            if let event = feedByte(byte) {
                events.append(event)
            }
        }
        return events
    }

    /// Process a single incoming octet through the Apple AR2 `SOH ESC STX` async framing DFA.
    private mutating func feedByte(_ byte: UInt8) -> MNP4FramerEvent? {
        switch state {
        case .waitSOH:
            if byte == MNP4Constants.soh {
                state = .waitESC
            }
            return nil

        case .waitESC:
            if byte == MNP4Constants.esc {
                state = .waitSTX
            } else if byte == MNP4Constants.soh {
                // Multiple leading SOH octets are tolerated cleanly as line-sync padding.
                state = .waitESC
            } else {
                state = .waitSOH
            }
            return nil

        case .waitSTX:
            if byte == MNP4Constants.stx {
                buffer.removeAll(keepingCapacity: true)
                runningCRC = 0x0000
                state = .inFrame
            } else if byte == MNP4Constants.soh {
                state = .waitESC
            } else {
                state = .waitSOH
            }
            return nil

        case .inFrame:
            if byte == MNP4Constants.esc {
                state = .afterESC
                return nil
            }
            return appendUnstuffed(byte)

        case .afterESC:
            switch byte {
            case MNP4Constants.esc:
                // Escaped literal 0x1B inside LPDU body (OTLib_AR2.pef FUN_100004f4).
                state = .inFrame
                return appendUnstuffed(MNP4Constants.esc)
            case MNP4Constants.etx:
                // End-of-frame marker ESC ETX; fold ETX (0x03) into running CRC and read 2-byte FCS.
                runningCRC = MNP4CRC16.update(runningCRC, byte: MNP4Constants.etx)
                state = .readCRCLow
                return nil
            case MNP4Constants.stx:
                // Aborted prior frame followed immediately by a new ESC STX start.
                buffer.removeAll(keepingCapacity: true)
                runningCRC = 0x0000
                state = .inFrame
                return .error(.unexpectedEscapeByte(byte))
            default:
                reset()
                return .error(.unexpectedEscapeByte(byte))
            }

        case .readCRCLow:
            state = .readCRCHigh(low: byte)
            return nil

        case .readCRCHigh(let low):
            let receivedCRC = UInt16(low) | (UInt16(byte) << 8)
            let expectedCRC = runningCRC
            let payload = Data(buffer)
            reset()
            guard receivedCRC == expectedCRC else {
                return .error(.crcMismatch(expected: expectedCRC, actual: receivedCRC))
            }
            guard !payload.isEmpty else {
                return .error(.emptyFrame)
            }
            return .frame(payload)
        }
    }

    /// Append one unstuffed octet to the frame buffer, updating the running CRC and
    /// enforcing `MNP4Constants.maxFrameLength`.
    private mutating func appendUnstuffed(_ byte: UInt8) -> MNP4FramerEvent? {
        if buffer.count >= MNP4Constants.maxFrameLength {
            reset()
            return .error(.frameTooLong)
        }
        buffer.append(byte)
        runningCRC = MNP4CRC16.update(runningCRC, byte: byte)
        return nil
    }
}

// MARK: - Apple AR2 / MNP4 Link Protocol Data Units (LPDUs)

/// Apple AR2 / MNP4 Link Protocol Data Unit (LPDU) type codes per `OTLib_AR2.pef`
/// (`FUN_100000c0`, `FUN_100020ec`) and ITU-T V.42 Annex A §A.5.
///
/// **Asymmetric `LT` Direction Bit (`OTLib_AR2.pef` `FUN_100000c0` & `FUN_100020ec`):**
/// Classic Mac OS `OTLib$AR2` sets bit 7 (`0x80`) on `LT` frames transmitted by the
/// Originating dial-in client (`isOriginator != 0` at `+0xa1`):
/// - Client → Server (Originator): transmits `0x84` (`linkTransferOriginator`), expects `0x04`.
/// - Server → Client (Answerer): transmits `0x04` (`linkTransfer`), expects `0x84`.
public enum MNP4LPDUType: UInt8, Equatable, Sendable {
    /// `LR` (`0x01`) — Link Request (connection establishment & parameter negotiation).
    case linkRequest = 0x01
    /// `LD` (`0x02`) — Link Disconnect (graceful teardown with reason code).
    case linkDisconnect = 0x02
    /// `LT` (`0x04`) — Link Transfer transmitted by Answerer/Server (`OTLib_AR2.pef` `FUN_100000c0`).
    case linkTransfer = 0x04
    /// `LT` (`0x84`) — Link Transfer transmitted by Originator/Client (`OTLib_AR2.pef` `FUN_100000c0`, `FUN_100020ec`).
    case linkTransferOriginator = 0x84
    /// `LA` (`0x05`) — Link Acknowledgement (cumulative ACK `N(R)` + receive credit `N(k)`).
    case linkAcknowledgement = 0x05
    /// `LN` (`0x06`) — Link Attention (out-of-band break/attention signal).
    case linkAttention = 0x06
    /// `LNA` (`0x07`) — Link Attention Acknowledgement.
    case linkAttentionAck = 0x07
}

/// Parameters negotiated in an MNP4 / AR2 `LR` (Link Request) LPDU per `OTLib_AR2.pef`
/// (`FUN_100018cc`, `FUN_100033bc`) and ITU-T V.42 Annex A §A.5.1 / Table A.1.
public struct MNP4LinkParameters: Equatable, Sendable {
    /// Framing mode (TLV Type 2): `0x02` = octet-oriented async (mandatory in `FUN_100018cc @ 0x10001de8`).
    public var framingMode: UInt8
    /// Maximum outstanding unacknowledged `LT` frames `k` (TLV Type 3, Apple default `8`).
    public var windowSize: UInt8
    /// Maximum user data octets per `LT` frame `N401` (TLV Type 4, little-endian `UInt16`).
    public var maxInfoLength: UInt16
    /// Data Phase Optimization bitmask (TLV Type 8): bit 0 = 256-byte info, bit 1 = fixed headers.
    public var optimizationFlags: UInt8
    /// Constant Parameter 2 bytes (TLV Type 1, 6 bytes identifying MNP2–4).
    public var protocolLevel: [UInt8]

    /// True if fixed-header `LT`/`LA` optimization (`OTLib_AR2.pef` `+0xd2 != 0`, TLV 8 bit 1) is active.
    public var usesOptimizedHeaders: Bool {
        (optimizationFlags & MNP4Constants.optimizationFixedHeaders) != 0
    }

    /// Standard ARAP 2.0 / Apple AR2 octet-oriented async parameters (`k = 8`, `N401 = 256`,
    /// fixed-header + 256-byte optimization enabled, V.42bis compression omitted/disabled).
    public static let arapDefault = MNP4LinkParameters(
        framingMode: MNP4Constants.framingModeOctetOriented,
        windowSize: MNP4Constants.defaultWindowSize,
        maxInfoLength: UInt16(MNP4Constants.defaultMaxInfoLength),
        optimizationFlags: MNP4Constants.optimizationMaxInfo256 | MNP4Constants.optimizationFixedHeaders,
        protocolLevel: MNP4Constants.lrConstantParam2
    )

    public init(
        framingMode: UInt8 = MNP4Constants.framingModeOctetOriented,
        windowSize: UInt8 = MNP4Constants.defaultWindowSize,
        maxInfoLength: UInt16 = UInt16(MNP4Constants.defaultMaxInfoLength),
        optimizationFlags: UInt8 = MNP4Constants.optimizationMaxInfo256 | MNP4Constants.optimizationFixedHeaders,
        protocolLevel: [UInt8] = MNP4Constants.lrConstantParam2
    ) {
        self.framingMode = framingMode
        self.windowSize = max(1, windowSize)
        self.maxInfoLength = max(UInt16(MNP4Constants.minimumMaxInfoLength), maxInfoLength)
        self.optimizationFlags = optimizationFlags
        self.protocolLevel = protocolLevel
    }

    /// Intersect local server capabilities with a client's proposed `LR` parameters per
    /// `OTLib_AR2.pef` `FUN_100018cc` and ITU-T V.42 Annex A §A.6.2 (minimum window,
    /// minimum max info length, common optimization bits, octet-oriented async framing).
    public func negotiated(with peer: MNP4LinkParameters) -> MNP4LinkParameters {
        let win = max(1, min(windowSize, peer.windowSize))
        let maxInfo = max(
            UInt16(MNP4Constants.minimumMaxInfoLength),
            min(maxInfoLength, peer.maxInfoLength)
        )
        let opt = optimizationFlags & peer.optimizationFlags
        return MNP4LinkParameters(
            framingMode: MNP4Constants.framingModeOctetOriented,
            windowSize: win,
            maxInfoLength: maxInfo,
            optimizationFlags: opt,
            protocolLevel: protocolLevel
        )
    }
}

/// Disconnect reason codes carried in an MNP4 / AR2 `LD` (Link Disconnect) LPDU
/// per `OTLib_AR2.pef` and ITU-T V.42 Annex A §A.5.2 / Table A.2.
public enum MNP4DisconnectReason: UInt8, Equatable, Sendable {
    /// Incompatible protocol level (Constant Parameter 2 mismatch).
    case protocolLevelMismatch = 0x01
    /// Incompatible link parameters in `LR`.
    case incompatibleParameters = 0x02
    /// Invalid or unrecognized LPDU header.
    case invalidHeader = 0x03
    /// Retry limit exceeded (`N400` / 32 `LT` retransmission failures).
    case retryLimitExceeded = 0x04
    /// Inactivity timer expired (`T403` = 180,000 ms).
    case inactivityTimeout = 0x05
    /// Normal user-initiated disconnect (`0xFF`, V.42 Annex A Table A.2 & `OTLib_ARAP.pef` `FUN_10004b14`).
    case userInitiated = 0xFF
}

/// Errors produced when decoding an unstuffed Apple AR2 / MNP4 LPDU payload.
public enum MNP4CodecError: Error, Equatable, Sendable {
    case truncatedLPDU
    case invalidHeaderLength(declared: Int, available: Int)
    case unknownLPDUType(UInt8)
    case malformedTLV
    case missingRequiredParameter(String)
}

/// Decoded Apple AR2 / MNP4 Link Protocol Data Unit (`OTLib_AR2.pef` `FUN_100020ec`,
/// `FUN_100018cc`, `FUN_10002838`, `FUN_10002e04`; ITU-T V.42 Annex A §A.5).
public enum MNP4LPDU: Equatable, Sendable {
    /// Link Request (`0x01`) negotiating link class, framing mode, window, and max info length.
    case linkRequest(MNP4LinkParameters)
    /// Link Disconnect (`0x02`) terminating the AR2/MNP4 link with an optional user code.
    case linkDisconnect(reason: UInt8, userCode: UInt8?)
    /// Link Transfer carrying sequenced user data with send sequence number `N(S)`.
    ///
    /// Per `OTLib_AR2.pef` `FUN_100000c0` & `FUN_100020ec`:
    /// - `isOriginator == false` encodes/decodes wire type **`0x04`** (Server → Client).
    /// - `isOriginator == true` encodes/decodes wire type **`0x84`** (Client → Server).
    case linkTransfer(sequenceNumber: UInt8, payload: Data, isOriginator: Bool = false)
    /// Link Acknowledgement (`0x05`) acknowledging up through `N(R)` and granting credit `N(k)`.
    case linkAcknowledgement(receiveSequence: UInt8, receiveCredit: UInt8)
    /// Link Attention (`0x06`) out-of-band signal with sequence number and attention type.
    case linkAttention(sequenceNumber: UInt8, attentionType: UInt8)
    /// Link Attention Acknowledgement (`0x07`).
    case linkAttentionAck(sequenceNumber: UInt8)

    /// Encode this LPDU into its unstuffed wire representation (starting with `LI` and `Type`)
    /// per `OTLib_AR2.pef` (`FUN_100033bc`, `FUN_10003824`, `FUN_100000c0`) and ITU-T V.42 Annex A §A.5.
    ///
    /// - Parameter optimizedHeaders: When `true` (TLV 8 bit 1 negotiated), encodes `LT`
    ///   (`LI = 2`: `[0x02, 0x04/0x84, N(S)]`) and `LA` (`LI = 3`: `[0x03, 0x05, N(R), N(k)]`).
    public func encode(optimizedHeaders: Bool = false) -> Data {
        switch self {
        case .linkRequest(let params):
            // OTLib_AR2.pef FUN_100033bc & V.42 Annex A Table A.1:
            // [LI] [0x01] [0x02] [TLV 1: protoLevel] [TLV 2: framingMode]
            // [TLV 3: k] [TLV 4: N401 (LE16)] [TLV 8: optimizationFlags]
            // Deliberately omits TLV 0x09 (MNP5) and TLV 0x0E (V.42bis) so Classic Mac
            // OTLib_AR2 cleanly disables compression (FUN_100018cc @ 0x10001f7c).
            var body: [UInt8] = [
                MNP4LPDUType.linkRequest.rawValue,
                MNP4Constants.lrConstantParam1,
            ]
            // Type 1: Constant Parameter 2 (6 bytes)
            let protoBytes = params.protocolLevel.isEmpty ? MNP4Constants.lrConstantParam2 : params.protocolLevel
            body.append(0x01)
            body.append(UInt8(protoBytes.count))
            body.append(contentsOf: protoBytes)
            // Type 2: Framing Mode (1 byte: 0x02 = octet-oriented async; mandatory in FUN_100018cc)
            body.append(contentsOf: [0x02, 0x01, params.framingMode])
            // Type 3: Max outstanding LT frames k (1 byte)
            body.append(contentsOf: [0x03, 0x01, params.windowSize])
            // Type 4: Max info field length N401 (2 bytes, little-endian per FUN_100018cc @ 0x10001a94)
            body.append(contentsOf: [
                0x04, 0x02,
                UInt8(params.maxInfoLength & 0x00FF),
                UInt8((params.maxInfoLength >> 8) & 0x00FF),
            ])
            // Type 8: Data Phase Optimization flags (1 byte)
            if params.optimizationFlags != 0 {
                body.append(contentsOf: [0x08, 0x01, params.optimizationFlags])
            }
            var out = Data([UInt8(body.count)])
            out.append(contentsOf: body)
            return out

        case .linkDisconnect(let reason, let userCode):
            // ITU-T V.42 Annex A Table A.2/V.42:
            // [LI] [0x02] [0x01, 0x01, reason] ([0x02, 0x01, userCode])
            var body: [UInt8] = [
                MNP4LPDUType.linkDisconnect.rawValue,
                0x01, 0x01, reason,
            ]
            if let userCode {
                body.append(contentsOf: [0x02, 0x01, userCode])
            }
            var out = Data([UInt8(body.count)])
            out.append(contentsOf: body)
            return out

        case .linkTransfer(let seq, let payload, let isOriginator):
            // OTLib_AR2.pef FUN_100000c0 & FUN_100020ec:
            // Server (Answerer) emits 0x04; Client (Originator) emits 0x84 (bit 7 set).
            let typeByte: UInt8 = isOriginator
                ? MNP4LPDUType.linkTransferOriginator.rawValue
                : MNP4LPDUType.linkTransfer.rawValue
            var out = Data()
            if optimizedHeaders {
                // Optimized 3-byte LT header (OTLib_AR2.pef FUN_10002838): [LI=0x02, Type, N(S)]
                out.reserveCapacity(3 + payload.count)
                out.append(contentsOf: [0x02, typeByte, seq])
            } else {
                // Standard 5-byte TLV LT header: [LI=0x04, Type, 0x01, 0x01, N(S)]
                out.reserveCapacity(5 + payload.count)
                out.append(contentsOf: [0x04, typeByte, 0x01, 0x01, seq])
            }
            out.append(payload)
            return out

        case .linkAcknowledgement(let nr, let nk):
            if optimizedHeaders {
                // Optimized 4-byte LA header (OTLib_AR2.pef FUN_10003824): [LI=0x03, 0x05, N(R), N(k)]
                return Data([0x03, MNP4LPDUType.linkAcknowledgement.rawValue, nr, nk])
            } else {
                // Standard 8-byte TLV LA header: [LI=0x07, 0x05, 0x01, 0x01, N(R), 0x02, 0x01, N(k)]
                return Data([0x07, MNP4LPDUType.linkAcknowledgement.rawValue, 0x01, 0x01, nr, 0x02, 0x01, nk])
            }

        case .linkAttention(let seq, let attentionType):
            // ITU-T V.42 Annex A Table A.5: [LI=0x07, 0x06, 0x01, 0x01, seq, 0x02, 0x01, type]
            return Data([0x07, MNP4LPDUType.linkAttention.rawValue, 0x01, 0x01, seq, 0x02, 0x01, attentionType])

        case .linkAttentionAck(let seq):
            // ITU-T V.42 Annex A Table A.6: [LI=0x04, 0x07, 0x01, 0x01, seq]
            return Data([0x04, MNP4LPDUType.linkAttentionAck.rawValue, 0x01, 0x01, seq])
        }
    }

    /// Decode an unstuffed Apple AR2 / MNP4 LPDU payload per `OTLib_AR2.pef` (`FUN_100020ec`,
    /// `FUN_100018cc`, `FUN_10002838`, `FUN_10002e04`). Accepts both standard TLV and optimized
    /// fixed `LT`/`LA` headers, and preserves the `LT` originator direction bit (`0x84` vs `0x04`).
    public static func decode(_ data: Data) throws -> MNP4LPDU {
        let bytes = Array(data)
        guard bytes.count >= 2 else {
            throw MNP4CodecError.truncatedLPDU
        }

        // Byte 0: Header Length Indicator (LI), counting octets after byte 0 that belong to the header.
        let headerLen = Int(bytes[0])
        guard headerLen >= 1, 1 + headerLen <= bytes.count else {
            throw MNP4CodecError.invalidHeaderLength(declared: headerLen, available: bytes.count - 1)
        }

        let headerEnd = 1 + headerLen
        guard let pduType = MNP4LPDUType(rawValue: bytes[1]) else {
            throw MNP4CodecError.unknownLPDUType(bytes[1])
        }

        switch pduType {
        case .linkRequest:
            // Byte 2 is Constant Parameter 1 (0x02); TLV parameters begin at offset 3 (FUN_100018cc).
            guard headerLen >= 2 else {
                throw MNP4CodecError.truncatedLPDU
            }
            var params = MNP4LinkParameters(
                framingMode: MNP4Constants.framingModeOctetOriented,
                windowSize: MNP4Constants.defaultWindowSize,
                maxInfoLength: UInt16(MNP4Constants.minimumMaxInfoLength),
                optimizationFlags: 0,
                protocolLevel: MNP4Constants.lrConstantParam2
            )
            var idx = 3
            while idx < headerEnd {
                guard idx + 2 <= headerEnd else { throw MNP4CodecError.malformedTLV }
                let pType = bytes[idx]
                let pLen = Int(bytes[idx + 1])
                idx += 2
                guard idx + pLen <= headerEnd else { throw MNP4CodecError.malformedTLV }
                let value = Array(bytes[idx..<(idx + pLen)])
                idx += pLen

                switch pType {
                case 0x01:
                    // Constant Parameter 2 (protocol level)
                    params.protocolLevel = value
                case 0x02:
                    // Data Phase Framing Mode (0x02 = octet-oriented)
                    if let mode = value.first {
                        params.framingMode = mode
                    }
                case 0x03:
                    // Maximum outstanding LT frames k
                    if let k = value.first, k >= 1 {
                        params.windowSize = k
                    }
                case 0x04:
                    // Maximum info field length N401 (little-endian 16-bit, FUN_100018cc @ 0x10001a94)
                    if value.count >= 2 {
                        let v = UInt16(value[0]) | (UInt16(value[1]) << 8)
                        params.maxInfoLength = max(UInt16(MNP4Constants.minimumMaxInfoLength), v)
                    } else if let v = value.first {
                        params.maxInfoLength = max(UInt16(MNP4Constants.minimumMaxInfoLength), UInt16(v))
                    }
                case 0x08:
                    // Data Phase Optimization bitmask (FUN_100018cc @ 0x10001b30 / 0x10001e78):
                    // bit 0 upgrades N401=64 to 256; bit 1 enables fixed 3B LT / 4B LA headers.
                    if let opt = value.first {
                        params.optimizationFlags = opt
                        if (opt & MNP4Constants.optimizationMaxInfo256) != 0 && params.maxInfoLength < 256 {
                            params.maxInfoLength = 256
                        }
                    }
                default:
                    // Safely skip TLV 0x09 (MNP5), TLV 0x0E (V.42bis compression), and other optional TLVs
                    // (OTLib_AR2.pef FUN_100018cc @ 0x10001d84).
                    break
                }
            }
            return .linkRequest(params)

        case .linkDisconnect:
            var reason: UInt8 = MNP4DisconnectReason.userInitiated.rawValue
            var userCode: UInt8?
            var idx = 2
            while idx < headerEnd {
                guard idx + 2 <= headerEnd else { throw MNP4CodecError.malformedTLV }
                let pType = bytes[idx]
                let pLen = Int(bytes[idx + 1])
                idx += 2
                guard idx + pLen <= headerEnd else { throw MNP4CodecError.malformedTLV }
                if pType == 0x01, pLen >= 1 {
                    reason = bytes[idx]
                } else if pType == 0x02, pLen >= 1 {
                    userCode = bytes[idx]
                }
                idx += pLen
            }
            return .linkDisconnect(reason: reason, userCode: userCode)

        case .linkTransfer, .linkTransferOriginator:
            // Preserve bit 7 direction flag: 0x84 = Client/Originator, 0x04 = Server/Answerer
            // (OTLib_AR2.pef FUN_100020ec).
            let isOriginator = (pduType == .linkTransferOriginator)
            let seq: UInt8
            if headerLen == 2 {
                // Optimized 3-byte LT header (FUN_10002838): [0x02, 0x04/0x84, N(S)]
                seq = bytes[2]
            } else {
                // Standard TLV LT header: [LI, 0x04/0x84, 0x01, 0x01, N(S), ...]
                var parsedSeq: UInt8?
                var idx = 2
                while idx < headerEnd {
                    guard idx + 2 <= headerEnd else { throw MNP4CodecError.malformedTLV }
                    let pType = bytes[idx]
                    let pLen = Int(bytes[idx + 1])
                    idx += 2
                    guard idx + pLen <= headerEnd else { throw MNP4CodecError.malformedTLV }
                    if pType == 0x01, pLen >= 1 {
                        parsedSeq = bytes[idx]
                    }
                    idx += pLen
                }
                guard let s = parsedSeq else {
                    throw MNP4CodecError.missingRequiredParameter("LT N(S)")
                }
                seq = s
            }
            let payload = headerEnd < bytes.count ? Data(bytes[headerEnd...]) : Data()
            return .linkTransfer(sequenceNumber: seq, payload: payload, isOriginator: isOriginator)

        case .linkAcknowledgement:
            if headerLen == 3 {
                // Optimized 4-byte LA header (FUN_10002e04): [0x03, 0x05, N(R), N(k)]
                return .linkAcknowledgement(receiveSequence: bytes[2], receiveCredit: bytes[3])
            }
            // Standard TLV LA header: [LI, 0x05, 0x01, 0x01, N(R), 0x02, 0x01, N(k)]
            var nr: UInt8?
            var nk: UInt8 = MNP4Constants.defaultWindowSize
            var idx = 2
            while idx < headerEnd {
                guard idx + 2 <= headerEnd else { throw MNP4CodecError.malformedTLV }
                let pType = bytes[idx]
                let pLen = Int(bytes[idx + 1])
                idx += 2
                guard idx + pLen <= headerEnd else { throw MNP4CodecError.malformedTLV }
                if pType == 0x01, pLen >= 1 {
                    nr = bytes[idx]
                } else if pType == 0x02, pLen >= 1 {
                    nk = bytes[idx]
                }
                idx += pLen
            }
            guard let receiveSeq = nr else {
                throw MNP4CodecError.missingRequiredParameter("LA N(R)")
            }
            return .linkAcknowledgement(receiveSequence: receiveSeq, receiveCredit: nk)

        case .linkAttention:
            var seq: UInt8 = 0
            var attnType: UInt8 = 0
            var idx = 2
            while idx < headerEnd {
                guard idx + 2 <= headerEnd else { throw MNP4CodecError.malformedTLV }
                let pType = bytes[idx]
                let pLen = Int(bytes[idx + 1])
                idx += 2
                guard idx + pLen <= headerEnd else { throw MNP4CodecError.malformedTLV }
                if pType == 0x01, pLen >= 1 { seq = bytes[idx] }
                if pType == 0x02, pLen >= 1 { attnType = bytes[idx] }
                idx += pLen
            }
            return .linkAttention(sequenceNumber: seq, attentionType: attnType)

        case .linkAttentionAck:
            var seq: UInt8 = 0
            var idx = 2
            while idx < headerEnd {
                guard idx + 2 <= headerEnd else { throw MNP4CodecError.malformedTLV }
                let pType = bytes[idx]
                let pLen = Int(bytes[idx + 1])
                idx += 2
                guard idx + pLen <= headerEnd else { throw MNP4CodecError.malformedTLV }
                if pType == 0x01, pLen >= 1 { seq = bytes[idx] }
                idx += pLen
            }
            return .linkAttentionAck(sequenceNumber: seq)
        }
    }
}

// MARK: - Apple AR2 / MNP4 Reliable Link State Machine (`OTLib_AR2.pef`)

/// Actions emitted by `MNP4LinkStateMachine` in response to received LPDUs or outbound data.
public struct MNP4LinkStepResult: Equatable, Sendable {
    /// Complete Apple AR2 async-framed frames (`SOH ESC STX ... ESC ETX CRC16`) ready to transmit.
    public var framesToSend: [Data]
    /// Ordered user-data chunks delivered to the upper ARAP stream layer.
    public var deliveredData: [Data]
    /// `true` on the transition where the AR2/MNP4 link first becomes `.established`.
    public var linkEstablished: Bool
    /// Non-nil disconnect reason if the peer sent `LD` or an unrecoverable error occurred.
    public var disconnectedReason: UInt8?

    public init(
        framesToSend: [Data] = [],
        deliveredData: [Data] = [],
        linkEstablished: Bool = false,
        disconnectedReason: UInt8? = nil
    ) {
        self.framesToSend = framesToSend
        self.deliveredData = deliveredData
        self.linkEstablished = linkEstablished
        self.disconnectedReason = disconnectedReason
    }
}

/// Pure-Swift, deterministic Apple AR2 / MNP4 reliable link state machine in the
/// Answering (Server) role (`isOriginator == 0`) per `OTLib_AR2.pef`
/// (`FUN_100000c0`, `FUN_100020ec`, `FUN_10002290`, `FUN_10002838`, `FUN_10002e04`)
/// and ITU-T V.42 Annex A §A.6.
///
/// Manages:
/// - Authentic 3-way `LR` (client) → `LR` (server) → `LA(N(R)=0, N(k)=k)` (client) handshake
/// - Asymmetric `LT` direction types: accepts client **`0x84`**, transmits server **`0x04`**
/// - Modulo-256 send sequence numbering `V(S)` (starting at `1`) and receive tracking `V(R)` (`0`)
/// - Cumulative `LA(N(R), N(k))` acknowledgement and unacknowledged `LT` retransmission buffer
/// - Automatic segmentation of upper-layer ARAP streams into `<= N401`-byte `LT` frames
/// - Clean `LD` teardown
public struct MNP4LinkStateMachine: Sendable {
    /// Operational state of the Apple AR2 / MNP4 answerer link layer
    /// (`OTLib_AR2.pef` `+0xa0` `linkState` and `+0xa2` `waitLA`).
    public enum State: Equatable, Sendable {
        /// Waiting for the originating dial-in Mac to transmit its initial `LR` (`linkState=1, waitLA=0`).
        case waitLR
        /// Server replied with negotiated `LR` and is awaiting client's `LA(N(R)=0, N(k)=k)`
        /// to complete the 3-way handshake (`OTLib_AR2.pef` `FUN_10002290`: `linkState=1, waitLA=1`).
        case waitLA
        /// 3-way handshake complete; link is active for bidirectional `LT`/`LA` transfer (`linkState=2`).
        case established
        /// Link has been disconnected via `LD`.
        case disconnected
    }

    public private(set) var state: State = .waitLR
    public let localParameters: MNP4LinkParameters
    public private(set) var negotiatedParameters: MNP4LinkParameters

    /// Next send sequence number `V(S)` to assign to an outgoing server `LT` (starts at `1` per `FUN_10001210`).
    public private(set) var nextSendSequence: UInt8 = 1
    /// Last consecutively received client `LT` sequence number `V(R)` (starts at `0`, so first expected `LT` is `1`).
    public private(set) var lastReceivedSequence: UInt8 = 0
    /// Peer's most recently advertised receive credit `N(k)`.
    public private(set) var peerCredit: UInt8

    /// Unacknowledged outbound server `LT` frames kept in send order for Go-Back-N retransmission.
    private var unackedFrames: [(seq: UInt8, payload: Data)] = []
    /// Segmented payloads waiting for the peer's credit window to open.
    private var queuedPayloads: [Data] = []
    /// Bytes in `unackedFrames` and `queuedPayloads`.
    private var bufferedBytes = 0
    /// Most outbound bytes held for the peer before ``canQueue(_:)`` refuses more.
    private static let maxBufferedBytes = 65_536
    /// Room above ``maxBufferedBytes`` that only control messages may use, so that they still fit when datagrams
    /// have filled the buffer of a slow line.
    private static let controlReserveBytes = 65_536

    /// Milliseconds since `T401` was (re)started by an `LT` transmission or an acknowledgement.
    private var retransmitElapsed = 0
    /// Consecutive `T401` expiries without progress.
    private var retransmitCount = 0
    /// Milliseconds since the last LPDU from the peer (`T403`).
    private var receiveElapsed = 0

    public init(localParameters: MNP4LinkParameters = .arapDefault) {
        self.localParameters = localParameters
        self.negotiatedParameters = localParameters
        self.peerCredit = localParameters.windowSize
    }

    /// Process a decoded incoming `MNP4LPDU` from the dial-in client and return outbound
    /// frames plus any delivered user payload bytes.
    public mutating func handleIncoming(_ lpdu: MNP4LPDU) -> MNP4LinkStepResult {
        var result = MNP4LinkStepResult()
        receiveElapsed = 0

        switch lpdu {
        case .linkRequest(let peerParams):
            // OTLib_AR2.pef FUN_10002290 (Answerer):
            // Negotiate the intersection of capabilities, reply with server LR (omitting
            // V.42bis TLVs 9/14), reset sequence numbers, and enter waitLA (waitLA = 1)
            // until the client's LA(N(R)=0, N(k)=k) completes the 3-way handshake.
            // If a duplicate LR arrives while in waitLA, retransmit the negotiated LR (FUN_100014f8).
            if state != .waitLA {
                negotiatedParameters = localParameters.negotiated(with: peerParams)
                nextSendSequence = 1
                lastReceivedSequence = 0
                peerCredit = negotiatedParameters.windowSize
                clearSendQueue()
                state = .waitLA
            }

            // LR is always encoded in standard TLV format (never optimized).
            let replyLPDU = MNP4LPDU.linkRequest(negotiatedParameters).encode(optimizedHeaders: false)
            result.framesToSend.append(MNP4AsyncFramer.encodeFrame(replyLPDU))
            return result

        case .linkTransfer(let seq, let payload, let isOriginator):
            // OTLib_AR2.pef FUN_100020ec: Answerer (server, +0xa1 == 0) ONLY accepts
            // client-originated LT frames with bit 7 set (wire type 0x84, isOriginator == true).
            // Rejecting 0x04 frames mirrors authentic Apple AR2 direction enforcement.
            guard isOriginator else {
                return result
            }

            // OTLib_AR2.pef FUN_10002838: if the client's initial LA was dropped on a noisy
            // serial line and the client starts transmitting LT(N(S)=1) while server is in
            // waitLA, promote directly to established so the session recovers cleanly.
            if state == .waitLA {
                state = .established
                result.linkEstablished = true
            }
            guard state == .established else { return result }

            let expectedSeq = lastReceivedSequence &+ 1
            if seq == expectedSeq {
                // In-order client LT frame: advance V(R), deliver payload, and acknowledge with LA.
                lastReceivedSequence = seq
                if !payload.isEmpty {
                    result.deliveredData.append(payload)
                }
            }
            // Acknowledge current V(R) so out-of-order or duplicate LT frames trigger timely recovery.
            let la = MNP4LPDU.linkAcknowledgement(
                receiveSequence: lastReceivedSequence,
                receiveCredit: negotiatedParameters.windowSize
            ).encode(optimizedHeaders: negotiatedParameters.usesOptimizedHeaders)
            result.framesToSend.append(MNP4AsyncFramer.encodeFrame(la))
            return result

        case .linkAcknowledgement(let nr, let nk):
            if state == .waitLA {
                // OTLib_AR2.pef FUN_10002e04: client LA completes the 3-way LR -> LR -> LA handshake.
                state = .established
                peerCredit = nk
                result.linkEstablished = true
                acknowledgeUpTo(nr)
                result.framesToSend = sendQueuedPayloads()
                return result
            }
            guard state == .established else { return result }
            peerCredit = nk
            // Remove all unacknowledged frames cumulatively acknowledged through N(R) (mod 256).
            acknowledgeUpTo(nr)
            result.framesToSend = sendQueuedPayloads()
            return result

        case .linkAttention(let seq, _):
            guard state == .established else { return result }
            let lna = MNP4LPDU.linkAttentionAck(sequenceNumber: seq).encode(optimizedHeaders: false)
            result.framesToSend.append(MNP4AsyncFramer.encodeFrame(lna))
            return result

        case .linkAttentionAck:
            return result

        case .linkDisconnect(let reason, _):
            state = .disconnected
            clearSendQueue()
            result.disconnectedReason = reason
            return result
        }
    }

    /// Segment and frame outbound upper-layer ARAP bytes into one or more server `LT` frames
    /// (wire type `0x04`, `isOriginator == false`) respecting `negotiatedParameters.maxInfoLength` (`N401`).
    ///
    /// Returns the frames that fit the peer's credit window `N(k)` now. ``handleIncoming(_:)``
    /// returns the rest as acknowledgements open the window (ITU-T V.42 Annex A §A.6.3).
    public mutating func enqueueUserData(_ data: Data) -> [Data] {
        guard state == .established, !data.isEmpty else { return [] }
        let maxChunk = max(MNP4Constants.minimumMaxInfoLength, Int(negotiatedParameters.maxInfoLength))
        var offset = data.startIndex

        while offset < data.endIndex {
            let end = data.index(offset, offsetBy: min(maxChunk, data.distance(from: offset, to: data.endIndex)))
            queuedPayloads.append(Data(data[offset..<end]))
            offset = end
        }
        bufferedBytes += data.count
        return sendQueuedPayloads()
    }

    /// Whether `count` more bytes fit the send buffer. A best-effort packet that does not fit
    /// must be dropped as a whole before ``enqueueUserData(_:)``.
    public func canQueue(_ count: Int, isControl: Bool = false) -> Bool {
        bufferedBytes + count <= Self.maxBufferedBytes + (isControl ? Self.controlReserveBytes : 0)
    }

    /// Assign sequence numbers to queued payloads and frame them while the window is open.
    private mutating func sendQueuedPayloads() -> [Data] {
        let window = Int(min(peerCredit, negotiatedParameters.windowSize))
        var outFrames: [Data] = []
        while unackedFrames.count < window, !queuedPayloads.isEmpty {
            let payload = queuedPayloads.removeFirst()
            let seq = nextSendSequence
            nextSendSequence = nextSendSequence &+ 1
            unackedFrames.append((seq: seq, payload: payload))
            outFrames.append(encodeTransfer(sequence: seq, payload: payload))
        }
        if !outFrames.isEmpty {
            retransmitElapsed = 0
        }
        return outFrames
    }

    /// Frame one server `LT` (`OTLib_AR2.pef` `FUN_100000c0`: the answerer always uses type `0x04`).
    private func encodeTransfer(sequence: UInt8, payload: Data) -> Data {
        MNP4AsyncFramer.encodeFrame(
            MNP4LPDU.linkTransfer(sequenceNumber: sequence, payload: payload, isOriginator: false)
                .encode(optimizedHeaders: negotiatedParameters.usesOptimizedHeaders)
        )
    }

    /// Drop all unacknowledged and queued data and reset the retransmission state.
    private mutating func clearSendQueue() {
        unackedFrames.removeAll()
        queuedPayloads.removeAll()
        bufferedBytes = 0
        retransmitElapsed = 0
        retransmitCount = 0
    }

    /// Advance the `T401` and `T403` timers of an established link.
    ///
    /// When `T401` expires, all unacknowledged frames are sent again (Go-Back-N); after
    /// `ltMaxRetries` expiries without progress the link ends with `LD` reason 4. Without any
    /// LPDU from the peer for `T403` it ends with `LD` reason 5 (`OTLib_AR2.pef`
    /// `FUN_10001210`, `FUN_10001408`, `FUN_10002e04`).
    ///
    /// - Parameters:
    ///   - milliseconds: Time since the previous call.
    ///   - bitsPerSecond: Line speed, which selects `T401`.
    public mutating func advanceTimers(milliseconds: Int, bitsPerSecond: UInt32) -> MNP4LinkStepResult {
        var result = MNP4LinkStepResult()
        guard state == .established else { return result }

        receiveElapsed += milliseconds
        if receiveElapsed >= MNP4Constants.inactivityTimeoutMilliseconds {
            result.framesToSend = [disconnect(reason: .inactivityTimeout)]
            result.disconnectedReason = MNP4DisconnectReason.inactivityTimeout.rawValue
            return result
        }

        guard !unackedFrames.isEmpty else { return result }
        retransmitElapsed += milliseconds
        // T401 runs from the end of the transmission. Frames are handed over faster than a slow
        // line sends them, so add the line time of the outstanding bytes (10 bits per octet).
        let outstandingBytes = unackedFrames.reduce(0) { $0 + $1.payload.count }
        // `Int` has 32 bits on WASI.
        let lineTime = Int(Int64(outstandingBytes) * 10_000 / Int64(max(300, bitsPerSecond)))
        guard retransmitElapsed >= MNP4Constants.ltRetransmitInterval(bitsPerSecond: bitsPerSecond) + lineTime else {
            return result
        }
        retransmitElapsed = 0
        retransmitCount += 1
        if retransmitCount > MNP4Constants.ltMaxRetries {
            result.framesToSend = [disconnect(reason: .retryLimitExceeded)]
            result.disconnectedReason = MNP4DisconnectReason.retryLimitExceeded.rawValue
        } else {
            result.framesToSend = retransmitUnackedFrames()
        }
        return result
    }

    /// Re-encode any currently unacknowledged server `LT` frames (`0x04`) for Go-Back-N
    /// timeout retransmission per `OTLib_AR2.pef` `FUN_10001210` / ITU-T V.42 Annex A §A.6.3 (`T401`).
    public func retransmitUnackedFrames() -> [Data] {
        guard state == .established else { return [] }
        return unackedFrames.map { encodeTransfer(sequence: $0.seq, payload: $0.payload) }
    }

    /// Build a framed `LD` (Link Disconnect) frame and transition the link to `.disconnected`.
    public mutating func disconnect(reason: MNP4DisconnectReason = .userInitiated) -> Data {
        state = .disconnected
        clearSendQueue()
        let ld = MNP4LPDU.linkDisconnect(reason: reason.rawValue, userCode: nil).encode(optimizedHeaders: false)
        return MNP4AsyncFramer.encodeFrame(ld)
    }

    /// Number of currently unacknowledged `LT` frames awaiting `LA`.
    public var unacknowledgedCount: Int {
        unackedFrames.count
    }

    /// Retire all unacknowledged frames whose sequence numbers are cumulatively covered
    /// by `nr` in modulo-256 arithmetic (ITU-T V.42 Annex A §A.6.3).
    private mutating func acknowledgeUpTo(_ nr: UInt8) {
        guard let first = unackedFrames.first else { return }
        // Outstanding sequence numbers are consecutive, so N(R) acknowledges frames only when
        // its modulo-256 distance from the oldest one falls inside the outstanding range.
        let count = Int(nr &- first.seq) + 1
        guard count <= unackedFrames.count else { return }
        bufferedBytes -= unackedFrames.prefix(count).reduce(0) { $0 + $1.payload.count }
        unackedFrames.removeFirst(count)
        retransmitElapsed = 0
        retransmitCount = 0
    }
}
