// MNP4Framing.swift
// ARAPServer
//
// Pure-Swift, WASI-safe Microcom Networking Protocol Level 4 (MNP4) async
// octet-oriented framing, CRC-16-IBM frame check sequence, Link Protocol Data
// Unit (LPDU) codec (LR, LD, LT, LA, LN, LNA), and reliable link state machine.
//
// Authoritative Specifications:
// - ITU-T Recommendation V.42 (03/2002), Annex A ("Alternative error-correcting
//   procedure", MNP Classes 2–4), §§A.4–A.6 & Tables A.1–A.6.
// - Microcom Networking Protocol (MNP) Technical Reference, Classes 2–4.
// - Apple Computer, "Apple Remote Access Protocol (ARAP) Version 2.0 External
//   Reference Specification" (R0612LL/B, September 1994), Ch. 2 "Link Layer".

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

// MARK: - MNP4 Framing & Protocol Constants

/// Wire constants for MNP4 asynchronous octet-oriented framing and LPDU types
/// per ITU-T Recommendation V.42 Annex A (§A.4 & §A.5) and Apple ARAP 2.0 ERS Ch. 2.
public enum MNP4Constants {
    /// ASCII `SYN` (Synchronous Idle, `0x16`) — first byte of the 3-byte async
    /// start-of-frame delimiter `SYN DLE STX` (ITU-T V.42 Annex A §A.4.1).
    public static let syn: UInt8 = 0x16

    /// ASCII `DLE` (Data Link Escape, `0x10`) — transparency escape octet used in
    /// start (`SYN DLE STX`), end (`DLE ETX`), and byte-stuffing (`DLE DLE`)
    /// (ITU-T V.42 Annex A §A.4.1).
    public static let dle: UInt8 = 0x10

    /// ASCII `STX` (Start of Text, `0x02`) — third byte of `SYN DLE STX`,
    /// immediately preceding the unstuffed LPDU octets (ITU-T V.42 Annex A §A.4.1).
    public static let stx: UInt8 = 0x02

    /// ASCII `ETX` (End of Text, `0x03`) — second byte of `DLE ETX`, marking the
    /// end of the LPDU body; included in the CRC-16-IBM FCS calculation
    /// (ITU-T V.42 Annex A §A.4.2).
    public static let etx: UInt8 = 0x03

    /// CRC-16-IBM (ANSI) reflected generator polynomial (`0xA001`, representing
    /// $x^{16} + x^{15} + x^2 + 1$ bit-reversed for LSB-first async transmission)
    /// per ITU-T V.42 Annex A §A.4.2 & MNP Technical Reference.
    public static let crc16PolynomialReflected: UInt16 = 0xA001

    /// Default maximum information field length (`N401 = 256` octets) negotiated
    /// by MNP4 / ARAP 2.0 links (ITU-T V.42 Annex A §A.5.1, Parameter Type 4).
    public static let defaultMaxInfoLength: Int = 256

    /// Conservative MNP2/MNP3 baseline maximum information field length (`64` octets)
    /// used if the peer does not advertise 256-octet support (V.42 Annex A §A.5.1).
    public static let minimumMaxInfoLength: Int = 64

    /// Upper bound for an unstuffed LPDU accepted by the streaming framer to guard
    /// against unbounded memory growth on noisy serial lines (V.42 Annex A §A.4).
    public static let maxFrameLength: Int = 2048

    /// Default sliding-window size `k = 8` outstanding `LT` frames (V.42 Annex A §A.5.1, Type 3).
    public static let defaultWindowSize: UInt8 = 8

    /// MNP4 Constant Parameter 1 octet (`0x02`) immediately following the `LR` PDU type
    /// byte (ITU-T V.42 Annex A Table A.1/V.42).
    public static let lrConstantParam1: UInt8 = 0x02

    /// MNP4 Constant Parameter 2 value (Parameter Type 1, length 6) identifying
    /// MNP Classes 2–4 link capability (`01 00 00 00 00 FF`, V.42 Annex A Table A.1/V.42).
    public static let lrConstantParam2: [UInt8] = [0x01, 0x00, 0x00, 0x00, 0x00, 0xFF]

