// TimeLordWire.swift
// TimeServer
//
// Wire protocol codec for the Classic Mac / Apple IIgs TimeLord protocol over
// AppleTalk ATP (University of Melbourne CAP Timelord / Tardis & Netatalk timelord.c).
//
// Specification references:
// - Inside AppleTalk, Second Edition (1990), Chapter 9: AppleTalk Transaction Protocol
//   (pp. 9-1 to 9-28; Figure 9-7 "ATP packet format" p. 9-14; Control Information bits p. 9-15;
//   ALO vs. XO semantics pp. 9-5 to 9-8; max 578-byte ATP data p. 9-9)
// - Inside AppleTalk, Second Edition (1990), Appendix C: ATP parameters (p. C-10; DDP type 3)
// - University of Melbourne `Timelord 1.4` (`DRVR 45 .UMELTmld`: `process @ 0x045e..0x052c`,
//   local `Time` `0x020C` @ `0x04b0`, `TL_OK = 0x0C` @ `0x04ce..0x04de`; `host 128`: `"Boot"`,
//   `"Chsr"`, `"Prdc"`), `tardis 1.6` (`NETW 128 .UMELTrds`: `TReq|XO` @ `0x0192..0x01f4`,
//   context `0/1/2` @ `0x0268`, `_SetDateTime` `0xA03A` raw without PRAM GMT offset @ `0x02aa`),
//   and Netatalk `etc/timelord/timelord.c` wire format (`Documentation/ReverseEngineering/02-timelord-interpoll-macip.md` §2):
//   Inside DDP type 3 (ATP):
//   ```
//   Offset  Size  Field
//   0       1     ATP Control Information (bits 7..6=Func, 5=XO, 4=EOM, 3=STS, 2..0=TRel timer)
//   1       1     ATP Bitmap (TReq) / Sequence Number 0..7 (TResp) / Unused (TRel)
//   2       2     ATP Transaction ID (TID, UInt16 BE)
//   4       4     ATP User Bytes — TimeLord UInt32 BE command/status
//                   (Netatalk's ATP_HDRSIZE is 5 = 1B DDP type + 4B atphdr, so buf[0..3]
//                    in timelord.c IS the 4 ATP user bytes!)
//   8       var   ATP Data payload (0..578 bytes):
//                   - Request (TL_GETTIME = 0):
//                       Optional Tardis client info (>= 5 bytes):
//                         data[0]:    context byte (0x00 = Boot/"Boot", 0x01 = Chooser/"Chsr", 0x02 = Periodic/"Prdc")
//                         data[1..4]: client's current Mac epoch timestamp (UInt32 BE, low-mem `Time` 0x020C)
//                         data[5..]:  optional NUL-terminated MacRoman client machine name (`STR -16096`)
//                   - OK Response (TL_OK = 12):
//                       data[0..3]: server's Mac epoch timestamp since 1904-01-01 (UInt32 BE)
//                   - Error Response (TL_BAD = 10):
//                       data[0]:    Pascal string length byte (UInt8)
//                       data[1..]:  error string + trailing NUL (e.g. "Bad request!\0")
//   ```

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
import AppleTalkCore

// MARK: - Protocol Constants

/// Wire constants for the AppleTalk TimeLord protocol (CAP Timelord / Netatalk `timelord.c`).
public enum TimeLordConstants {
    /// NBP entity type registered by TimeLord servers (`<name>:TimeLord@<zone>`).
    public static let nbpType = "TimeLord"

    /// Default Dynamically Assigned Socket (DAS `128...254`, *Inside AppleTalk*, Ch. 4 p. 4-5)
    /// used in standalone mode when no explicit socket is configured.
    public static let defaultStandaloneSocket: UInt8 = 204

    /// Command code placed in ATP user bytes `0..3` requesting the current time (`TL_GETTIME = 0`).
    public static let commandGetTime: UInt32 = 0

    /// Response status code placed in ATP user bytes `0..3` indicating success (`TL_OK = 12`).
    public static let statusOK: UInt32 = 12

    /// Response status code placed in ATP user bytes `0..3` for an unsupported command (`TL_BAD = 10`).
    public static let statusBad: UInt32 = 10

