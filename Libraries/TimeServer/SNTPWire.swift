// SNTPWire.swift
// TimeServer
//
// RFC 4330 SNTPv3/v4 and RFC 5905 NTPv4 48-byte packet codec and 1900-01-01 NTP
// epoch timestamp conversions for stock Mac OS 8.5–9 Date & Time
// ("Use a Network Time Server").
//
// Specification references:
// - RFC 4330: Simple Network Time Protocol (SNTP) Version 4 for IPv4, IPv6 and OSI (D. Mills, Jan 2006)
//   - §3: NTP Timestamp Format (64-bit unsigned fixed-point, 1900-01-01 00:00:00 UTC epoch)
//   - §4: Message Format (48-byte base header, UDP port 123, LI/VN/Mode, Stratum, RefID "LOCL")
//   - §5: SNTP Client Operations (mode 3 requests)
//   - §6: SNTP Server Operations (stateless mode 4 replies echoing VN, Poll, and Transmit -> Originate)
// - RFC 5905: Network Time Protocol Version 4 (June 2010)
//   - §6: Data Types (NTP Timestamp Format & Era 0 wrap on 2036-02-07 06:28:16 UTC)
//   - §7.2–§7.3: Packet Header Format & Variables
//   - §8: On-Wire Protocol (T1 Originate, T2 Receive, T3 Transmit, T4 Destination exchange)

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

// MARK: - SNTP / NTP Constants

/// Wire constants for RFC 4330 SNTPv4 and RFC 5905 NTPv4 packets.
public enum SNTPConstants {
    /// Well-known UDP port for NTP / SNTP (RFC 4330 §4; RFC 5905 §7.2: UDP port 123).
    public static let defaultPort: UInt16 = 123

    /// Standard SNTP / NTP base header size in octets without optional extensions/MAC
    /// (RFC 4330 §4; RFC 5905 §7.2: 48 bytes).
    public static let packetSize = 48

    /// Seconds between the NTP Era 0 prime epoch (`1900-01-01 00:00:00 UTC`)
    /// and the Unix epoch (`1970-01-01 00:00:00 UTC`):
    /// `(70 years * 365 + 17 leap days) * 86,400 = 2,208,988,800` (RFC 4330 §3; RFC 5905 §6).
    public static let ntpEpochOffsetFromUnix: Int64 = 2_208_988_800

    /// Leap Indicator `0` (`0b00`): no leap-second warning (RFC 4330 §4; RFC 5905 §7.3).
    public static let leapNoWarning: UInt8 = 0

    /// Packet Mode `3`: Client request (RFC 4330 §4; RFC 5905 §7.3 Table 1).
    public static let modeClient: UInt8 = 3

    /// Packet Mode `4`: Server reply (RFC 4330 §4; RFC 5905 §7.3 Table 1).
    public static let modeServer: UInt8 = 4

    /// Default stratum `1` (primary reference paired with `"LOCL"` uncalibrated local clock,
    /// per RFC 4330 §4 & §6 recommendations for stateless SNTP servers).
    public static let defaultStratum: UInt8 = 1

    /// Default signed log2 clock precision (`-20` => `2^-20 ≈ 0.95 µs`, RFC 4330 §4; RFC 5905 §7.3).
    public static let defaultPrecision: Int8 = -20

    /// 4-octet ASCII Reference Identifier `"LOCL"` (`0x4C4F434C`: uncalibrated local clock)
    /// for stratum 1 servers per RFC 4330 §4 Table (Reference Identifiers) and RFC 5905 §7.3 Fig. 12.
    public static let referenceIDLocal: UInt32 = 0x4C4F_434C

