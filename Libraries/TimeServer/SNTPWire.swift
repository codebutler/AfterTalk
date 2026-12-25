// SNTPWire.swift
// TimeServer
//
// RFC 4330 SNTPv3/v4 (48-byte NTP packet) codec and 1900-01-01 NTP epoch
// timestamp conversions for stock Mac OS 8.5–9 Date & Time ("Use a Network Time Server").

import Foundation

// MARK: - SNTP / NTP Constants

public enum SNTPConstants {
    /// Standard UDP port for NTP / SNTP (RFC 4330).
    public static let defaultPort: UInt16 = 123

    /// Standard SNTP / NTP base packet length in bytes.
    public static let packetSize = 48

    /// Seconds between the NTP epoch (1900-01-01 00:00:00 UTC)
    /// and the Unix epoch (1970-01-01 00:00:00 UTC): 2,208,988,800.
    public static let ntpEpochOffsetFromUnix: Int64 = 2_208_988_800

    /// Leap Indicator = 0 (no warning).
    public static let leapNoWarning: UInt8 = 0

    /// Mode 3 = Client (RFC 4330 §4).
    public static let modeClient: UInt8 = 3

    /// Mode 4 = Server (RFC 4330 §4).
    public static let modeServer: UInt8 = 4

    /// Default stratum 1 (primary reference with `"LOCL"` uncalibrated local clock, RFC 4330 §4).
    public static let defaultStratum: UInt8 = 1

    /// Default precision (-20 ≈ 0.95 microseconds, standard for modern host clocks).
    public static let defaultPrecision: Int8 = -20

    /// 4-byte ASCII Reference Identifier `"LOCL"` (`0x4C4F434C`) per RFC 4330 §4.
    public static let referenceIDLocal: UInt32 = 0x4C4F_434C

    /// Encode a 4-character ASCII reference identifier (right-padded with NULs).
    public static func referenceID(ascii: String) -> UInt32 {
        let bytes = Array(ascii.utf8.prefix(4))
        let b0 = bytes.count > 0 ? UInt32(bytes[0]) : 0
        let b1 = bytes.count > 1 ? UInt32(bytes[1]) : 0
        let b2 = bytes.count > 2 ? UInt32(bytes[2]) : 0
        let b3 = bytes.count > 3 ? UInt32(bytes[3]) : 0
        return (b0 << 24) | (b1 << 16) | (b2 << 8) | b3
    }
}

// MARK: - 64-bit NTP Timestamp

/// RFC 4330 64-bit unsigned fixed-point NTP timestamp:
/// - 32-bit unsigned integer seconds since 1900-01-01 00:00:00 UTC
/// - 32-bit unsigned fractional second (in units of `2^-32` seconds)
public struct NTPTimestamp: Sendable, Equatable, Hashable {
    public static let zero = NTPTimestamp(seconds: 0, fraction: 0)

    public let seconds: UInt32
    public let fraction: UInt32

    public init(seconds: UInt32, fraction: UInt32) {
        self.seconds = seconds
        self.fraction = fraction
    }

    /// Create an NTP timestamp from a `Date` (UTC).
    public init(date: Date) {
        let unix = date.timeIntervalSince1970
        let wholeUnix = floor(unix)
        let frac = max(0.0, unix - wholeUnix)
        let ntpSec = Int64(wholeUnix) &+ SNTPConstants.ntpEpochOffsetFromUnix
        let secondsPart = UInt32(truncatingIfNeeded: max(0, ntpSec))
        let scaledFrac = frac * 4_294_967_296.0
        let fractionPart = UInt32(min(Double(UInt32.max), floor(scaledFrac)))
        self.seconds = secondsPart
        self.fraction = fractionPart
    }

    /// Convert this NTP timestamp back to a UTC `Date` (Era 0: 1900–2036).
    public var date: Date {
        let unixWhole = Double(Int64(seconds) - SNTPConstants.ntpEpochOffsetFromUnix)
        let fracSec = Double(fraction) / 4_294_967_296.0
        return Date(timeIntervalSince1970: unixWhole + fracSec)
    }

    /// Append 8 big-endian bytes to `data`.
    public func encode(into data: inout Data) {
        data.append(UInt8((seconds >> 24) & 0xFF))
        data.append(UInt8((seconds >> 16) & 0xFF))
        data.append(UInt8((seconds >> 8) & 0xFF))
        data.append(UInt8(seconds & 0xFF))
        data.append(UInt8((fraction >> 24) & 0xFF))
        data.append(UInt8((fraction >> 16) & 0xFF))
        data.append(UInt8((fraction >> 8) & 0xFF))
        data.append(UInt8(fraction & 0xFF))
    }