    /// Seconds between the Classic Mac OS epoch (`1904-01-01 00:00:00`, *Inside Macintosh:
    /// Operating System Utilities*, Date/Time Utilities) and the Unix epoch (`1970-01-01 00:00:00`):
    /// `(66 years * 365 + 17 leap days) * 86,400 = 2,082,844,800 = 0x7C25B080`.
    public static let macEpochOffsetFromUnix: Int64 = 0x7C25_B080

    /// Default ASCII error string sent with `TL_BAD` (matches Netatalk `timelord.c`).
    public static let badRequestMessage = "Bad request!"
}

// MARK: - Time Zone Mode

/// Controls whether TimeLord timestamps represent local wall-clock time or GMT/UTC.
///
/// Verified against authentic Classic Mac binaries (`Documentation/ReverseEngineering/02-timelord-interpoll-macip.md` §2.3):
/// neither `Timelord 1.4`, `Timelord 1990`, `tardis 1.6`, `tardis 1990`, nor Netatalk `timelord.c`
/// carries a GMT offset or DST flag on the wire.
/// - `.local` (**authentic default**): Seconds since `1904-01-01 00:00:00` local wall-clock time.
///   Matches `Timelord 1.4` (`DRVR 45 @ 0x04b0`: `move.l (0x020C).w, -4(a6)` reading low-memory
///   local `Time`), `tardis 1.6` (`NETW 128 @ 0x02a6..0x02aa`: passes raw 4-byte reply directly to
///   `_SetDateTime` `0xA03A` without calling `_ReadLocation` `0xA0E4`), and Netatalk `timelord -l`.
/// - `.gmt` (opt-in): Seconds since `1904-01-01 00:00:00 GMT` (matches historical Netatalk 1.5
///   `timelord.c` line 226 behavior for non-`tardis` clients that expect UTC).
public enum TimeLordTimeZoneMode: String, Sendable, Codable, Equatable, CaseIterable {
    /// Serve UTC / GMT seconds since 1904-01-01 (opt-in; matches historical Netatalk 1.5 default).
    case gmt
    /// Serve local wall-clock seconds since 1904-01-01 (authentic default matching `Timelord 1.4`
    /// `DRVR 45 @ 0x04b0`, `tardis 1.6` `NETW 128 @ 0x02aa`, and Netatalk `timelord -l`).
    case local

    /// Human-readable label for CLI output and GUI settings controls.
    public var displayName: String {
        switch self {
        case .gmt: return "GMT / UTC"
        case .local: return "Local Time"
        }
    }
}

// MARK: - Mac Epoch Conversion

/// Bidirectional conversion between `Date` (Unix 1970 epoch) and 32-bit unsigned Classic Mac OS
/// epoch timestamps (seconds since `1904-01-01 00:00:00`, valid through `2040-02-06 06:28:15`).
public enum TimeLordEpoch {
    /// Convert a `Date` to a 32-bit unsigned Classic Mac epoch timestamp (seconds since 1904-01-01).
    ///
    /// - Parameters:
    ///   - date: Instant to encode.
    ///   - mode: `.gmt` for UTC seconds or `.local` to add `timeZone.secondsFromGMT(for: date)`.
    ///   - timeZone: Reference timezone used only when `mode == .local`.
    /// - Returns: Clamped unsigned 32-bit Mac epoch seconds (`0` for dates before 1904-01-01).
    public static func macSeconds(
        from date: Date,
        mode: TimeLordTimeZoneMode,
        timeZone: TimeZone = .current
    ) -> UInt32 {
        // Truncate sub-second precision toward negative infinity to match POSIX whole-second floor.
        let unixWhole = Int64(date.timeIntervalSince1970.rounded(.down))
        let tzOffset: Int64 = (mode == .local) ? Int64(timeZone.secondsFromGMT(for: date)) : 0
        // Shift from 1970-01-01 Unix epoch to 1904-01-01 Classic Mac epoch (+0x7C25B080 seconds).
        let macSec = unixWhole &+ tzOffset &+ TimeLordConstants.macEpochOffsetFromUnix
        if macSec <= 0 {
            return 0
        }
        return UInt32(truncatingIfNeeded: macSec)
    }