    /// Encode a 1–4 character ASCII Reference Identifier (left-aligned, NUL-padded on the right)
    /// for stratum 0/1 packets per RFC 4330 §4 and RFC 5905 §7.3.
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

/// RFC 4330 §3 / RFC 5905 §6 64-bit unsigned fixed-point NTP timestamp:
/// ```
///  0                   1                   2                   3
///  0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1
/// +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
/// |                     Seconds (32-bit BE)                       |
/// +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
/// |                 Seconds Fraction (32-bit BE)                  |
/// +-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
/// ```
/// - `seconds`: 32-bit unsigned integer seconds since `1900-01-01 00:00:00 UTC` (Era 0 wraps on
///   `2036-02-07 06:28:16 UTC`, RFC 4330 §3 / RFC 5905 §6).
/// - `fraction`: 32-bit unsigned fractional second in units of `2^-32` seconds (~232 picoseconds).
public struct NTPTimestamp: Sendable, Equatable, Hashable {
    /// Zero timestamp (`0.0`), representing an unspecified/unset timestamp field (RFC 4330 §4).
    public static let zero = NTPTimestamp(seconds: 0, fraction: 0)

    /// Integer seconds since `1900-01-01 00:00:00 UTC` modulo `2^32`.
    public let seconds: UInt32
    /// Fractional second scaled by `2^32` (`0x8000_0000` == `0.5 s`).
    public let fraction: UInt32

    /// Create an NTP timestamp from explicit 32-bit integer and fractional components.
    public init(seconds: UInt32, fraction: UInt32) {
        self.seconds = seconds
        self.fraction = fraction
    }

    /// Create an NTP timestamp from a UTC `Date` (RFC 4330 §3; RFC 5905 §6).
    public init(date: Date) {
        let unix = date.timeIntervalSince1970
        // Separate whole seconds (floor toward -infinity) and [0.0, 1.0) fractional part.
        let wholeUnix = unix.rounded(.down)
        let frac = max(0.0, unix - wholeUnix)
        // Shift from Unix 1970 epoch to NTP 1900 epoch (+2,208,988,800 s).
        let ntpSec = Int64(wholeUnix) &+ SNTPConstants.ntpEpochOffsetFromUnix
        let secondsPart = UInt32(truncatingIfNeeded: max(0, ntpSec))
        // Scale fractional second by 2^32 (4,294,967,296) per RFC 4330 §3 / RFC 5905 §6.
        let scaledFrac = frac * 4_294_967_296.0
        let fractionPart = UInt32(min(Double(UInt32.max), scaledFrac.rounded(.down)))
        self.seconds = secondsPart
        self.fraction = fractionPart
    }

    /// Convert this NTP timestamp back to a UTC `Date` (Era 0: `1900-01-01` through `2036-02-07`,
    /// RFC 4330 §3 / RFC 5905 §6).
    public var date: Date {
        let unixWhole = Double(Int64(seconds) - SNTPConstants.ntpEpochOffsetFromUnix)
        let fracSec = Double(fraction) / 4_294_967_296.0
        return Date(timeIntervalSince1970: unixWhole + fracSec)
    }

    /// Append the 8-byte big-endian wire representation to `data` (RFC 4330 §3).
    public func encode(into data: inout Data) {
        // Bytes 0..3: 32-bit big-endian integer seconds.
        data.append(UInt8((seconds >> 24) & 0xFF))
        data.append(UInt8((seconds >> 16) & 0xFF))
        data.append(UInt8((seconds >> 8) & 0xFF))
        data.append(UInt8(seconds & 0xFF))
        // Bytes 4..7: 32-bit big-endian fractional seconds (units of 2^-32 s).
        data.append(UInt8((fraction >> 24) & 0xFF))
        data.append(UInt8((fraction >> 16) & 0xFF))
        data.append(UInt8((fraction >> 8) & 0xFF))
        data.append(UInt8(fraction & 0xFF))
    }

