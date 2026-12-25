// TimeLordWire.swift
// TimeServer
//
// Wire protocol codec for the Classic Mac / Apple IIgs TimeLord protocol over
// AppleTalk ATP (University of Melbourne CAP Timelord / Tardis & Netatalk timelord.c).
//
// Wire layout inside DDP type 3 (ATP):
//   Bytes 0..3:  ATP header (controlInfo, bitmap/seqNo, TID BE16)
//   Bytes 4..7:  ATP userBytes (4 bytes) — carries big-endian UInt32 command/status
//                (Netatalk's ATP_HDRSIZE is 5 = 1-byte DDP type + 4-byte atphdr,
//                 so buf[0..3] in timelord.c IS the 4 ATP userBytes!)
//   Bytes 8..N:  ATP data payload:
//     - Request (TL_GETTIME = 0):
//         Optional Tardis client info (>= 6 bytes):
//           data[0]:    context byte (0 = at boot, non-zero = in Chooser)
//           data[1..4]: client's current Mac epoch timestamp (UInt32 BE)
//           data[5..]:  NUL-terminated client machine name
//     - OK Response (TL_OK = 12):
//         data[0..3]: server's Mac epoch timestamp since 1904-01-01 (UInt32 BE)
//     - Error Response (TL_BAD = 10):
//         data[0]:    length byte (UInt8)
//         data[1..]:  NUL-terminated ASCII error string (e.g. "Bad request!\0")

import Foundation
import AppleTalkCore

// MARK: - Protocol Constants

public enum TimeLordConstants {
    /// NBP entity type registered by TimeLord servers (`<name>:TimeLord@<zone>`).
    public static let nbpType = "TimeLord"

    /// Default static DDP socket used in standalone mode when no dynamic socket is assigned.
    public static let defaultStandaloneSocket: UInt8 = 204

    /// Command code for requesting the current time (`TL_GETTIME = 0`).
    public static let commandGetTime: UInt32 = 0

    /// Response status code indicating success (`TL_OK = 12`).
    public static let statusOK: UInt32 = 12

    /// Response status code indicating an unsupported/malformed command (`TL_BAD = 10`).
    public static let statusBad: UInt32 = 10

    /// Seconds between the Classic Mac OS epoch (1904-01-01 00:00:00)
    /// and the Unix epoch (1970-01-01 00:00:00): `0x7C25B080` = 2,082,844,800.
    public static let macEpochOffsetFromUnix: Int64 = 0x7C25_B080

    /// Default error string sent with `TL_BAD` (matches Netatalk `timelord.c`).
    public static let badRequestMessage = "Bad request!"
}

// MARK: - Time Zone Mode

/// Controls whether TimeLord timestamps represent GMT/UTC or the host's local wall-clock time.
///
/// - `.gmt`: Seconds since 1904-01-01 00:00:00 GMT (Netatalk `timelord` default; best for
///   System 7.1–8.1 Macs with timezone configured in Map / Date & Time).
/// - `.local`: Seconds since 1904-01-01 00:00:00 local time (Netatalk `timelord -l`; best for
///   System 6 and Macs without a PRAM GMT offset).
public enum TimeLordTimeZoneMode: String, Sendable, Codable, Equatable, CaseIterable {
    case gmt
    case local

    public var displayName: String {
        switch self {
        case .gmt: return "GMT / UTC"
        case .local: return "Local Time"
        }
    }
}

// MARK: - Mac Epoch Conversion

public enum TimeLordEpoch {
    /// Convert a `Date` to a 32-bit unsigned Classic Mac epoch timestamp (seconds since 1904-01-01).
    public static func macSeconds(
        from date: Date,
        mode: TimeLordTimeZoneMode,
        timeZone: TimeZone = .current
    ) -> UInt32 {
        let unixWhole = Int64(floor(date.timeIntervalSince1970))
        let tzOffset: Int64 = (mode == .local) ? Int64(timeZone.secondsFromGMT(for: date)) : 0
        let macSec = unixWhole &+ tzOffset &+ TimeLordConstants.macEpochOffsetFromUnix
        if macSec <= 0 {
            return 0
        }
        return UInt32(truncatingIfNeeded: macSec)
    }