    /// Convert a 32-bit unsigned Classic Mac epoch timestamp back to a `Date`.
    ///
    /// For `.local` mode, performs a two-pass timezone offset refinement so timestamps near
    /// Daylight Saving Time (DST) transitions resolve to the accurate UTC instant.
    public static func date(
        fromMacSeconds macSeconds: UInt32,
        mode: TimeLordTimeZoneMode,
        timeZone: TimeZone = .current
    ) -> Date {
        // Shift from 1904-01-01 Mac epoch back to 1970-01-01 Unix epoch (-0x7C25B080 seconds).
        let baseUnix = Int64(macSeconds) - TimeLordConstants.macEpochOffsetFromUnix
        switch mode {
        case .gmt:
            return Date(timeIntervalSince1970: TimeInterval(baseUnix))
        case .local:
            // Approximate UTC instant first, then refine once with the offset at that instant
            // so standard/DST boundaries resolve cleanly.
            let initialGuess = Date(timeIntervalSince1970: TimeInterval(baseUnix))
            let firstOffset = Int64(timeZone.secondsFromGMT(for: initialGuess))
            let refined = Date(timeIntervalSince1970: TimeInterval(baseUnix - firstOffset))
            let secondOffset = Int64(timeZone.secondsFromGMT(for: refined))
            return Date(timeIntervalSince1970: TimeInterval(baseUnix - secondOffset))
        }
    }
}

// MARK: - Lightweight ATP Header (Inside AppleTalk Ch. 9)

/// Exact 8-byte ATP header parser and builder for TimeLord transactions per
/// *Inside AppleTalk, Second Edition*, Chapter 9 (**Figure 9-7** *ATP packet format*, p. 9-14)
/// and Appendix C (*ATP parameters*, p. C-10).
///
/// Wire layout inside DDP protocol type `3` (Ch. 9 pp. 9-13–9-15):
/// ```
/// Byte 0: Control Information: [Func:2][XO:1][EOM:1][STS:1][TRelTimeout:3]
/// Byte 1: Bitmap (in TReq) / Sequence Number 0..7 (in TResp) / Unused (in TRel)
/// Byte 2..3: Transaction ID (TID, 16-bit unsigned big-endian)
/// Byte 4..7: User Bytes (4 opaque client bytes; TimeLord carries BE UInt32 command/status)
/// Byte 8..N: ATP Data (0..578 bytes; 586 DDP max - 8 ATP header = 578, Ch. 9 p. 9-9)
/// ```
public struct TimeLordATPHeader: Sendable, Equatable {
    /// Fixed ATP header size in bytes (Ch. 9 Fig. 9-7 p. 9-14).
    public static let headerSize = 8
    /// Control Information bits 7–6 mask isolating the ATP function code (`0xC0`, Ch. 9 p. 9-15).
    public static let funcMask: UInt8 = 0xC0
    /// ATP Function Code `01` (`0x40`): Transaction Request (`TReq`, Ch. 9 p. 9-15).
    public static let funcTReq: UInt8 = 0x40
    /// ATP Function Code `10` (`0x80`): Transaction Response (`TResp`, Ch. 9 p. 9-15).
    public static let funcTResp: UInt8 = 0x80
    /// ATP Function Code `11` (`0xC0`): Transaction Release (`TRel`, Ch. 9 p. 9-15).
    public static let funcTRel: UInt8 = 0xC0
    /// Control Information bit 5 (`0x20`): Exactly-Once (`XO`) transaction mode (Ch. 9 pp. 9-6, 9-15).
    public static let flagXO: UInt8 = 0x20
    /// Control Information bit 4 (`0x10`): End-of-Message (`EOM`, valid only in `TResp`, Ch. 9 pp. 9-10, 9-15).
    public static let flagEOM: UInt8 = 0x10
    /// Control Information bit 3 (`0x08`): Send Transaction Status (`STS`, Ch. 9 pp. 9-12–9-13, 9-15).
    public static let flagSTS: UInt8 = 0x08
    /// Control Information bits 2–0 mask (`0x07`): XO `TRel` release-timer indicator (Ch. 9 p. 9-15).
    public static let trelTimeoutMask: UInt8 = 0x07