    /// Parse an 8-byte big-endian NTP timestamp starting at `offset` (relative to `data.startIndex`).
    /// Returns `nil` if `offset < 0` or fewer than 8 bytes remain.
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

/// 48-byte SNTPv3/v4 / NTPv4 message header per RFC 4330 §4 and RFC 5905 §7.2–§7.3.
///
/// Wire layout (all multi-byte fields are big-endian / network byte order):
/// ```
/// Offset  Size  Field
/// 0       1     LI (bits 7..6) | VN (bits 5..3) | Mode (bits 2..0)
/// 1       1     Stratum (0=KoD/unspecified, 1=primary, 2..15=secondary, 16=unsync)
/// 2       1     Poll Interval (signed Int8, log2 seconds)
/// 3       1     Precision (signed Int8, log2 seconds, e.g. -20)
/// 4       4     Root Delay (32-bit signed 16.16 fixed-point seconds)
/// 8       4     Root Dispersion (32-bit unsigned 16.16 fixed-point seconds)
/// 12      4     Reference Identifier (4-char ASCII for stratum 0/1, IPv4 for stratum 2+)
/// 16      8     Reference Timestamp (64-bit NTP timestamp)
/// 24      8     Originate Timestamp (T1: client's Transmit Timestamp echoed by server)
/// 32      8     Receive Timestamp   (T2: server arrival time)
/// 40      8     Transmit Timestamp  (T3: sender departure time)
/// ```
public struct SNTPPacket: Sendable, Equatable {
    /// 2-bit Leap Indicator (byte 0 bits 7–6; `0` = no warning, `3` = alarm/unsynchronized; RFC 4330 §4).
    public var leapIndicator: UInt8
    /// 3-bit NTP/SNTP Version Number (byte 0 bits 5–3; `3` for NTPv3, `4` for NTPv4; RFC 4330 §4).
    public var version: UInt8
    /// 3-bit Association Mode (byte 0 bits 2–0; `3` = client, `4` = server; RFC 4330 §4, RFC 5905 §7.3).
    public var mode: UInt8
    /// 8-bit Stratum (byte 1; `1` = primary reference, `2...15` = secondary; RFC 4330 §4).
    public var stratum: UInt8
    /// 8-bit signed Poll Interval in log2 seconds (byte 2; echoed from client per RFC 4330 §6).
    public var poll: Int8
    /// 8-bit signed Precision in log2 seconds (byte 3, e.g. `-20`; RFC 4330 §4).
    public var precision: Int8
    /// 32-bit signed 16.16 fixed-point Root Delay in seconds (bytes 4–7; RFC 4330 §4).
    public var rootDelay: UInt32
    /// 32-bit unsigned 16.16 fixed-point Root Dispersion in seconds (bytes 8–11; RFC 4330 §4).
    public var rootDispersion: UInt32
    /// 32-bit Reference Identifier (bytes 12–15; 4-char ASCII for stratum 1 such as `"LOCL"`, RFC 4330 §4).
    public var referenceID: UInt32
    /// 64-bit Reference Timestamp: last time local clock was set/corrected (bytes 16–23; RFC 4330 §4).
    public var referenceTimestamp: NTPTimestamp
    /// 64-bit Originate Timestamp (`T1`): client's Transmit Timestamp copied by server (bytes 24–31; RFC 4330 §6, RFC 5905 §8).
    public var originateTimestamp: NTPTimestamp
    /// 64-bit Receive Timestamp (`T2`): server time when client request arrived (bytes 32–39; RFC 4330 §6, RFC 5905 §8).
    public var receiveTimestamp: NTPTimestamp
    /// 64-bit Transmit Timestamp (`T3`): sender time when packet departed (bytes 40–47; RFC 4330 §6, RFC 5905 §8).
    public var transmitTimestamp: NTPTimestamp

    /// Create an SNTP/NTP header packet, masking `leapIndicator` (2 bits), `version` (3 bits),
    /// and `mode` (3 bits) to their RFC 4330 §4 bit widths.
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