    /// Framing Mode value `0x02`: octet-oriented asynchronous framing
    /// (ITU-T V.42 Annex A Table A.1/V.42, Parameter Type 2).
    public static let framingModeOctetOriented: UInt8 = 0x02

    /// Framing Mode value `0x03`: bit-oriented synchronous framing
    /// (ITU-T V.42 Annex A Table A.1/V.42, Parameter Type 2).
    public static let framingModeBitOriented: UInt8 = 0x03

    /// Data Phase Optimization bitmask (Parameter Type 8, ITU-T V.42 Annex A Table A.1/V.42):
    /// bit 0 (`0x01`) = 256-octet max info field; bit 1 (`0x02`) = fixed-header `LT`/`LA` optimization.
    public static let optimizationMaxInfo256: UInt8 = 0x01
    public static let optimizationFixedHeaders: UInt8 = 0x02
}

// MARK: - CRC-16-IBM (ITU-T V.42 Annex A §A.4.2)

/// CRC-16-IBM (ANSI) calculator used as the 16-bit Frame Check Sequence (FCS) for
/// asynchronous octet-oriented MNP4 frames per ITU-T Recommendation V.42 Annex A §A.4.2.
///
/// Generator polynomial: $g(x) = x^{16} + x^{15} + x^2 + 1$ (`0x8005`, reflected `0xA001`).
/// Initial accumulator: `0x0000`. No final inversion.
/// Coverage: all unstuffed LPDU octets from the first byte after `SYN DLE STX` through
/// the end of the LPDU, **plus** the terminating `ETX` (`0x03`) delimiter octet.
/// Wire order: 2 octets immediately following `DLE ETX`, little-endian (LSB first, MSB second).
public enum MNP4CRC16 {
    /// Precomputed 256-entry reflected lookup table for polynomial `0xA001`.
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

    /// Advance a running CRC-16-IBM accumulator by one octet (ITU-T V.42 Annex A §A.4.2).
    public static func update(_ crc: UInt16, byte: UInt8) -> UInt16 {
        // Reflected table step: XOR incoming byte with LSB of accumulator and shift right 8.
        let index = Int((crc ^ UInt16(byte)) & 0x00FF)
        return (crc >> 8) ^ table[index]
    }

    /// Compute the complete MNP4 async FCS over an unstuffed LPDU payload, automatically
    /// folding in the trailing `ETX` (`0x03`) byte as mandated by ITU-T V.42 Annex A §A.4.2.
    public static func computeForFrame<S: Sequence>(_ unstuffedLPDU: S) -> UInt16 where S.Element == UInt8 {
        // V.42 Annex A §A.4.2: accumulator starts at 0x0000, folds every unstuffed LPDU
        // octet (excluding SYN/DLE/STX and excluding stuffed DLE escape octets), and
        // finally folds the ETX (0x03) terminator byte (excluding the DLE before ETX).
        var crc: UInt16 = 0x0000
        for b in unstuffedLPDU {
            crc = update(crc, byte: b)
        }
        crc = update(crc, byte: MNP4Constants.etx)
        return crc
    }
}

// MARK: - MNP4 Async Byte-Stuffing Framer (ITU-T V.42 Annex A §A.4)

/// Framing errors reported by `MNP4AsyncFramer` while scanning an asynchronous serial stream.
public enum MNP4FramingError: Error, Equatable, Sendable {
    /// The 16-bit CRC-16-IBM FCS trailing `DLE ETX` did not match the computed FCS.
    case crcMismatch(expected: UInt16, actual: UInt16)
    /// Unstuffed frame exceeded `MNP4Constants.maxFrameLength` before `DLE ETX` arrived.
    case frameTooLong
    /// An unexpected control byte followed `DLE` inside an active frame body.
    case unexpectedEscapeByte(UInt8)
    /// Frame ended with zero LPDU bytes between `SYN DLE STX` and `DLE ETX`.
    case emptyFrame
}