    /// Raw ATP Control Information byte (byte 0, Ch. 9 Fig. 9-7).
    public let controlInfo: UInt8
    /// Transaction bitmap (`TReq`, bit `i` = seq `i`) or packet sequence number `0...7` (`TResp`) (byte 1, Ch. 9 p. 9-10).
    public let bitmapOrSeq: UInt8
    /// 16-bit big-endian Transaction ID matching requests, responses, and releases (bytes 2–3, Ch. 9 p. 9-15).
    public let transactionID: UInt16
    /// Four ATP user bytes (bytes 4–7, Ch. 9 p. 9-15); TimeLord stores its BE `UInt32` command/status here.
    public let userBytes: (UInt8, UInt8, UInt8, UInt8)
    /// ATP data payload following the 8-byte header (`0...578` bytes, Ch. 9 p. 9-9).
    public let data: Data

    /// Create an ATP header + payload value.
    public init(
        controlInfo: UInt8,
        bitmapOrSeq: UInt8,
        transactionID: UInt16,
        userBytes: (UInt8, UInt8, UInt8, UInt8),
        data: Data
    ) {
        self.controlInfo = controlInfo
        self.bitmapOrSeq = bitmapOrSeq
        self.transactionID = transactionID
        self.userBytes = userBytes
        self.data = data
    }

    /// Masked ATP function code (`funcTReq`, `funcTResp`, or `funcTRel`; Ch. 9 p. 9-15).
    public var function: UInt8 { controlInfo & Self.funcMask }
    /// True if this packet is a `TReq` (`0x40`, Ch. 9 p. 9-15).
    public var isRequest: Bool { function == Self.funcTReq }
    /// True if this packet is a `TResp` (`0x80`, Ch. 9 p. 9-15).
    public var isResponse: Bool { function == Self.funcTResp }
    /// True if this packet is a `TRel` (`0xC0`, Ch. 9 p. 9-15).
    public var isRelease: Bool { function == Self.funcTRel }
    /// True if Exactly-Once (`XO`, bit 5) is set (Ch. 9 pp. 9-6, 9-15).
    public var isXO: Bool { (controlInfo & Self.flagXO) != 0 }
    /// True if End-of-Message (`EOM`, bit 4) is set (Ch. 9 pp. 9-10, 9-15).
    public var isEOM: Bool { (controlInfo & Self.flagEOM) != 0 }

    /// Decoded XO `TRel` release-timer duration in seconds from Control Information bits 2–0
    /// per *Inside AppleTalk, 2nd Ed.*, Ch. 9 (p. 9-15):
    /// - `000` -> `30 s` (also AppleTalk Phase 1 default)
    /// - `001` -> `60 s` (1 minute)
    /// - `010` -> `120 s` (2 minutes)
    /// - `011` -> `240 s` (4 minutes)
    /// - `100` -> `480 s` (8 minutes)
    /// - `101`–`111` -> reserved (falls back to `30 s`)
    public var trelTimeoutSeconds: TimeInterval {
        switch controlInfo & Self.trelTimeoutMask {
        case 0b000: return 30.0
        case 0b001: return 60.0
        case 0b010: return 120.0
        case 0b011: return 240.0
        case 0b100: return 480.0
        default:    return 30.0
        }
    }

    /// The 4 ATP user bytes interpreted as a big-endian 32-bit unsigned integer
    /// (TimeLord command in `TReq` or status code in `TResp`).
    public var userBytesUInt32: UInt32 {
        (UInt32(userBytes.0) << 24)
            | (UInt32(userBytes.1) << 16)
            | (UInt32(userBytes.2) << 8)
            | UInt32(userBytes.3)
    }