    /// Convert a 32-bit unsigned Classic Mac epoch timestamp back to a `Date`.
    ///
    /// For `.local` mode, subtracts the host timezone offset (resolving DST transitions accurately).
    public static func date(
        fromMacSeconds macSeconds: UInt32,
        mode: TimeLordTimeZoneMode,
        timeZone: TimeZone = .current
    ) -> Date {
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

/// Exact 8-byte ATP header parser/builder for TimeLord transactions.
public struct TimeLordATPHeader: Sendable, Equatable {
    public static let headerSize = 8
    public static let funcMask: UInt8 = 0xC0
    public static let funcTReq: UInt8 = 0x40
    public static let funcTResp: UInt8 = 0x80
    public static let funcTRel: UInt8 = 0xC0
    public static let flagXO: UInt8 = 0x20
    public static let flagEOM: UInt8 = 0x10
    public static let flagSTS: UInt8 = 0x08

    public let controlInfo: UInt8
    public let bitmapOrSeq: UInt8
    public let transactionID: UInt16
    public let userBytes: (UInt8, UInt8, UInt8, UInt8)
    public let data: Data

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

    public var function: UInt8 { controlInfo & Self.funcMask }
    public var isRequest: Bool { function == Self.funcTReq }
    public var isResponse: Bool { function == Self.funcTResp }
    public var isRelease: Bool { function == Self.funcTRel }
    public var isXO: Bool { (controlInfo & Self.flagXO) != 0 }
    public var isEOM: Bool { (controlInfo & Self.flagEOM) != 0 }

    /// The 4 ATP user bytes interpreted as a big-endian 32-bit unsigned integer.
    public var userBytesUInt32: UInt32 {
        (UInt32(userBytes.0) << 24)
            | (UInt32(userBytes.1) << 16)
            | (UInt32(userBytes.2) << 8)
            | UInt32(userBytes.3)
    }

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

    public static func parse(_ payload: Data) -> TimeLordATPHeader? {
        guard payload.count >= headerSize else { return nil }
        let base = payload.startIndex
        let ctrl = payload[base]
        let bitmapOrSeq = payload[base + 1]
        let tid = (UInt16(payload[base + 2]) << 8) | UInt16(payload[base + 3])
        let u0 = payload[base + 4]
        let u1 = payload[base + 5]
        let u2 = payload[base + 6]
        let u3 = payload[base + 7]
        let body = Data(payload[(base + headerSize)...])
        return TimeLordATPHeader(
            controlInfo: ctrl,
            bitmapOrSeq: bitmapOrSeq,
            transactionID: tid,
            userBytes: (u0, u1, u2, u3),
            data: body
        )
    }

    /// Build an ATP TReq packet (EOM is never set on TReq per Inside AppleTalk Ch. 9).
    public static func buildRequest(
        transactionID: UInt16,
        xo: Bool = false,
        bitmap: UInt8 = 0x01,
        userBytes: (UInt8, UInt8, UInt8, UInt8),
        data: Data = Data()
    ) -> Data {
        var out = Data(capacity: headerSize + data.count)
        out.append(funcTReq | (xo ? flagXO : 0))
        out.append(bitmap)
        out.append(UInt8((transactionID >> 8) & 0xFF))
        out.append(UInt8(transactionID & 0xFF))
        out.append(userBytes.0)
        out.append(userBytes.1)
        out.append(userBytes.2)
        out.append(userBytes.3)
        out.append(data)
        return out
    }

    /// Build a single-packet ATP TResp (`TResp | EOM = 0x90`, seq = 0).
    public static func buildResponse(
        transactionID: UInt16,
        sequenceNumber: UInt8 = 0,
        eom: Bool = true,
        userBytes: (UInt8, UInt8, UInt8, UInt8),
        data: Data
    ) -> Data {
        var out = Data(capacity: headerSize + data.count)
        out.append(funcTResp | (eom ? flagEOM : 0))
        out.append(sequenceNumber)
        out.append(UInt8((transactionID >> 8) & 0xFF))
        out.append(UInt8(transactionID & 0xFF))
        out.append(userBytes.0)
        out.append(userBytes.1)
        out.append(userBytes.2)
        out.append(userBytes.3)
        out.append(data)
        return out
    }

    /// Build an ATP TRel packet to release an XO transaction.
    public static func buildRelease(transactionID: UInt16) -> Data {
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

public enum TimeLordRequestContext: String, Sendable, Equatable {
    case atBoot = "at boot"
    case inChooser = "in chooser"
}

/// Decoded TimeLord ATP request.
public struct TimeLordRequest: Sendable, Equatable {
    public let command: UInt32
    public let context: TimeLordRequestContext?
    public let clientMacTime: UInt32?
    public let clientName: String?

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

    /// Parse a TimeLord request from an ATP TReq header + payload.
    ///
    /// Matches Netatalk `timelord.c`:
    /// - `userBytes` (first 4 bytes after `atphdr`) is the big-endian `UInt32` command (`TL_GETTIME = 0`).
    /// - Optional Tardis metadata follows in `atp.data` when `4 + atp.data.count > 5` (i.e. `data.count >= 6`):
    ///   `data[0]` = context (`0` = at boot, non-zero = in chooser),
    ///   `data[1..4]` = client's current Mac timestamp (UInt32 BE),
    ///   `data[5..]` = NUL-terminated client machine name.
    public static func parse(atpHeader: TimeLordATPHeader) -> TimeLordRequest {
        let command = atpHeader.userBytesUInt32
        let data = atpHeader.data
        guard data.count >= 5 else {
            return TimeLordRequest(command: command)
        }
        let base = data.startIndex
        let context: TimeLordRequestContext = (data[base] == 0) ? .atBoot : .inChooser
        let clientTime = (UInt32(data[base + 1]) << 24)
            | (UInt32(data[base + 2]) << 16)
            | (UInt32(data[base + 3]) << 8)
            | UInt32(data[base + 4])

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
                let decoded = AppleTalkNameCodec.decode(Data(rawBytes))
                    .trimmingCharacters(in: .controlCharacters)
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

    /// Build a complete ATP TReq payload for `TL_GETTIME` (for clients and tests).
    public static func buildGetTimeATPRequest(
        transactionID: UInt16,
        xo: Bool = false,
        atBoot: Bool = false,
        clientMacTime: UInt32? = nil,
        clientName: String? = nil
    ) -> Data {
        var payload = Data()
        if let clientMacTime {
            payload.append(atBoot ? 0x00 : 0x01)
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

/// Encoded/decoded TimeLord ATP response.
public enum TimeLordResponse: Sendable, Equatable {
    case ok(macTimestamp: UInt32)
    case bad(message: String)

    /// Encode this response as a single-packet ATP TResp (`0x90`, seq 0, matching TID).
    public func encodeATPResponse(transactionID: UInt16) -> Data {
        switch self {
        case .ok(let macTimestamp):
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

    /// Parse a TimeLord response from an ATP TResp header + payload.
    public static func parse(atpHeader: TimeLordATPHeader) -> TimeLordResponse? {
        guard atpHeader.isResponse else { return nil }
        let status = atpHeader.userBytesUInt32
        switch status {
        case TimeLordConstants.statusOK:
            guard atpHeader.data.count >= 4 else { return nil }
            let base = atpHeader.data.startIndex
            let ts = (UInt32(atpHeader.data[base]) << 24)
                | (UInt32(atpHeader.data[base + 1]) << 16)
                | (UInt32(atpHeader.data[base + 2]) << 8)
                | UInt32(atpHeader.data[base + 3])
            return .ok(macTimestamp: ts)

        case TimeLordConstants.statusBad:
            let data = atpHeader.data
            if data.count >= 2 {
                let base = data.startIndex
                let pascalLen = Int(data[base])
                let available = data.count - 1
                let count = min(pascalLen, available)
                let slice = data[(base + 1)..<(base + 1 + count)]
                let msg = String(decoding: slice, as: UTF8.self)
                return .bad(message: msg)
            }
            return .bad(message: "")

        default:
            return nil
        }
    }
}