    /// Parse an 8-byte big-endian NTP timestamp starting at `offset` (relative to `data.startIndex`).
    public static func parse(_ data: Data, at offset: Int) -> NTPTimestamp? {
        guard offset >= 0, offset + 8 <= data.count else { return nil }
        let i = data.startIndex + offset
        let secs = (UInt32(data[i]) << 24)
            | (UInt32(data[i + 1]) << 16)
            | (UInt32(data[i + 2]) << 8)
            | UInt32(data[i + 3])
        let frac = (UInt32(data[i + 4]) << 24)
            | (UInt32(data[i + 5]) << 16)
            | (UInt32(data[i + 6]) << 8)
            | UInt32(data[i + 7])
        return NTPTimestamp(seconds: secs, fraction: frac)
    }
}

// MARK: - 48-byte SNTP / NTP Packet

/// RFC 4330 SNTPv3/v4 packet (48 bytes).
public struct SNTPPacket: Sendable, Equatable {
    /// 2-bit Leap Indicator (`0` = no warning, `3` = alarm/unsynchronized).
    public var leapIndicator: UInt8
    /// 3-bit NTP/SNTP Version Number (`3` for NTPv3, `4` for NTPv4).
    public var version: UInt8
    /// 3-bit Mode (`3` = client, `4` = server).
    public var mode: UInt8
    /// 8-bit Stratum (`1` = primary reference, `2...15` = secondary).
    public var stratum: UInt8
    /// 8-bit signed Poll Interval (log2 seconds).
    public var poll: Int8
    /// 8-bit signed Precision (log2 seconds, e.g. `-20`).
    public var precision: Int8
    /// 32-bit signed fixed-point Root Delay (in 16.16 seconds).
    public var rootDelay: UInt32
    /// 32-bit unsigned fixed-point Root Dispersion (in 16.16 seconds).
    public var rootDispersion: UInt32
    /// 32-bit Reference Identifier (4-char ASCII for stratum 1, IPv4 for stratum 2+).
    public var referenceID: UInt32
    /// 64-bit Reference Timestamp (last time system clock was set/corrected).
    public var referenceTimestamp: NTPTimestamp
    /// 64-bit Originate Timestamp (client's Transmit Timestamp echoed by server).
    public var originateTimestamp: NTPTimestamp
    /// 64-bit Receive Timestamp (server time when request arrived).
    public var receiveTimestamp: NTPTimestamp
    /// 64-bit Transmit Timestamp (sender time when packet departed).
    public var transmitTimestamp: NTPTimestamp

    public init(
        leapIndicator: UInt8 = SNTPConstants.leapNoWarning,
        version: UInt8 = 4,
        mode: UInt8,
        stratum: UInt8 = 0,
        poll: Int8 = 0,
        precision: Int8 = 0,
        rootDelay: UInt32 = 0,
        rootDispersion: UInt32 = 0,
        referenceID: UInt32 = 0,
        referenceTimestamp: NTPTimestamp = .zero,
        originateTimestamp: NTPTimestamp = .zero,
        receiveTimestamp: NTPTimestamp = .zero,
        transmitTimestamp: NTPTimestamp = .zero
    ) {
        self.leapIndicator = leapIndicator & 0x03
        self.version = version & 0x07
        self.mode = mode & 0x07
        self.stratum = stratum
        self.poll = poll
        self.precision = precision
        self.rootDelay = rootDelay
        self.rootDispersion = rootDispersion
        self.referenceID = referenceID
        self.referenceTimestamp = referenceTimestamp
        self.originateTimestamp = originateTimestamp
        self.receiveTimestamp = receiveTimestamp
        self.transmitTimestamp = transmitTimestamp
    }