    /// Split a big-endian 32-bit unsigned integer into the 4 ATP user bytes.
    public static func userBytes(from value: UInt32) -> (UInt8, UInt8, UInt8, UInt8) {
        (
            UInt8((value >> 24) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8(value & 0xFF)
        )
    }

    public static func == (lhs: TimeLordATPHeader, rhs: TimeLordATPHeader) -> Bool {
        lhs.controlInfo == rhs.controlInfo
            && lhs.bitmapOrSeq == rhs.bitmapOrSeq
            && lhs.transactionID == rhs.transactionID
            && lhs.userBytes.0 == rhs.userBytes.0
            && lhs.userBytes.1 == rhs.userBytes.1
            && lhs.userBytes.2 == rhs.userBytes.2
            && lhs.userBytes.3 == rhs.userBytes.3
            && lhs.data == rhs.data
    }

    /// Parse an ATP packet (DDP protocol type `3` payload) into its 8-byte header and data body.
    /// Returns `nil` if shorter than 8 bytes (Ch. 9 Fig. 9-7 p. 9-14).
    public static func parse(_ payload: Data) -> TimeLordATPHeader? {
        guard payload.count >= headerSize else { return nil }
        let base = payload.startIndex
        // Byte 0: Control Information; Byte 1: Bitmap (TReq) or SeqNo (TResp).
        let ctrl = payload[base]
        let bitmapOrSeq = payload[base + 1]
        // Bytes 2..3: 16-bit big-endian Transaction ID (TID).
        let tid = (UInt16(payload[base + 2]) << 8) | UInt16(payload[base + 3])
        // Bytes 4..7: 4 ATP user bytes.
        let u0 = payload[base + 4]
        let u1 = payload[base + 5]
        let u2 = payload[base + 6]
        let u3 = payload[base + 7]
        // Bytes 8..N: ATP data payload.
        let body = Data(payload[(base + headerSize)...])
        return TimeLordATPHeader(
            controlInfo: ctrl,
            bitmapOrSeq: bitmapOrSeq,
            transactionID: tid,
            userBytes: (u0, u1, u2, u3),
            data: body
        )
    }

    /// Build an ATP `TReq` packet per *Inside AppleTalk, 2nd Ed.*, Ch. 9 (Fig. 9-7, pp. 9-14–9-15).
    ///
    /// Note: `EOM` (bit 4) is **never** set on `TReq` packets (`0x40` for ALO, `0x60` for XO with
    /// 30 s `TRel` timeout `000`).
    public static func buildRequest(
        transactionID: UInt16,
        xo: Bool = false,
        bitmap: UInt8 = 0x01,
        userBytes: (UInt8, UInt8, UInt8, UInt8),
        data: Data = Data()
    ) -> Data {
        var out = Data(capacity: headerSize + data.count)
        // Byte 0: TReq (0x40) | optional XO (0x20); EOM=0, STS=0, TRel timer=000 (30s).
        out.append(funcTReq | (xo ? flagXO : 0))
        // Byte 1: Transaction bitmap (bit 0 = 0x01 requests 1 response packet).
        out.append(bitmap)
        // Bytes 2..3: 16-bit BE TID.
        out.append(UInt8((transactionID >> 8) & 0xFF))
        out.append(UInt8(transactionID & 0xFF))
        // Bytes 4..7: 4 ATP user bytes.
        out.append(userBytes.0)
        out.append(userBytes.1)
        out.append(userBytes.2)
        out.append(userBytes.3)
        // Bytes 8..N: ATP data.
        out.append(data)
        return out
    }

    /// Build a single-packet ATP `TResp` (`TResp | EOM = 0x90`, seq = `0`) per Ch. 9 (pp. 9-10, 9-14–9-15).
    public static func buildResponse(
        transactionID: UInt16,
        sequenceNumber: UInt8 = 0,
        eom: Bool = true,
        userBytes: (UInt8, UInt8, UInt8, UInt8),
        data: Data
    ) -> Data {
        var out = Data(capacity: headerSize + data.count)
        // Byte 0: TResp (0x80) | optional EOM (0x10); XO=0, STS=0, bits 2..0=000.
        out.append(funcTResp | (eom ? flagEOM : 0))
        // Byte 1: Packet sequence number (0..7).
        out.append(sequenceNumber)
        // Bytes 2..3: Echoed 16-bit BE TID.
        out.append(UInt8((transactionID >> 8) & 0xFF))
        out.append(UInt8(transactionID & 0xFF))
        // Bytes 4..7: 4 ATP user bytes (TimeLord status code).
        out.append(userBytes.0)
        out.append(userBytes.1)
        out.append(userBytes.2)
        out.append(userBytes.3)
        // Bytes 8..N: ATP data.
        out.append(data)
        return out
    }

    /// Build an ATP `TRel` (`0xC0`) packet to release a responder's cached XO RspCB
    /// (*Inside AppleTalk, 2nd Ed.*, Ch. 9 pp. 9-6, 9-15, 9-23).
    public static func buildRelease(transactionID: UInt16) -> Data {
        // Ch. 9 p. 9-15: Byte 1 (bitmap/seq) and Bytes 4..7 (user bytes) are unused in TRel.
        Data([
            funcTRel,
            0x00,
            UInt8((transactionID >> 8) & 0xFF),
            UInt8(transactionID & 0xFF),
            0x00, 0x00, 0x00, 0x00,
        ])
    }
}

// MARK: - TimeLord Request & Response

/// Invocation context reported by University of Melbourne `tardis` Classic Mac clients in
/// `data[0]` of `TL_GETTIME` ATP requests.
///
/// Verified against `tardis 1.6` (`NETW 128 @ 0x0268`, `DRVR 45`) and `Timelord 1.4` (`host 128`
/// status table strings `"Boot"`, `"Chsr"`, `"Prdc"` — `Documentation/ReverseEngineering/02-timelord-interpoll-macip.md` §2.2).
public enum TimeLordRequestContext: String, Sendable, Equatable {
    /// Client requested time automatically during Mac OS startup (`data[0] == 0x00`, `Timelord 1.4` `"Boot"`).
    case atBoot = "at boot"
    /// User triggered time sync manually in the Chooser / Tardis RDEV (`data[0] == 0x01`, `Timelord 1.4` `"Chsr"`).
    case inChooser = "in chooser"
    /// Background periodic sync triggered by `tardis 1.6` `DRVR 45` (`data[0] == 0x02`, `Timelord 1.4` `"Prdc"`).
    case periodic = "periodic"