    /// Parse an SNTP/NTP packet from raw UDP payload bytes per RFC 4330 §4 / RFC 5905 §7.2.
    ///
    /// Requires at least 48 bytes (`SNTPConstants.packetSize`); ignores any trailing optional
    /// NTPv4 extension fields or authentication MAC bytes (RFC 4330 §4).
    public static func parse(_ data: Data) -> SNTPPacket? {
        guard data.count >= SNTPConstants.packetSize else { return nil }
        let base = data.startIndex

        // Byte 0 (RFC 4330 §4): [LI:2 (bits 7..6)][VN:3 (bits 5..3)][Mode:3 (bits 2..0)].
        let liVnMode = data[base]
        let li = (liVnMode >> 6) & 0x03
        let vn = (liVnMode >> 3) & 0x07
        let mode = liVnMode & 0x07

        // Bytes 1..3: Stratum (UInt8), Poll (Int8), Precision (Int8).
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

        // Bytes 4..15: Root Delay (4..7), Root Dispersion (8..11), Reference ID (12..15).
        let rootDelay = readU32(4)
        let rootDispersion = readU32(8)
        let refID = readU32(12)

        // Bytes 16..47: four 64-bit NTP timestamps (Reference, Originate, Receive, Transmit).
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

    /// Encode this packet into its 48-byte big-endian wire representation (RFC 4330 §4; RFC 5905 §7.2).
    public func encode() -> Data {
        var out = Data(capacity: SNTPConstants.packetSize)
        // Byte 0: pack LI (bits 7..6), VN (bits 5..3), Mode (bits 2..0).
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

        // Append the four 64-bit timestamps at offsets 16, 24, 32, and 40.
        referenceTimestamp.encode(into: &out)
        originateTimestamp.encode(into: &out)
        receiveTimestamp.encode(into: &out)
        transmitTimestamp.encode(into: &out)
        return out
    }

    /// Build a standard SNTP client request packet (`Mode = 3`) per RFC 4330 §5 and RFC 5905 §8.
    ///
    /// Sets all header fields except `VN`, `Mode = 3`, `Poll`, and `Transmit Timestamp` (`T1`) to 0
    /// as recommended by RFC 4330 §5.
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

    /// Build a stateless SNTP server reply (`Mode = 4`) to an incoming client request (`Mode = 3`)
    /// per **RFC 4330 §6** (*SNTP Server Operations*) and **RFC 5905 §8** (*On-Wire Protocol*).
    ///
    /// Per RFC 4330 §6:
    /// - Echoes the client's `version` (`1...4`, supporting stock Mac OS 8.5–9 NTPv3 as well as NTPv4)
    /// - Sets `mode = 4` (Server), `leapIndicator = 0`, configured `stratum` (default `1`) and `referenceID` (`"LOCL"`)
    /// - Copies client's `poll` verbatim
    /// - Copies client's `transmitTimestamp` (`T1`) verbatim into `originateTimestamp`
    /// - Populates `receiveTimestamp` (`T2`), `referenceTimestamp`, and `transmitTimestamp` (`T3`)
    ///
    /// Returns `nil` if `request.mode != 3` or `request.version` is outside `1...4`.
    public static func makeServerReply(
        to request: SNTPPacket,
        receiveTime: Date,
        transmitTime: Date,
        stratum: UInt8 = SNTPConstants.defaultStratum,
        referenceID: UInt32 = SNTPConstants.referenceIDLocal,
        precision: Int8 = SNTPConstants.defaultPrecision
    ) -> SNTPPacket? {
        // RFC 4330 §6: stateless unicast SNTP server answers only client-mode (3) packets with VN 1..4.
        guard request.mode == SNTPConstants.modeClient else { return nil }
        guard (1...4).contains(request.version) else { return nil }

        let rxTS = NTPTimestamp(date: receiveTime)
        let txTS = NTPTimestamp(date: transmitTime)

        return SNTPPacket(
            leapIndicator: SNTPConstants.leapNoWarning,
            // Echo client's version (e.g. VN=3 for Mac OS 8.5–9 Date & Time, VN=4 for modern SNTPv4).
            version: request.version,
            mode: SNTPConstants.modeServer,
            stratum: stratum,
            poll: request.poll,
            precision: precision,
            rootDelay: 0,
            rootDispersion: 0,
            referenceID: referenceID,
            referenceTimestamp: rxTS,
            // RFC 4330 §6 / RFC 5905 §8: echo client's Transmit Timestamp (T1) into Originate Timestamp.
            originateTimestamp: request.transmitTimestamp,
            receiveTimestamp: rxTS,
            transmitTimestamp: txTS
        )
    }
}