    /// Parse an SNTP/NTP packet from raw UDP bytes (must be at least 48 bytes per RFC 4330).
    public static func parse(_ data: Data) -> SNTPPacket? {
        guard data.count >= SNTPConstants.packetSize else { return nil }
        let base = data.startIndex

        let liVnMode = data[base]
        let li = (liVnMode >> 6) & 0x03
        let vn = (liVnMode >> 3) & 0x07
        let mode = liVnMode & 0x07

        let stratum = data[base + 1]
        let poll = Int8(bitPattern: data[base + 2])
        let precision = Int8(bitPattern: data[base + 3])

        func readU32(_ offset: Int) -> UInt32 {
            let i = base + offset
            return (UInt32(data[i]) << 24)
                | (UInt32(data[i + 1]) << 16)
                | (UInt32(data[i + 2]) << 8)
                | UInt32(data[i + 3])
        }

        let rootDelay = readU32(4)
        let rootDispersion = readU32(8)
        let refID = readU32(12)

        guard let refTS = NTPTimestamp.parse(data, at: 16),
              let origTS = NTPTimestamp.parse(data, at: 24),
              let recvTS = NTPTimestamp.parse(data, at: 32),
              let xmitTS = NTPTimestamp.parse(data, at: 40) else {
            return nil
        }

        return SNTPPacket(
            leapIndicator: li,
            version: vn,
            mode: mode,
            stratum: stratum,
            poll: poll,
            precision: precision,
            rootDelay: rootDelay,
            rootDispersion: rootDispersion,
            referenceID: refID,
            referenceTimestamp: refTS,
            originateTimestamp: origTS,
            receiveTimestamp: recvTS,
            transmitTimestamp: xmitTS
        )
    }

    /// Encode this packet into its 48-byte big-endian wire representation.
    public func encode() -> Data {
        var out = Data(capacity: SNTPConstants.packetSize)
        let liVnMode = ((leapIndicator & 0x03) << 6) | ((version & 0x07) << 3) | (mode & 0x07)
        out.append(liVnMode)
        out.append(stratum)
        out.append(UInt8(bitPattern: poll))
        out.append(UInt8(bitPattern: precision))

        func appendU32(_ value: UInt32) {
            out.append(UInt8((value >> 24) & 0xFF))
            out.append(UInt8((value >> 16) & 0xFF))
            out.append(UInt8((value >> 8) & 0xFF))
            out.append(UInt8(value & 0xFF))
        }

        appendU32(rootDelay)
        appendU32(rootDispersion)
        appendU32(referenceID)

        referenceTimestamp.encode(into: &out)
        originateTimestamp.encode(into: &out)
        receiveTimestamp.encode(into: &out)
        transmitTimestamp.encode(into: &out)
        return out
    }

    /// Build a standard SNTP client request packet (mode 3).
    public static func makeClientRequest(
        version: UInt8 = 4,
        poll: Int8 = 4,
        transmitTime: Date = Date()
    ) -> SNTPPacket {
        SNTPPacket(
            leapIndicator: SNTPConstants.leapNoWarning,
            version: version,
            mode: SNTPConstants.modeClient,
            stratum: 0,
            poll: poll,
            precision: 0,
            rootDelay: 0,
            rootDispersion: 0,
            referenceID: 0,
            referenceTimestamp: .zero,
            originateTimestamp: .zero,
            receiveTimestamp: .zero,
            transmitTimestamp: NTPTimestamp(date: transmitTime)
        )
    }

    /// Build an RFC 4330 §5 server reply (mode 4) to an incoming client request (mode 3).
    ///
    /// Returns `nil` if the packet is not a valid client request (mode != 3 or version not in 1...4).
    public static func makeServerReply(
        to request: SNTPPacket,
        receiveTime: Date,
        transmitTime: Date,
        stratum: UInt8 = SNTPConstants.defaultStratum,
        referenceID: UInt32 = SNTPConstants.referenceIDLocal,
        precision: Int8 = SNTPConstants.defaultPrecision
    ) -> SNTPPacket? {
        guard request.mode == SNTPConstants.modeClient else { return nil }
        guard (1...4).contains(request.version) else { return nil }

        let rxTS = NTPTimestamp(date: receiveTime)
        let txTS = NTPTimestamp(date: transmitTime)

        return SNTPPacket(
            leapIndicator: SNTPConstants.leapNoWarning,
            version: request.version,
            mode: SNTPConstants.modeServer,
            stratum: stratum,
            poll: request.poll,
            precision: precision,
            rootDelay: 0,
            rootDispersion: 0,
            referenceID: referenceID,
            referenceTimestamp: rxTS,
            originateTimestamp: request.transmitTimestamp,
            receiveTimestamp: rxTS,
            transmitTimestamp: txTS
        )
    }
}