    /// Decode the 1-byte `context` / `when` field (`data[0]`) from a `tardis 1.6` `TL_GETTIME` payload
    /// (`0x00` = `.atBoot`, `0x01` = `.inChooser`, `0x02` = `.periodic`; unknown non-zero values fall
    /// back to `.inChooser` for Netatalk `timelord.c` compatibility).
    public init(wireByte: UInt8) {
        switch wireByte {
        case 0x00: self = .atBoot
        case 0x01: self = .inChooser
        case 0x02: self = .periodic
        default:   self = .inChooser
        }
    }

    /// Raw 1-byte wire value written at `data[0]` of a `tardis 1.6` `TL_GETTIME` request
    /// (`NETW 128 @ 0x0268`: `0x00` = boot, `0x01` = Chooser, `0x02` = periodic).
    public var wireByte: UInt8 {
        switch self {
        case .atBoot:    return 0x00
        case .inChooser: return 0x01
        case .periodic:  return 0x02
        }
    }

    /// Four-character status tag matching `Timelord 1.4` `host 128` (`"Boot"`, `"Chsr"`, `"Prdc"`).
    public var timelordTag: String {
        switch self {
        case .atBoot:    return "Boot"
        case .inChooser: return "Chsr"
        case .periodic:  return "Prdc"
        }
    }
}

/// Decoded TimeLord ATP request parsed from an incoming `TReq` (`Timelord 1.4` `DRVR 45 @ 0x045e`,
/// `tardis 1.6` `NETW 128 @ 0x0192..0x0268`, and Netatalk `timelord.c`).
public struct TimeLordRequest: Sendable, Equatable {
    /// Big-endian `UInt32` command from ATP user bytes `0..3` (`TimeLordConstants.commandGetTime = 0`).
    public let command: UInt32
    /// Optional Tardis client invocation context (`at boot`, `in chooser`, or `periodic`), present when `data.count >= 5`.
    public let context: TimeLordRequestContext?
    /// Optional client local Mac epoch timestamp (seconds since 1904-01-01, low-mem `Time` `0x020C`) reported by Tardis.
    public let clientMacTime: UInt32?
    /// Optional MacRoman client machine name reported by Tardis (`data[5..]`, NUL-terminated `STR -16096`).
    public let clientName: String?

    /// Create a decoded TimeLord request record.
    public init(
        command: UInt32,
        context: TimeLordRequestContext? = nil,
        clientMacTime: UInt32? = nil,
        clientName: String? = nil
    ) {
        self.command = command
        self.context = context
        self.clientMacTime = clientMacTime
        self.clientName = clientName
    }