/// Event yielded by `MNP4AsyncFramer.feed(_:)` for each frame boundary encountered.
public enum MNP4FramerEvent: Equatable, Sendable {
    /// A complete, CRC-verified unstuffed LPDU ready for `MNP4LPDU.decode(_:)`.
    case frame(Data)
    /// A recoverable framing or checksum error; the framer automatically resets to `.waitSYN`.
    case error(MNP4FramingError)
}

/// Incremental, byte-by-byte asynchronous MNP4 framing encoder & decoder per
/// ITU-T Recommendation V.42 Annex A §A.4 ("Octet-oriented framing").
///
/// Wire format of a single MNP4 async frame:
/// ```
/// +------+------+------+-------------------------+------+------+---------+---------+
/// | 0x16 | 0x10 | 0x02 |   Stuffed LPDU bytes    | 0x10 | 0x03 | CRC LSB | CRC MSB |
/// | SYN  | DLE  | STX  | (0x10 -> 0x10 0x10)     | DLE  | ETX  | (V.42 Annex A)    |
/// +------+------+------+-------------------------+------+------+---------+---------+
/// ```
///
/// Feeding arbitrarily fragmented chunks (including 1 byte at a time) yields identical
/// `MNP4FramerEvent` sequences. Any noise bytes preceding `SYN DLE STX` are silently discarded.
public struct MNP4AsyncFramer: Sendable {
    private enum State: Equatable {
        case waitSYN
        case waitDLE
        case waitSTX
        case inFrame
        case afterDLE
        case readCRCLow
        case readCRCHigh(low: UInt8)
    }

    private var state: State = .waitSYN
    private var buffer: [UInt8] = []
    private var runningCRC: UInt16 = 0

    /// Create a fresh async framer positioned at `.waitSYN`.
    public init() {}

    /// Reset all parser state and discard any partially received frame.
    public mutating func reset() {
        state = .waitSYN
        buffer.removeAll(keepingCapacity: true)
        runningCRC = 0
    }

    /// True if the framer is currently positioned mid-frame (after receiving `SYN DLE STX`).
    public var isInFrame: Bool {
        switch state {
        case .waitSYN, .waitDLE, .waitSTX:
            return false
        case .inFrame, .afterDLE, .readCRCLow, .readCRCHigh:
            return true
        }
    }