    /// Parse a TimeLord request from an ATP `TReq` header + payload.
    ///
    /// Matches `Timelord 1.4` (`DRVR 45` `process @ 0x045e..0x052c`), `tardis 1.6` (`NETW 128
    /// @ 0x0208..0x0268`), and Netatalk `timelord.c`:
    /// - ATP `userBytes[0..3]` is the big-endian `UInt32` command (`TL_GETTIME = 0`).
    /// - Optional Tardis client metadata follows in `atp.data` when `data.count >= 5`:
    ///   - `data[0]`: context byte (`0x00` = Boot / `"Boot"`, `0x01` = Chooser / `"Chsr"`,
    ///     `0x02` = Periodic / `"Prdc"`)
    ///   - `data[1..4]`: client's current Classic Mac epoch timestamp (`UInt32` BE from low-mem `Time` `0x020C`)
    ///   - `data[5..]`: optional NUL-terminated MacRoman client machine name (`STR -16096`, when `data.count > 5`)
    public static func parse(atpHeader: TimeLordATPHeader) -> TimeLordRequest {
        let command = atpHeader.userBytesUInt32
        let data = atpHeader.data
        // Minimal TimeLord requests carry only the 4 ATP user bytes and an empty ATP data body.
        guard data.count >= 5 else {
            return TimeLordRequest(command: command)
        }
        let base = data.startIndex
        // data[0]: 0x00 = Boot ("Boot"), 0x01 = Chooser ("Chsr"), 0x02 = Periodic ("Prdc")
        // (`tardis 1.6` `NETW 128 @ 0x0268`, `Timelord 1.4` `host 128`).
        let context = TimeLordRequestContext(wireByte: data[base])
        // data[1..4]: 32-bit big-endian client Mac epoch timestamp before adjustment (`tardis 1.6` `0x024c..0x025c`).
        let clientTime = (UInt32(data[base + 1]) << 24)
            | (UInt32(data[base + 2]) << 16)
            | (UInt32(data[base + 3]) << 8)
            | UInt32(data[base + 4])

        // data[5..]: optional NUL-terminated MacRoman client computer name (`STR -16096`, `0x0208..0x0246`).
        var name: String? = nil
        if data.count > 5 {
            let nameSlice = data[(base + 5)...]
            let rawBytes: Data.SubSequence
            if let nul = nameSlice.firstIndex(of: 0) {
                rawBytes = nameSlice[..<nul]
            } else {
                rawBytes = nameSlice
            }
            if !rawBytes.isEmpty {
                let decoded = trimControlScalars(AppleTalkNameCodec.decode(Data(rawBytes)))
                if !decoded.isEmpty {
                    name = decoded
                }
            }
        }

        return TimeLordRequest(
            command: command,
            context: context,
            clientMacTime: clientTime,
            clientName: name
        )
    }

    /// Build a complete ATP `TReq` payload for `TL_GETTIME` (for CLI queries and automated tests).
    ///
    /// When `clientMacTime` is provided, appends the `tardis 1.6` (`NETW 128 @ 0x0208..0x0268`)
    /// metadata block (`context`, 4-byte BE `clientMacTime`, optional MacRoman `clientName`, and
    /// terminating `0x00`). If `context` is `nil`, falls back to `atBoot ? .atBoot : .inChooser`.
    public static func buildGetTimeATPRequest(
        transactionID: UInt16,
        xo: Bool = false,
        atBoot: Bool = false,
        context: TimeLordRequestContext? = nil,
        clientMacTime: UInt32? = nil,
        clientName: String? = nil
    ) -> Data {
        var payload = Data()
        if let clientMacTime {
            // Tardis 1.6 (`NETW 128 @ 0x0208..0x0268`): [context:1][clientMacTime:4 BE][clientName:var][NUL:1].
            let effectiveContext = context ?? (atBoot ? .atBoot : .inChooser)
            payload.append(effectiveContext.wireByte)
            payload.append(UInt8((clientMacTime >> 24) & 0xFF))
            payload.append(UInt8((clientMacTime >> 16) & 0xFF))
            payload.append(UInt8((clientMacTime >> 8) & 0xFF))
            payload.append(UInt8(clientMacTime & 0xFF))
            if let clientName, !clientName.isEmpty {
                payload.append(contentsOf: AppleTalkNameCodec.encode(clientName))
            }
            payload.append(0x00)
        }
        return TimeLordATPHeader.buildRequest(
            transactionID: transactionID,
            xo: xo,
            bitmap: 0x01,
            userBytes: TimeLordATPHeader.userBytes(from: TimeLordConstants.commandGetTime),
            data: payload
        )
    }
}

/// Encoded/decoded TimeLord ATP response (`TL_OK = 12` or `TL_BAD = 10` per Netatalk `timelord.c`).
public enum TimeLordResponse: Sendable, Equatable {
    /// Successful response (`TL_OK = 12`) carrying the 32-bit unsigned Classic Mac epoch timestamp.
    case ok(macTimestamp: UInt32)
    /// Error response (`TL_BAD = 10`) carrying a Pascal-prefixed, NUL-terminated error string.
    case bad(message: String)