    /// Encode an unstuffed LPDU into an asynchronous `SYN DLE STX ... DLE ETX CRC16` frame
    /// per ITU-T V.42 Annex A §§A.4.1–A.4.2.
    public static func encodeFrame(_ lpdu: Data) -> Data {
        // Reserve worst-case space without reallocation for typical frames.
        var out = Data()
        out.reserveCapacity(lpdu.count + 16)

        // Start-of-frame delimiter: SYN (0x16) DLE (0x10) STX (0x02).
        out.append(MNP4Constants.syn)
        out.append(MNP4Constants.dle)
        out.append(MNP4Constants.stx)

        // Compute running CRC-16-IBM over unstuffed LPDU bytes while byte-stuffing DLE (0x10).
        var crc: UInt16 = 0x0000
        for byte in lpdu {
            crc = MNP4CRC16.update(crc, byte: byte)
            if byte == MNP4Constants.dle {
                // ITU-T V.42 Annex A §A.4.1: transparency stuffing — duplicate DLE on wire;
                // only a single DLE enters the FCS calculation.
                out.append(MNP4Constants.dle)
                out.append(MNP4Constants.dle)
            } else {
                out.append(byte)
            }
        }

        // End-of-frame delimiter: DLE (0x10) ETX (0x03); ETX enters the FCS, DLE does not.
        out.append(MNP4Constants.dle)
        out.append(MNP4Constants.etx)
        crc = MNP4CRC16.update(crc, byte: MNP4Constants.etx)

        // Append 16-bit FCS little-endian (LSB first, MSB second) per V.42 Annex A §A.4.2.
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

    /// Process a single incoming octet through the V.42 Annex A §A.4 async framing DFA.
    private mutating func feedByte(_ byte: UInt8) -> MNP4FramerEvent? {
        switch state {
        case .waitSYN:
            if byte == MNP4Constants.syn {
                state = .waitDLE
            }
            return nil

        case .waitDLE:
            if byte == MNP4Constants.dle {
                state = .waitSTX
            } else if byte == MNP4Constants.syn {
                // Multiple leading SYN octets are permitted as line-sync padding.
                state = .waitDLE
            } else {
                state = .waitSYN
            }
            return nil

        case .waitSTX:
            if byte == MNP4Constants.stx {
                buffer.removeAll(keepingCapacity: true)
                runningCRC = 0x0000
                state = .inFrame
            } else if byte == MNP4Constants.syn {
                state = .waitDLE
            } else {
                state = .waitSYN
            }
            return nil

        case .inFrame:
            if byte == MNP4Constants.dle {
                state = .afterDLE
                return nil
            }
            return appendUnstuffed(byte)

        case .afterDLE:
            switch byte {
            case MNP4Constants.dle:
                // Escaped literal 0x10 inside LPDU body.
                state = .inFrame
                return appendUnstuffed(MNP4Constants.dle)
            case MNP4Constants.etx:
                // End-of-frame marker; fold ETX into running CRC and read 2-byte FCS.
                runningCRC = MNP4CRC16.update(runningCRC, byte: MNP4Constants.etx)
                state = .readCRCLow
                return nil
            case MNP4Constants.stx:
                // Aborted prior frame followed immediately by a new DLE STX start.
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

// MARK: - MNP4 Link Protocol Data Units (LPDUs)

/// MNP4 Link Protocol Data Unit (LPDU) type codes per ITU-T V.42 Annex A §A.5.
public enum MNP4LPDUType: UInt8, Equatable, Sendable {
    /// `LR` (`0x01`) — Link Request (connection establishment & parameter negotiation).
    case linkRequest = 0x01
    /// `LD` (`0x02`) — Link Disconnect (graceful teardown with reason code).
    case linkDisconnect = 0x02
    /// `LT` (`0x04`) — Link Transfer (sequenced reliable user data).
    case linkTransfer = 0x04
    /// `LA` (`0x05`) — Link Acknowledgement (cumulative ACK `N(R)` + receive credit `N(k)`).
    case linkAcknowledgement = 0x05
    /// `LN` (`0x06`) — Link Attention (out-of-band break/attention signal).
    case linkAttention = 0x06
    /// `LNA` (`0x07`) — Link Attention Acknowledgement.
    case linkAttentionAck = 0x07
}

/// Parameters negotiated in an MNP4 `LR` (Link Request) LPDU per ITU-T V.42 Annex A
/// §A.5.1 and Table A.1/V.42.
public struct MNP4LinkParameters: Equatable, Sendable {
    /// Framing mode (TLV Type 2): `0x02` = octet-oriented async, `0x03` = bit-oriented.
    public var framingMode: UInt8
    /// Maximum outstanding unacknowledged `LT` frames `k` (TLV Type 3, `1...16`).
    public var windowSize: UInt8
    /// Maximum user data octets per `LT` frame `N401` (TLV Type 4, little-endian `UInt16`).
    public var maxInfoLength: UInt16
    /// Data Phase Optimization bitmask (TLV Type 8): bit 0 = 256-byte info, bit 1 = fixed headers.
    public var optimizationFlags: UInt8
    /// Constant Parameter 2 bytes (TLV Type 1, 6 bytes identifying MNP2–4).
    public var protocolLevel: [UInt8]

    /// True if fixed-header `LT`/`LA` optimization (MNP4 Data Phase Optimization bit 1) is set.
    public var usesOptimizedHeaders: Bool {
        (optimizationFlags & MNP4Constants.optimizationFixedHeaders) != 0
    }

    /// Standard ARAP 2.0 / MNP4 octet-oriented async parameters (`k = 8`, `N401 = 256`,
    /// fixed-header + 256-byte optimization enabled).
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
    /// ITU-T V.42 Annex A §A.6.2 (select minimum window, minimum max info length, common
    /// optimization bits, and octet-oriented async framing).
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

/// Disconnect reason codes carried in an MNP4 `LD` (Link Disconnect) LPDU
/// per ITU-T V.42 Annex A §A.5.2 and Table A.2/V.42.
public enum MNP4DisconnectReason: UInt8, Equatable, Sendable {
    /// Incompatible protocol level (Constant Parameter 2 mismatch).
    case protocolLevelMismatch = 0x01
    /// Incompatible link parameters in `LR`.
    case incompatibleParameters = 0x02
    /// Invalid or unrecognized LPDU header.
    case invalidHeader = 0x03
    /// Retry limit exceeded (`N400` retransmission failure).
    case retryLimitExceeded = 0x04
    /// Inactivity timer expired.
    case inactivityTimeout = 0x05
    /// Normal user-initiated disconnect (`0xFF`, V.42 Annex A Table A.2/V.42).
    case userInitiated = 0xFF
}

/// Errors produced when decoding an unstuffed MNP4 LPDU payload.
public enum MNP4CodecError: Error, Equatable, Sendable {
    case truncatedLPDU
    case invalidHeaderLength(declared: Int, available: Int)
    case unknownLPDUType(UInt8)
    case malformedTLV
    case missingRequiredParameter(String)
}

/// Decoded MNP4 Link Protocol Data Unit (ITU-T V.42 Annex A §A.5).
public enum MNP4LPDU: Equatable, Sendable {
    /// Link Request (`0x01`) negotiating link class, framing mode, window, and max info length.
    case linkRequest(MNP4LinkParameters)
    /// Link Disconnect (`0x02`) terminating the MNP4 link with an optional user code.
    case linkDisconnect(reason: UInt8, userCode: UInt8?)
    /// Link Transfer (`0x04`) carrying sequenced user data with send sequence number `N(S)`.
    case linkTransfer(sequenceNumber: UInt8, payload: Data)
    /// Link Acknowledgement (`0x05`) acknowledging up through `N(R)` and granting credit `N(k)`.
    case linkAcknowledgement(receiveSequence: UInt8, receiveCredit: UInt8)
    /// Link Attention (`0x06`) out-of-band signal with sequence number and attention type.
    case linkAttention(sequenceNumber: UInt8, attentionType: UInt8)
    /// Link Attention Acknowledgement (`0x07`).
    case linkAttentionAck(sequenceNumber: UInt8)

    /// Encode this LPDU into its unstuffed wire representation (starting with `LI` and `Type`)
    /// per ITU-T V.42 Annex A §§A.5.1–A.5.6.
    ///
    /// - Parameter optimizedHeaders: When `true`, encodes `LT` (`LI = 2`) and `LA` (`LI = 3`)
    ///   using the compact MNP4 Data Phase Optimization header format (V.42 Annex A §A.5.3–A.5.4).
    public func encode(optimizedHeaders: Bool = false) -> Data {
        switch self {
        case .linkRequest(let params):
            // ITU-T V.42 Annex A Table A.1/V.42:
            // [LI] [0x01] [0x02] [TLV 1: protoLevel] [TLV 2: framingMode]
            // [TLV 3: k] [TLV 4: N401 (LE16)] [TLV 8: optimizationFlags]
            var body: [UInt8] = [
                MNP4LPDUType.linkRequest.rawValue,
                MNP4Constants.lrConstantParam1,
            ]
            // Type 1: Constant Parameter 2 (6 bytes)
            let protoBytes = params.protocolLevel.isEmpty ? MNP4Constants.lrConstantParam2 : params.protocolLevel
            body.append(0x01)
            body.append(UInt8(protoBytes.count))
            body.append(contentsOf: protoBytes)
            // Type 2: Framing Mode (1 byte: 0x02 = octet-oriented async)
            body.append(contentsOf: [0x02, 0x01, params.framingMode])
            // Type 3: Max outstanding LT frames k (1 byte)
            body.append(contentsOf: [0x03, 0x01, params.windowSize])
            // Type 4: Max info field length N401 (2 bytes, little-endian per V.42 Annex A)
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

        case .linkTransfer(let seq, let payload):
            var out = Data()
            if optimizedHeaders {
                // Optimized MNP4 LT header (V.42 Annex A §A.5.3): [LI=0x02, Type=0x04, N(S)]
                out.reserveCapacity(3 + payload.count)
                out.append(contentsOf: [0x02, MNP4LPDUType.linkTransfer.rawValue, seq])
            } else {
                // Standard MNP2/3/4 LT header (V.42 Annex A Table A.3):
                // [LI=0x04, Type=0x04, ParamType=0x01, ParamLen=0x01, N(S)]
                out.reserveCapacity(5 + payload.count)
                out.append(contentsOf: [0x04, MNP4LPDUType.linkTransfer.rawValue, 0x01, 0x01, seq])
            }
            out.append(payload)
            return out

        case .linkAcknowledgement(let nr, let nk):
            if optimizedHeaders {
                // Optimized MNP4 LA header (V.42 Annex A §A.5.4): [LI=0x03, Type=0x05, N(R), N(k)]
                return Data([0x03, MNP4LPDUType.linkAcknowledgement.rawValue, nr, nk])
            } else {
                // Standard LA header (V.42 Annex A Table A.4):
                // [LI=0x07, Type=0x05, 0x01, 0x01, N(R), 0x02, 0x01, N(k)]
                return Data([0x07, MNP4LPDUType.linkAcknowledgement.rawValue, 0x01, 0x01, nr, 0x02, 0x01, nk])
            }

        case .linkAttention(let seq, let attentionType):
            // ITU-T V.42 Annex A Table A.5: [LI=0x07, Type=0x06, 0x01, 0x01, seq, 0x02, 0x01, type]
            return Data([0x07, MNP4LPDUType.linkAttention.rawValue, 0x01, 0x01, seq, 0x02, 0x01, attentionType])

        case .linkAttentionAck(let seq):
            // ITU-T V.42 Annex A Table A.6: [LI=0x04, Type=0x07, 0x01, 0x01, seq]
            return Data([0x04, MNP4LPDUType.linkAttentionAck.rawValue, 0x01, 0x01, seq])
        }
    }

    /// Decode an unstuffed MNP4 LPDU payload per ITU-T V.42 Annex A §§A.5.1–A.5.6.
    /// Automatically accepts both standard TLV headers and MNP4 fixed-header optimized `LT`/`LA` formats.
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
            // Byte 2 is Constant Parameter 1 (0x02); TLV parameters begin at offset 3.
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
                    // Data Phase Framing Mode
                    if let mode = value.first {
                        params.framingMode = mode
                    }
                case 0x03:
                    // Maximum outstanding LT frames k
                    if let k = value.first, k >= 1 {
                        params.windowSize = k
                    }
                case 0x04:
                    // Maximum info field length N401 (little-endian 16-bit, or 1-byte legacy)
                    if value.count >= 2 {
                        let v = UInt16(value[0]) | (UInt16(value[1]) << 8)
                        params.maxInfoLength = max(UInt16(MNP4Constants.minimumMaxInfoLength), v)
                    } else if let v = value.first {
                        params.maxInfoLength = max(UInt16(MNP4Constants.minimumMaxInfoLength), UInt16(v))
                    }
                case 0x08:
                    // Data Phase Optimization bitmask
                    if let opt = value.first {
                        params.optimizationFlags = opt
                        if (opt & MNP4Constants.optimizationMaxInfo256) != 0 && params.maxInfoLength < 256 {
                            params.maxInfoLength = 256
                        }
                    }
                default:
                    // Ignore unknown/vendor-specific LR TLVs (e.g. MNP5 compression type 9) for forward compatibility.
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

        case .linkTransfer:
            let seq: UInt8
            if headerLen == 2 {
                // Optimized MNP4 LT format (V.42 Annex A §A.5.3): [0x02, 0x04, N(S)]
                seq = bytes[2]
            } else {
                // Standard TLV LT format: [LI, 0x04, 0x01, 0x01, N(S), ...]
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
            return .linkTransfer(sequenceNumber: seq, payload: payload)

        case .linkAcknowledgement:
            if headerLen == 3 {
                // Optimized MNP4 LA format (V.42 Annex A §A.5.4): [0x03, 0x05, N(R), N(k)]
                return .linkAcknowledgement(receiveSequence: bytes[2], receiveCredit: bytes[3])
            }
            // Standard TLV LA format: [LI, 0x05, 0x01, 0x01, N(R), 0x02, 0x01, N(k)]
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

// MARK: - MNP4 Reliable Link State Machine (ITU-T V.42 Annex A §A.6)

/// Actions emitted by `MNP4LinkStateMachine` in response to received LPDUs or outbound data.
public struct MNP4LinkStepResult: Equatable, Sendable {
    /// Complete async-framed MNP4 frames (`SYN DLE STX ... DLE ETX CRC16`) ready to transmit.
    public var framesToSend: [Data]
    /// Ordered user-data chunks delivered to the upper ARAP stream layer.
    public var deliveredData: [Data]
    /// `true` on the transition where the MNP4 link first becomes `.established`.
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

/// Pure-Swift, deterministic MNP4 reliable link state machine per ITU-T V.42 Annex A §A.6
/// (answering/server role for ARAP dial-in connections).
///
/// Manages:
/// - `LR` ↔ `LR` parameter negotiation (window size `k`, max info length `N401`, fixed headers)
/// - Modulo-256 send sequence numbering `V(S)` (starting at `1`) and receive tracking `V(R)`
/// - Cumulative `LA(N(R), N(k))` acknowledgement and unacknowledged `LT` retransmission buffer
/// - Automatic segmentation of upper-layer ARAP streams into `<= N401`-byte `LT` frames
/// - Clean `LD` teardown
public struct MNP4LinkStateMachine: Sendable {
    /// Operational state of the MNP4 link layer (ITU-T V.42 Annex A §A.6.1).
    public enum State: Equatable, Sendable {
        /// Waiting for the originating dial-in Mac to transmit its initial `LR`.
        case waitLR
        /// `LR` answered; link is active for bidirectional `LT`/`LA` transfer.
        case established
        /// Link has been disconnected via `LD`.
        case disconnected
    }

    public private(set) var state: State = .waitLR
    public let localParameters: MNP4LinkParameters
    public private(set) var negotiatedParameters: MNP4LinkParameters

    /// Next send sequence number `V(S)` to assign to an outgoing `LT` (starts at `1` per V.42 Annex A §A.6.3).
    public private(set) var nextSendSequence: UInt8 = 1
    /// Last consecutively received `LT` sequence number `V(R)` (starts at `0`, so first expected `LT` is `1`).
    public private(set) var lastReceivedSequence: UInt8 = 0
    /// Peer's most recently advertised receive credit `N(k)`.
    public private(set) var peerCredit: UInt8

    /// Unacknowledged outbound `LT` frames kept in send order for Go-Back-N retransmission.
    private var unackedFrames: [(seq: UInt8, payload: Data)] = []

    public init(localParameters: MNP4LinkParameters = .arapDefault) {
        self.localParameters = localParameters
        self.negotiatedParameters = localParameters
        self.peerCredit = localParameters.windowSize
    }

    /// Process a decoded incoming `MNP4LPDU` from the dial-in client and return outbound
    /// frames plus any delivered user payload bytes.
    public mutating func handleIncoming(_ lpdu: MNP4LPDU) -> MNP4LinkStepResult {
        var result = MNP4LinkStepResult()

        switch lpdu {
        case .linkRequest(let peerParams):
            // ITU-T V.42 Annex A §A.6.2: Answering entity negotiates the intersection of
            // capabilities, replies with its LR, resets sequence numbers, and enters data phase.
            negotiatedParameters = localParameters.negotiated(with: peerParams)
            nextSendSequence = 1
            lastReceivedSequence = 0
            peerCredit = negotiatedParameters.windowSize
            unackedFrames.removeAll()

            let wasEstablished = (state == .established)
            state = .established

            // LR is always encoded in standard TLV format (never optimized).
            let replyLPDU = MNP4LPDU.linkRequest(negotiatedParameters).encode(optimizedHeaders: false)
            result.framesToSend.append(MNP4AsyncFramer.encodeFrame(replyLPDU))
            result.linkEstablished = !wasEstablished
            return result

        case .linkTransfer(let seq, let payload):
            guard state == .established else { return result }
            let expectedSeq = lastReceivedSequence &+ 1
            if seq == expectedSeq {
                // In-order LT frame: advance V(R), deliver payload, and acknowledge with LA.
                lastReceivedSequence = seq
                if !payload.isEmpty {
                    result.deliveredData.append(payload)
                }
            }
            // Per V.42 Annex A §A.6.3: always acknowledge current V(R) so out-of-order or
            // duplicate LT frames trigger timely recovery by the peer.
            let la = MNP4LPDU.linkAcknowledgement(
                receiveSequence: lastReceivedSequence,
                receiveCredit: negotiatedParameters.windowSize
            ).encode(optimizedHeaders: negotiatedParameters.usesOptimizedHeaders)
            result.framesToSend.append(MNP4AsyncFramer.encodeFrame(la))
            return result

        case .linkAcknowledgement(let nr, let nk):
            guard state == .established else { return result }
            peerCredit = nk
            // Remove all unacknowledged frames cumulatively acknowledged through N(R) (mod 256).
            acknowledgeUpTo(nr)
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
            unackedFrames.removeAll()
            result.disconnectedReason = reason
            return result
        }
    }

    /// Segment and frame outbound upper-layer ARAP bytes into one or more MNP4 `LT` frames
    /// respecting `negotiatedParameters.maxInfoLength` (`N401`).
    public mutating func enqueueUserData(_ data: Data) -> [Data] {
        guard state == .established, !data.isEmpty else { return [] }
        let maxChunk = max(MNP4Constants.minimumMaxInfoLength, Int(negotiatedParameters.maxInfoLength))
        var outFrames: [Data] = []
        var offset = data.startIndex

        while offset < data.endIndex {
            let end = data.index(offset, offsetBy: min(maxChunk, data.distance(from: offset, to: data.endIndex)))
            let chunk = Data(data[offset..<end])
            let seq = nextSendSequence
            nextSendSequence = nextSendSequence &+ 1

            unackedFrames.append((seq: seq, payload: chunk))
            let lpdu = MNP4LPDU.linkTransfer(sequenceNumber: seq, payload: chunk)
                .encode(optimizedHeaders: negotiatedParameters.usesOptimizedHeaders)
            outFrames.append(MNP4AsyncFramer.encodeFrame(lpdu))
            offset = end
        }
        return outFrames
    }

    /// Re-encode any currently unacknowledged `LT` frames for Go-Back-N timeout retransmission
    /// per ITU-T V.42 Annex A §A.6.3 (timer `T401`).
    public func retransmitUnackedFrames() -> [Data] {
        guard state == .established else { return [] }
        return unackedFrames.map { entry in
            let lpdu = MNP4LPDU.linkTransfer(sequenceNumber: entry.seq, payload: entry.payload)
                .encode(optimizedHeaders: negotiatedParameters.usesOptimizedHeaders)
            return MNP4AsyncFramer.encodeFrame(lpdu)
        }
    }

    /// Build a framed `LD` (Link Disconnect) frame and transition the link to `.disconnected`.
    public mutating func disconnect(reason: MNP4DisconnectReason = .userInitiated) -> Data {
        state = .disconnected
        unackedFrames.removeAll()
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
        while let first = unackedFrames.first {
            // Compute unsigned modular distance from first.seq to nr.
            // If distance < 128, then nr is at or ahead of first.seq in mod-256 order.
            let delta = nr &- first.seq
            if delta < 128 {
                unackedFrames.removeFirst()
            } else {
                break
            }
        }
    }
}