    /// Encode this response as a single-packet ATP `TResp` (`0x90`, seq `0`, matching `transactionID`).
    public func encodeATPResponse(transactionID: UInt16) -> Data {
        switch self {
        case .ok(let macTimestamp):
            // TL_OK: ATP user bytes = 12 (0x0000000C); ATP data = 4-byte BE Mac epoch seconds.
            let data = Data([
                UInt8((macTimestamp >> 24) & 0xFF),
                UInt8((macTimestamp >> 16) & 0xFF),
                UInt8((macTimestamp >> 8) & 0xFF),
                UInt8(macTimestamp & 0xFF),
            ])
            return TimeLordATPHeader.buildResponse(
                transactionID: transactionID,
                sequenceNumber: 0,
                eom: true,
                userBytes: TimeLordATPHeader.userBytes(from: TimeLordConstants.statusOK),
                data: data
            )

        case .bad(let message):
            // TL_BAD: ATP user bytes = 10 (0x0000000A); ATP data = [len:1][ASCII msg][0x00].
            // Matches Netatalk `timelord.c` Pascal+C hybrid error string framing.
            let encoded = Array(message.utf8.prefix(255))
            var data = Data(capacity: encoded.count + 2)
            data.append(UInt8(encoded.count))
            data.append(contentsOf: encoded)
            data.append(0x00)
            return TimeLordATPHeader.buildResponse(
                transactionID: transactionID,
                sequenceNumber: 0,
                eom: true,
                userBytes: TimeLordATPHeader.userBytes(from: TimeLordConstants.statusBad),
                data: data
            )
        }
    }

    /// Parse a TimeLord response from an ATP `TResp` header + payload.
    ///
    /// Returns `nil` if the ATP packet is not a `TResp`, carries an unknown status code in
    /// user bytes `0..3`, or has a truncated `TL_OK` timestamp (< 4 bytes).
    public static func parse(atpHeader: TimeLordATPHeader) -> TimeLordResponse? {
        guard atpHeader.isResponse else { return nil }
        let status = atpHeader.userBytesUInt32
        switch status {
        case TimeLordConstants.statusOK:
            // TL_OK requires a 4-byte big-endian Mac epoch timestamp in data[0..3].
            guard atpHeader.data.count >= 4 else { return nil }
            let base = atpHeader.data.startIndex
            let ts = (UInt32(atpHeader.data[base]) << 24)
                | (UInt32(atpHeader.data[base + 1]) << 16)
                | (UInt32(atpHeader.data[base + 2]) << 8)
                | UInt32(atpHeader.data[base + 3])
            return .ok(macTimestamp: ts)

        case TimeLordConstants.statusBad:
            // TL_BAD carries [len:1][msg:len][optional NUL]; clamp length to available payload.
            let data = atpHeader.data
            if data.count >= 2 {
                let base = data.startIndex
                let pascalLen = Int(data[base])
                let available = data.count - 1
                let count = min(pascalLen, available)
                var slice = data[(base + 1)..<(base + 1 + count)]
                // Strip any trailing NUL if the sender included the NUL byte in the Pascal length.
                while slice.last == 0 {
                    slice = slice.dropLast()
                }
                let msg = String(decoding: slice, as: UTF8.self)
                return .bad(message: msg)
            }
            return .bad(message: "")

        default:
            return nil
        }
    }
}

// MARK: - Private Scalar Helpers

/// Strip leading and trailing Unicode control scalars (`Cc`, including ASCII `0x00...0x1F` and `0x7F`)
/// without relying on `CharacterSet` so `TimeLordWire` stays WASI-compatible.
private func trimControlScalars(_ text: String) -> String {
    let scalars = text.unicodeScalars
    guard let first = scalars.firstIndex(where: { $0.properties.generalCategory != .control }),
          let last = scalars.lastIndex(where: { $0.properties.generalCategory != .control }) else {
        return ""
    }
    return String(scalars[first...last])
}
