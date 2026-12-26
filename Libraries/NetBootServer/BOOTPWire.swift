// BOOTPWire.swift
// NetBootServer
//
// Pure-Swift, WASI-safe BOOTP / DHCP (RFC 951, RFC 2131, RFC 2132), Apple BSDP
// (Boot Service Discovery Protocol, `AAPLBSDPC`), and Classic NetBoot 1.0 (`macnc`)
// wire codec and ProxyDHCP / filtered BOOTP responder state machine.
//
// Authoritative Specifications:
// - RFC 951: Bootstrap Protocol (BOOTP), September 1985 (§3 packet format)
// - RFC 1542: Clarifications and Extensions for BOOTP, October 1993 (minimum 300B packet)
// - RFC 2131: Dynamic Host Configuration Protocol (DHCP), March 1997 (§2, §4.3.5 DHCPINFORM)
// - RFC 2132: DHCP Options and BOOTP Vendor Extensions, March 1997 (§2, §3, §8.4, §9)
// - Apple BSDP Specification (`BSDP.doc` / Darwin `bootp/bootplib/bsdp.h`):
//   Vendor Class `AAPLBSDPC/<arch>/<sys-id>`, Option 43 sub-options 1–11, 128–130,
//   32-bit `bsdp_image_id` layout, and ProxyDHCP (`yiaddr == 0.0.0.0`) coexistence.
// - Classic Apple NetBoot 1.0 (`macnc`, 1999 B&W G3 / early iMac G3 Open Firmware,
//   Darwin `bootp/bootplib/macnc_options.h` & `afp.h`):
//   Option 43 sub-options 230, 232–239 and binary AFP path layout.

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

// MARK: - Protocol Constants

/// Wire constants for BOOTP/DHCP (RFC 2131/2132), Apple BSDP, and NetBoot 1.0 (`macnc`).
public enum BOOTPConstants {
    /// Standard BOOTP/DHCP server UDP port (RFC 951 §4, RFC 2131 §4.1).
    public static let serverPort: UInt16 = 67
    /// Standard BOOTP/DHCP client UDP port (RFC 951 §4, RFC 2131 §4.1).
    public static let clientPort: UInt16 = 68
    /// Fixed BOOTP header length prior to the 4-byte DHCP magic cookie (RFC 2131 §2 Figure 1).
    public static let fixedHeaderLength: Int = 236
    /// Minimum padded BOOTP/DHCP wire length (236B header + 64B vendor area = 300B, RFC 951 §3 / RFC 1542).
    public static let minimumPacketLength: Int = 300
    /// 4-byte RFC 2132 §2 DHCP magic cookie: `99.130.83.99` (`0x63825363`).
    public static let dhcpMagicCookie: [UInt8] = [0x63, 0x82, 0x53, 0x63]
    /// BOOTP Broadcast flag (`B` bit = MSB of `flags`, RFC 2131 §2).
    public static let broadcastFlag: UInt16 = 0x8000
    /// Ethernet hardware type `htype = 1` (IANA ARP hardware type 1, RFC 2131 §2).
    public static let ethernetHType: UInt8 = 1
    /// Ethernet MAC address length `hlen = 6` (RFC 2131 §2).
    public static let ethernetHLen: UInt8 = 6
    /// Apple BSDP Vendor Class Identifier prefix (DHCP Option 60, Apple `BSDP.doc`).
    public static let bsdpVendorClassPrefix: String = "AAPLBSDPC"
    /// Classic NetBoot 1.0 Vendor Class Identifier (`macnc`, 1999 B&W G3 / iMac G3 Open Firmware).
    public static let macNCVendorClass: String = "macnc"
    /// BSDP protocol version 1.1 (`0x0101`, Apple `bsdp.h` `BSDP_VERSION_1_1`).
    public static let bsdpVersion1_1: UInt16 = 0x0101
    /// BSDP protocol version 1.0 (`0x0100`, Apple `bsdp.h` `BSDP_VERSION_1_0`).
    public static let bsdpVersion1_0: UInt16 = 0x0100
    /// Default BSDP server priority (`0...65535`, higher preferred; midpoint `32768`).
    public static let defaultServerPriority: UInt16 = 32_768
    /// Default IPv4 lease duration (1 hour) when NetBoot 1.0 BOOTP/DHCP allocates an address.
    public static let defaultNetBoot1LeaseSeconds: UInt32 = 3600
}

// MARK: - IPv4 and MAC Value Types

/// Pure-Swift 4-octet IPv4 address (WASI-safe, no POSIX `in_addr` dependency).
public struct NetBootIPv4: Sendable, Hashable, Equatable, CustomStringConvertible {
    /// Four octets in network byte order (`a.b.c.d`).
    public let a: UInt8
    public let b: UInt8
    public let c: UInt8
    public let d: UInt8

    /// Unspecified `0.0.0.0` address (mandatory for `yiaddr` in BSDP ProxyDHCP replies).
    public static let zero = NetBootIPv4(0, 0, 0, 0)
    /// Limited IPv4 broadcast `255.255.255.255`.
    public static let broadcast = NetBootIPv4(255, 255, 255, 255)

    /// Create an IPv4 address from 4 octets.
    public init(_ a: UInt8, _ b: UInt8, _ c: UInt8, _ d: UInt8) {
        self.a = a
        self.b = b
        self.c = c
        self.d = d
    }

    /// Create an IPv4 address from a big-endian 32-bit unsigned integer.
    public init(rawValue: UInt32) {
        self.a = UInt8((rawValue >> 24) & 0xFF)
        self.b = UInt8((rawValue >> 16) & 0xFF)
        self.c = UInt8((rawValue >> 8) & 0xFF)
        self.d = UInt8(rawValue & 0xFF)
    }

    /// Parse a dotted-quad IPv4 string (e.g. `"192.168.1.10"`) without regexes (WASI-safe).
    public init?(string: String) {
        let trimmed = trimASCIIWhitespace(string)
        let parts = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var octets: [UInt8] = []
        octets.reserveCapacity(4)
        for part in parts {
            guard !part.isEmpty, part.count <= 3,
                  part.allSatisfy({ $0 >= "0" && $0 <= "9" }),
                  let val = UInt8(part) else {
                return nil
            }
            octets.append(val)
        }
        self.init(octets[0], octets[1], octets[2], octets[3])
    }

    /// Parse 4 bytes in network byte order.
    public init?(bytes: [UInt8]) {
        guard bytes.count == 4 else { return nil }
        self.init(bytes[0], bytes[1], bytes[2], bytes[3])
    }

    /// 32-bit host-order numeric value (`(a << 24) | (b << 16) | (c << 8) | d`) for range arithmetic.
    public var rawValue: UInt32 {
        (UInt32(a) << 24) | (UInt32(b) << 16) | (UInt32(c) << 8) | UInt32(d)
    }

    /// Four raw octets in network byte order.
    public var bytes: [UInt8] { [a, b, c, d] }

    /// Dotted-quad decimal string (e.g. `"192.168.1.10"`).
    public var description: String { "\(a).\(b).\(c).\(d)" }
}

/// Pure-Swift 6-byte Ethernet MAC address (`xx:xx:xx:xx:xx:xx`).
public struct NetBootMACAddress: Sendable, Hashable, Equatable, CustomStringConvertible {
    /// Six raw MAC octets.
    public let bytes: [UInt8]

    /// Create a MAC address from exactly 6 bytes.
    public init?(bytes: [UInt8]) {
        guard bytes.count == 6 else { return nil }
        self.bytes = bytes
    }

    /// Parse a colon- or hyphen-delimited hexadecimal MAC address (e.g. `"00:0a:95:11:22:33"`), WASI-safe.
    public init?(string: String) {
        let trimmed = trimASCIIWhitespace(string)
        let separator: Character = trimmed.contains("-") ? "-" : ":"
        let parts = trimmed.split(separator: separator, omittingEmptySubsequences: false)
        guard parts.count == 6 else { return nil }
        var octets: [UInt8] = []
        octets.reserveCapacity(6)
        for part in parts {
            guard part.count == 2, let value = UInt8(part, radix: 16) else {
                return nil
            }
            octets.append(value)
        }
        self.bytes = octets
    }

    /// Lowercase colon-separated MAC string (`"00:0a:95:11:22:33"`).
    public var description: String {
        bytes.map(Self.hexByte).joined(separator: ":")
    }

    /// Compact 12-character lowercase hexadecimal string safe for filenames (`"000a95112233"`).
    public var compactHex: String {
        bytes.map(Self.hexByte).joined()
    }

    /// Short 6-character uppercase suffix from the last 3 octets (for default machine names like `"NetBoot-112233"`).
    public var shortSuffix: String {
        bytes.suffix(3).map { Self.hexByte($0).uppercased() }.joined()
    }

    /// Format a single byte as 2 lowercase hex digits without Foundation `String(format:)`.
    private static func hexByte(_ value: UInt8) -> String {
        let digits: [Character] = ["0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "a", "b", "c", "d", "e", "f"]
        return String([digits[Int(value >> 4)], digits[Int(value & 0x0F)]])
    }
}

/// Pure-Swift, WASI-safe ASCII whitespace trimmer (avoids Foundation `NSString.trimmingCharacters`).
private func trimASCIIWhitespace(_ input: String) -> Substring {
    func isWS(_ c: Character) -> Bool {
        c == " " || c == "\t" || c == "\n" || c == "\r"
    }
    var sub = input[...]
    while let first = sub.first, isWS(first) {
        sub = sub.dropFirst()
    }
    while let last = sub.last, isWS(last) {
        sub = sub.dropLast()
    }
    return sub
}

// MARK: - BOOTP / DHCP Packet Definitions

/// BOOTP message opcode at header offset 0 (RFC 951 §3, RFC 2131 §2).
public enum BOOTPOpcode: UInt8, Sendable, Equatable {
    /// Client-to-server request (`BOOTREQUEST = 1`).
    case bootRequest = 1
    /// Server-to-client reply (`BOOTREPLY = 2`).
    case bootReply = 2
}

/// DHCP Message Type values carried in DHCP Option 53 (RFC 2132 §9.6).
public enum DHCPMessageType: UInt8, Sendable, Equatable {
    case discover = 1
    case offer = 2
    case request = 3
    case decline = 4
    case ack = 5
    case nak = 6
    case release = 7
    /// Client with an existing IP queries local configuration / BSDP servers (RFC 2131 §4.3.5).
    case inform = 8
}

/// Standard DHCP option codes defined in RFC 2132.
public enum DHCPOptionCode: UInt8, Sendable, Equatable {
    /// Padding byte (no length field, RFC 2132 §3.1).
    case pad = 0
    /// Subnet Mask (4 bytes, RFC 2132 §3.3).
    case subnetMask = 1
    /// Router / Default Gateway IPv4 list (4 * N bytes, RFC 2132 §3.5).
    case router = 3
    /// Domain Name Server IPv4 list (4 * N bytes, RFC 2132 §3.8).
    case dnsServer = 6
    /// Client Host Name (ASCII, RFC 2132 §3.14).
    case hostName = 12
    /// Root Path (ASCII — BSDP `SELECT` ACK passes `afp://...` shared image URL here, RFC 2132 §3.19).
    case rootPath = 17
    /// Vendor-Specific Information (TLV-encapsulated BSDP or `macnc` options, RFC 2132 §8.4).
    case vendorSpecificInformation = 43
    /// Requested IP Address (4 bytes, RFC 2132 §9.1).
    case requestedIPAddress = 50
    /// IP Address Lease Time in seconds (4 bytes BE, RFC 2132 §9.2).
    case leaseTime = 51
    /// DHCP Message Type (1 byte, RFC 2132 §9.6).
    case dhcpMessageType = 53
    /// DHCP Server Identifier (4 bytes IPv4, RFC 2132 §9.7).
    case serverIdentifier = 54
    /// Parameter Request List (1 byte per requested option code, RFC 2132 §9.8).
    case parameterRequestList = 55
    /// Maximum DHCP Message Size (2 bytes BE, RFC 2132 §9.10).
    case maxMessageSize = 57
    /// Vendor Class Identifier (ASCII — e.g. `"AAPLBSDPC/ppc/PowerMac3,1"` or `"macnc"`, RFC 2132 §9.13).
    case vendorClassIdentifier = 60
    /// End of DHCP options (`0xFF`, no length field, RFC 2132 §3.2).
    case end = 255
}

/// A single raw DHCP TLV option (`code`, `length`, `value`) from RFC 2132.
public struct DHCPRawOption: Sendable, Equatable {
    /// 1-byte DHCP option code.
    public var code: UInt8
    /// Raw option value bytes (length must be `0...255` on the wire).
    public var value: Data

    /// Create a raw DHCP option.
    public init(code: UInt8, value: Data) {
        self.code = code
        self.value = value
    }

    /// Create a raw DHCP option using a typed ``DHCPOptionCode``.
    public init(code: DHCPOptionCode, value: Data) {
        self.code = code.rawValue
        self.value = value
    }
}

/// Errors thrown when parsing a BOOTP/DHCP or BSDP/macnc packet.
public enum BOOTPWireError: Error, Sendable, Equatable {
    /// Datagram is shorter than the 236-byte fixed RFC 2131 §2 header.
    case packetTooShort(actual: Int, minimum: Int)
    /// Byte 0 `op` field was neither `1` (`BOOTREQUEST`) nor `2` (`BOOTREPLY`).
    case invalidOpcode(UInt8)
    /// `hlen` exceeded the 16-byte `chaddr` header field.
    case invalidHardwareAddressLength(UInt8)
    /// A DHCP or Option 43 TLV entry declared a length exceeding remaining bytes.
    case truncatedOption(code: UInt8)
}

/// Complete BOOTP / DHCP packet (RFC 951 §3, RFC 2131 §2 Figure 1, RFC 2132).
///
/// Fixed wire header layout (bytes `0..<240`):
/// ```
/// Offset  Size  Field
/// 0       1     op      (1 = BOOTREQUEST, 2 = BOOTREPLY)
/// 1       1     htype   (1 = Ethernet)
/// 2       1     hlen    (6 = 6-byte MAC)
/// 3       1     hops
/// 4       4     xid     (Transaction ID, big-endian)
/// 8       2     secs    (Seconds elapsed, big-endian)
/// 10      2     flags   (Bit 15 = Broadcast flag B)
/// 12      4     ciaddr  (Client IP address)
/// 16      4     yiaddr  ('Your' client IP address — 0.0.0.0 for ProxyDHCP!)
/// 20      4     siaddr  (Next server IP address — TFTP server)
/// 24      4     giaddr  (Relay agent IP address)
/// 28      16    chaddr  (Client hardware address, zero-padded to 16 bytes)
/// 44      64    sname   (Optional server host name, NUL-terminated ASCII)
/// 108     128   file    (Boot file name, NUL-terminated ASCII)
/// 236     4     cookie  (RFC 2132 magic cookie 0x63825363)
/// 240+    var   options (TLV options terminated by 0xFF End)
/// ```
public struct BOOTPPacket: Sendable, Equatable {
    public var op: BOOTPOpcode
    public var htype: UInt8
    public var hlen: UInt8
    public var hops: UInt8
    public var xid: UInt32
    public var secs: UInt16
    public var flags: UInt16
    public var ciaddr: NetBootIPv4
    public var yiaddr: NetBootIPv4
    public var siaddr: NetBootIPv4
    public var giaddr: NetBootIPv4
    /// First `hlen` bytes of the 16-byte `chaddr` field.
    public var chaddr: Data
    public var sname: String
    public var file: String
    /// Whether the RFC 2132 magic cookie (`0x63825363`) is present at offset 236.
    public var hasDHCPMagicCookie: Bool
    /// Ordered list of DHCP options following the magic cookie.
    public var options: [DHCPRawOption]

    /// Create a BOOTP/DHCP packet.
    public init(
        op: BOOTPOpcode,
        htype: UInt8 = BOOTPConstants.ethernetHType,
        hlen: UInt8 = BOOTPConstants.ethernetHLen,
        hops: UInt8 = 0,
        xid: UInt32,
        secs: UInt16 = 0,
        flags: UInt16 = 0,
        ciaddr: NetBootIPv4 = .zero,
        yiaddr: NetBootIPv4 = .zero,
        siaddr: NetBootIPv4 = .zero,
        giaddr: NetBootIPv4 = .zero,
        chaddr: Data,
        sname: String = "",
        file: String = "",
        hasDHCPMagicCookie: Bool = true,
        options: [DHCPRawOption] = []
    ) {
        self.op = op
        self.htype = htype
        self.hlen = hlen
        self.hops = hops
        self.xid = xid
        self.secs = secs
        self.flags = flags
        self.ciaddr = ciaddr
        self.yiaddr = yiaddr
        self.siaddr = siaddr
        self.giaddr = giaddr
        self.chaddr = chaddr
        self.sname = sname
        self.file = file
        self.hasDHCPMagicCookie = hasDHCPMagicCookie
        self.options = options
    }

    /// Client Ethernet MAC address when `htype == 1` and `chaddr.count >= 6`.
    public var clientMAC: NetBootMACAddress? {
        guard htype == BOOTPConstants.ethernetHType, chaddr.count >= 6 else { return nil }
        return NetBootMACAddress(bytes: Array(chaddr.prefix(6)))
    }

    /// Whether the BOOTP Broadcast flag (`flags & 0x8000`) is set (RFC 2131 §2).
    public var isBroadcastRequested: Bool {
        (flags & BOOTPConstants.broadcastFlag) != 0
    }

    /// Return the concatenated payload of all DHCP options with `code` (RFC 3396 option concatenation).
    ///
    /// RFC 3396 specifies that when an option (such as Option 43 carrying a large BSDP Boot Image List)
    /// exceeds 255 bytes, it may be split across multiple consecutive options with the same code;
    /// receivers concatenate their payloads in order.
    public func optionValue(_ code: DHCPOptionCode) -> Data? {
        let matches = options.filter { $0.code == code.rawValue }
        guard !matches.isEmpty else { return nil }
        if matches.count == 1 { return matches[0].value }
        var combined = Data()
        for opt in matches {
            combined.append(opt.value)
        }
        return combined
    }

    /// Decoded DHCP Message Type from Option 53, or `nil` for pure BOOTP (RFC 951 / NetBoot 1.0).
    public var dhcpMessageType: DHCPMessageType? {
        guard let data = optionValue(.dhcpMessageType), data.count == 1 else { return nil }
        return DHCPMessageType(rawValue: data[data.startIndex])
    }

    /// Decoded Vendor Class Identifier string from Option 60 (RFC 2132 §9.13).
    public var vendorClassIdentifier: String? {
        guard let data = optionValue(.vendorClassIdentifier) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// Decoded Server Identifier IPv4 from Option 54 (RFC 2132 §9.7).
    public var serverIdentifier: NetBootIPv4? {
        guard let data = optionValue(.serverIdentifier) else { return nil }
        return NetBootIPv4(bytes: Array(data))
    }

    /// Decoded Root Path ASCII string from Option 17 (RFC 2132 §3.19).
    public var rootPath: String? {
        guard let data = optionValue(.rootPath) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// Decoded Parameter Request List option codes from Option 55 (RFC 2132 §9.8).
    public var parameterRequestList: [UInt8] {
        guard let data = optionValue(.parameterRequestList) else { return [] }
        return Array(data)
    }

    /// Parse a BOOTP/DHCP UDP payload per RFC 951 §3, RFC 2131 §2, and RFC 2132 §2.
    public static func parse(_ data: Data) throws -> BOOTPPacket {
        guard data.count >= BOOTPConstants.fixedHeaderLength else {
            throw BOOTPWireError.packetTooShort(actual: data.count, minimum: BOOTPConstants.fixedHeaderLength)
        }
        let raw = Array(data)
        guard let op = BOOTPOpcode(rawValue: raw[0]) else {
            throw BOOTPWireError.invalidOpcode(raw[0])
        }
        let htype = raw[1]
        let hlen = raw[2]
        guard hlen <= 16 else {
            throw BOOTPWireError.invalidHardwareAddressLength(hlen)
        }
        let hops = raw[3]
        let xid = readBE32(raw, at: 4)
        let secs = readBE16(raw, at: 8)
        let flags = readBE16(raw, at: 10)
        let ciaddr = NetBootIPv4(raw[12], raw[13], raw[14], raw[15])
        let yiaddr = NetBootIPv4(raw[16], raw[17], raw[18], raw[19])
        let siaddr = NetBootIPv4(raw[20], raw[21], raw[22], raw[23])
        let giaddr = NetBootIPv4(raw[24], raw[25], raw[26], raw[27])
        let chaddr = Data(raw[28..<(28 + Int(hlen))])
        let sname = readFixedCString(raw, offset: 44, maxLength: 64)
        let file = readFixedCString(raw, offset: 108, maxLength: 128)

        // Check RFC 2132 §2 magic cookie (0x63825363) at offset 236..240.
        var hasCookie = false
        var options: [DHCPRawOption] = []
        if raw.count >= 240 &&
            raw[236] == BOOTPConstants.dhcpMagicCookie[0] &&
            raw[237] == BOOTPConstants.dhcpMagicCookie[1] &&
            raw[238] == BOOTPConstants.dhcpMagicCookie[2] &&
            raw[239] == BOOTPConstants.dhcpMagicCookie[3] {
            hasCookie = true
            options = try parseTLVList(raw, startIndex: 240)
        }

        return BOOTPPacket(
            op: op,
            htype: htype,
            hlen: hlen,
            hops: hops,
            xid: xid,
            secs: secs,
            flags: flags,
            ciaddr: ciaddr,
            yiaddr: yiaddr,
            siaddr: siaddr,
            giaddr: giaddr,
            chaddr: chaddr,
            sname: sname,
            file: file,
            hasDHCPMagicCookie: hasCookie,
            options: options
        )
    }

    /// Encode this packet into its RFC 2131 / RFC 2132 wire representation, padded to at least 300 bytes
    /// per RFC 1542 for compatibility with Classic Mac Open Firmware BOOTP/DHCP parsers.
    public func encode() -> Data {
        var out = Data()
        out.reserveCapacity(BOOTPConstants.minimumPacketLength)

        // Fixed 236-byte header (RFC 2131 §2 Figure 1).
        out.append(op.rawValue)
        out.append(htype)
        let clampedHLen = min(Int(hlen), 16)
        out.append(UInt8(clampedHLen))
        out.append(hops)
        Self.appendBE32(&out, xid)
        Self.appendBE16(&out, secs)
        Self.appendBE16(&out, flags)
        out.append(contentsOf: ciaddr.bytes)
        out.append(contentsOf: yiaddr.bytes)
        out.append(contentsOf: siaddr.bytes)
        out.append(contentsOf: giaddr.bytes)

        // 16-byte chaddr field (zero-padded).
        let chaddrBytes = Array(chaddr.prefix(16))
        out.append(contentsOf: chaddrBytes)
        if chaddrBytes.count < 16 {
            out.append(contentsOf: repeatElement(UInt8(0), count: 16 - chaddrBytes.count))
        }

        // 64-byte sname field (NUL-padded ASCII).
        Self.appendFixedCString(&out, sname, width: 64)

        // 128-byte file field (NUL-padded ASCII).
        Self.appendFixedCString(&out, file, width: 128)

        if hasDHCPMagicCookie {
            out.append(contentsOf: BOOTPConstants.dhcpMagicCookie)
            for opt in options {
                // RFC 3396: split any option payload larger than 255 bytes into consecutive chunks.
                if opt.value.isEmpty {
                    out.append(opt.code)
                    out.append(0)
                } else {
                    var idx = opt.value.startIndex
                    while idx < opt.value.endIndex {
                        let end = opt.value.index(idx, offsetBy: min(255, opt.value.distance(from: idx, to: opt.value.endIndex)))
                        let slice = opt.value[idx..<end]
                        out.append(opt.code)
                        out.append(UInt8(slice.count))
                        out.append(slice)
                        idx = end
                    }
                }
            }
            // RFC 2132 §3.2 End Option (0xFF).
            out.append(DHCPOptionCode.end.rawValue)
        }

        // Pad to BOOTP minimum 300 bytes (RFC 951 / RFC 1542) so Open Firmware never drops short frames.
        if out.count < BOOTPConstants.minimumPacketLength {
            out.append(contentsOf: repeatElement(UInt8(0), count: BOOTPConstants.minimumPacketLength - out.count))
        }
        return out
    }

    /// Parse standard 1-byte code / 1-byte length TLV options (shared by top-level DHCP and Option 43).
    public static func parseTLVList(_ raw: [UInt8], startIndex: Int = 0) throws -> [DHCPRawOption] {
        var result: [DHCPRawOption] = []
        var cursor = startIndex
        while cursor < raw.count {
            let code = raw[cursor]
            cursor += 1
            if code == DHCPOptionCode.pad.rawValue {
                continue
            }
            if code == DHCPOptionCode.end.rawValue {
                break
            }
            guard cursor < raw.count else {
                throw BOOTPWireError.truncatedOption(code: code)
            }
            let length = Int(raw[cursor])
            cursor += 1
            guard cursor + length <= raw.count else {
                throw BOOTPWireError.truncatedOption(code: code)
            }
            let value = Data(raw[cursor..<(cursor + length)])
            cursor += length
            result.append(DHCPRawOption(code: code, value: value))
        }
        return result
    }

    /// Encode a list of TLV sub-options (used for Option 43 Vendor-Specific Information).
    public static func encodeTLVList(_ entries: [DHCPRawOption], includeEndMarker: Bool = false) -> Data {
        var out = Data()
        for entry in entries {
            let bytes = Array(entry.value.prefix(255))
            out.append(entry.code)
            out.append(UInt8(bytes.count))
            out.append(contentsOf: bytes)
        }
        if includeEndMarker {
            out.append(DHCPOptionCode.end.rawValue)
        }
        return out
    }

    private static func readBE16(_ bytes: [UInt8], at offset: Int) -> UInt16 {
        (UInt16(bytes[offset]) << 8) | UInt16(bytes[offset + 1])
    }

    private static func readBE32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        (UInt32(bytes[offset]) << 24)
            | (UInt32(bytes[offset + 1]) << 16)
            | (UInt32(bytes[offset + 2]) << 8)
            | UInt32(bytes[offset + 3])
    }

    private static func appendBE16(_ data: inout Data, _ value: UInt16) {
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }

    private static func appendBE32(_ data: inout Data, _ value: UInt32) {
        data.append(UInt8((value >> 24) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }

    private static func readFixedCString(_ bytes: [UInt8], offset: Int, maxLength: Int) -> String {
        let endLimit = min(offset + maxLength, bytes.count)
        var end = offset
        while end < endLimit && bytes[end] != 0 {
            end += 1
        }
        return String(decoding: bytes[offset..<end], as: UTF8.self)
    }

    private static func appendFixedCString(_ data: inout Data, _ string: String, width: Int) {
        // Reserve 1 trailing NUL byte so receivers can treat fixed fields as C strings.
        let bytes = Array(string.utf8.prefix(max(0, width - 1)))
        data.append(contentsOf: bytes)
        if bytes.count < width {
            data.append(contentsOf: repeatElement(UInt8(0), count: width - bytes.count))
        }
    }
}

// MARK: - Apple BSDP (Boot Service Discovery Protocol, AAPLBSDPC)

/// Apple BSDP Option 43 sub-option tag codes (Apple `BSDP.doc` / Darwin `bootp/bootplib/bsdp.h`).
public enum BSDPTag: UInt8, Sendable, Equatable {
    /// BSDP Message Type (1B: `1` = LIST, `2` = SELECT, `3` = FAILED).
    case messageType = 1
    /// BSDP Protocol Version (2B BE: `0x0101` = v1.1, `0x0100` = v1.0).
    case version = 2
    /// BSDP Server Identifier (4B IPv4).
    case serverIdentifier = 3
    /// BSDP Server Priority (2B BE `0...65535`, higher preferred).
    case serverPriority = 4
    /// Optional client unicast reply port (2B BE; overrides UDP port 68 when non-zero).
    case replyPort = 5
    /// Optional external Boot Image List path (ASCII).
    case bootImageListPath = 6
    /// Server's default boot image identifier (4B BE ``BSDPImageID``).
    case defaultBootImageID = 7
    /// Client's requested / server's confirmed boot image identifier (4B BE ``BSDPImageID``).
    case selectedBootImageID = 8
    /// Concatenated list of available boot images (`[4B BE imageID][1B nameLen][name bytes]`).
    case bootImageList = 9
    /// Presence indicator (0B) sent by clients running NetBoot 1.x firmware.
    case netBoot1Firmware = 10
    /// Client-supplied filter of acceptable 2-byte image attribute masks (`[attrByte, 0x00]`).
    case bootImageAttributesFilterList = 11
    /// Server-supplied AFP/NFS URL for mounting the writable shadow volume (ASCII).
    case shadowMountPath = 128
    /// Server-supplied relative path to this client's writable shadow image file (ASCII).
    case shadowFilePath = 129
    /// Server-assigned machine name for the booting Mac (ASCII).
    case machineName = 130
}

/// BSDP sub-option 1 Message Type values (Apple `BSDP.doc` / `bsdp.h`).
public enum BSDPMessageType: UInt8, Sendable, Equatable {
    /// Client requests available images; server replies with image list & priority.
    case list = 1
    /// Client selects a specific image ID; server replies with booter, root path, and shadow info.
    case select = 2
    /// Server reports that image selection or provisioning failed.
    case failed = 3
}

/// Operating system kind encoded in bits `30..24` (low 7 bits of MSB) of ``BSDPImageID`` (Apple `bsdp.h`).
public enum BSDPImageKind: UInt8, Sendable, Equatable, CaseIterable {
    /// Classic Mac OS 9 / Mac OS 8.6 NetBoot image (`kind = 0`).
    case macOS9 = 0
    /// Mac OS X Client NetBoot image (`kind = 1`).
    case macOSX = 1
    /// Mac OS X Server NetBoot image (`kind = 2`).
    case macOSXServer = 2
    /// Apple Hardware Diagnostics image (`kind = 3`).
    case diagnostics = 3

    /// Human-readable label for CLI and Platinum GUI tables.
    public var displayName: String {
        switch self {
        case .macOS9: return "Mac OS 9"
        case .macOSX: return "Mac OS X"
        case .macOSXServer: return "Mac OS X Server"
        case .diagnostics: return "Diagnostics"
        }
    }
}

/// 32-bit Apple BSDP Boot Image Identifier (`bsdp_image_id_t`, Apple `BSDP.doc` / `bsdp.h`).
///
/// Big-endian wire layout (4 bytes):
/// ```
///  Bit 31       Bits 30..24    Bits 23..16   Bits 15..0
/// +-----------+--------------+-------------+-------------------+
/// | isInstall | kind (7-bit) | reserved(0) | index (1..65535)  |
/// +-----------+--------------+-------------+-------------------+
/// ```
/// - `index` `1...4095` (`0x0001...0x0FFF`): server-local image index
/// - `index` `4096...65535` (`0x1000...0xFFFF`): globally unique load-balanced image index
public struct BSDPImageID: Sendable, Hashable, Equatable, CustomStringConvertible {
    /// Raw 32-bit big-endian identifier value.
    public let rawValue: UInt32

    /// Create from a raw 32-bit wire identifier.
    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    /// Construct a BSDP image ID from its structured bitfields (Apple `bsdp.h`).
    ///
    /// - Parameters:
    ///   - index: 16-bit image index (`1...4095` local, `4096...65535` global).
    ///   - kind: OS image kind (`.macOS9` = `0` for Classic Mac NetBoot).
    ///   - isInstall: `true` for NetInstall/NetRestore images (sets MSB bit 31 = `0x8000_0000`).
    public init(index: UInt16, kind: BSDPImageKind = .macOS9, isInstall: Bool = false) {
        let attrByte: UInt32 = (isInstall ? 0x80 : 0x00) | UInt32(kind.rawValue & 0x7F)
        self.rawValue = (attrByte << 24) | UInt32(index)
    }

    /// Whether the Install flag (bit 31, `0x8000_0000`) is set.
    public var isInstall: Bool { (rawValue & 0x8000_0000) != 0 }

    /// 7-bit OS kind extracted from bits `30..24`.
    public var kindRaw: UInt8 { UInt8((rawValue >> 24) & 0x7F) }

    /// Typed ``BSDPImageKind`` if recognized.
    public var kind: BSDPImageKind? { BSDPImageKind(rawValue: kindRaw) }

    /// High 16-bit attributes word (`[isInstall|kind, reserved]`) matched against BSDP sub-option 11 filter lists.
    public var attributesWord: UInt16 { UInt16((rawValue >> 16) & 0xFFFF) }

    /// Low 16-bit image index (`1...4095` local, `4096...65535` global).
    public var index: UInt16 { UInt16(rawValue & 0xFFFF) }

    /// Whether this image ID is in the global load-balanced range (`>= 4096`).
    public var isGlobal: Bool { index >= 4096 }

    /// Four bytes in network (big-endian) byte order.
    public var bigEndianBytes: [UInt8] {
        [
            UInt8((rawValue >> 24) & 0xFF),
            UInt8((rawValue >> 16) & 0xFF),
            UInt8((rawValue >> 8) & 0xFF),
            UInt8(rawValue & 0xFF),
        ]
    }

    public var description: String {
        let kindLabel = kind?.displayName ?? "Kind \(kindRaw)"
        return "\(kindLabel)#\(index)\(isInstall ? " (Install)" : "")"
    }
}

/// Single entry inside BSDP Option 43 sub-option 9 (`Boot Image List`, Apple `BSDP.doc`).
///
/// Wire layout:
/// ```
/// [4B big-endian BSDPImageID][1B nameLength (0..255)][nameLength UTF-8/ASCII bytes]
/// ```
public struct BSDPImageListEntry: Sendable, Equatable {
    /// Unique 32-bit BSDP image identifier.
    public var imageID: BSDPImageID
    /// Human-readable display name presented in Startup Disk / Open Firmware boot picker.
    public var name: String

    /// Create a BSDP Boot Image List entry.
    public init(imageID: BSDPImageID, name: String) {
        self.imageID = imageID
        self.name = name
    }
}

/// Parsed Apple BSDP Vendor Class Identifier from DHCP Option 60 (`AAPLBSDPC/<arch>/<sys-id>`).
public struct BSDPVendorClass: Sendable, Equatable {
    /// CPU architecture segment (e.g. `"ppc"` for G3/G4/G5, `"i386"` for Intel Macs).
    public let architecture: String
    /// Hardware model identifier (e.g. `"PowerMac3,1"`, `"PowerMac1,1"`, `"iMac,1"`), if present.
    public let systemIdentifier: String?

    /// Parse a DHCP Option 60 Vendor Class Identifier string.
    ///
    /// Returns `nil` for non-Apple strings so non-Apple DHCP clients are strictly ignored.
    public static func parse(_ vendorClass: String) -> BSDPVendorClass? {
        // Apple BSDP client format: "AAPLBSDPC/<arch>/<system-id>" (or bare "AAPLBSDPC" from servers).
        let parts = vendorClass.split(separator: "/", omittingEmptySubsequences: false)
        guard let first = parts.first, first == BOOTPConstants.bsdpVendorClassPrefix else {
            return nil
        }
        let arch = parts.count >= 2 ? String(parts[1]) : ""
        let sysID: String? = parts.count >= 3 && !parts[2].isEmpty ? String(parts[2]) : nil
        return BSDPVendorClass(architecture: arch, systemIdentifier: sysID)
    }
}

/// Structured representation of Apple BSDP sub-options encapsulated inside DHCP Option 43.
public struct BSDPOptions: Sendable, Equatable {
    /// Sub-option 1: Message Type (`LIST`, `SELECT`, `FAILED`).
    public var messageType: BSDPMessageType?
    /// Sub-option 2: BSDP Version (`0x0101` = 1.1, `0x0100` = 1.0).
    public var version: UInt16?
    /// Sub-option 3: BSDP Server Identifier IPv4.
    public var serverIdentifier: NetBootIPv4?
    /// Sub-option 4: Server Priority (`0...65535`).
    public var serverPriority: UInt16?
    /// Sub-option 5: Client unicast Reply Port (overrides port 68 when present).
    public var replyPort: UInt16?
    /// Sub-option 6: External Boot Image List Path.
    public var bootImageListPath: String?
    /// Sub-option 7: Default Boot Image ID.
    public var defaultBootImageID: BSDPImageID?
    /// Sub-option 8: Selected Boot Image ID.
    public var selectedBootImageID: BSDPImageID?
    /// Sub-option 9: Boot Image List entries.
    public var bootImageList: [BSDPImageListEntry]
    /// Sub-option 10: NetBoot 1.x Firmware presence flag.
    public var hasNetBoot1Firmware: Bool
    /// Sub-option 11: Boot Image Attributes Filter List (2-byte BE attribute words).
    public var attributesFilterList: [UInt16]
    /// Sub-option 128: Shadow Mount Path URL (e.g. `afp://...`).
    public var shadowMountPath: String?
    /// Sub-option 129: Shadow File Path relative to shadow mount.
    public var shadowFilePath: String?
    /// Sub-option 130: Assigned Machine Name.
    public var machineName: String?

    /// Create a structured BSDP Option 43 payload.
    public init(
        messageType: BSDPMessageType? = nil,
        version: UInt16? = nil,
        serverIdentifier: NetBootIPv4? = nil,
        serverPriority: UInt16? = nil,
        replyPort: UInt16? = nil,
        bootImageListPath: String? = nil,
        defaultBootImageID: BSDPImageID? = nil,
        selectedBootImageID: BSDPImageID? = nil,
        bootImageList: [BSDPImageListEntry] = [],
        hasNetBoot1Firmware: Bool = false,
        attributesFilterList: [UInt16] = [],
        shadowMountPath: String? = nil,
        shadowFilePath: String? = nil,
        machineName: String? = nil
    ) {
        self.messageType = messageType
        self.version = version
        self.serverIdentifier = serverIdentifier
        self.serverPriority = serverPriority
        self.replyPort = replyPort
        self.bootImageListPath = bootImageListPath
        self.defaultBootImageID = defaultBootImageID
        self.selectedBootImageID = selectedBootImageID
        self.bootImageList = bootImageList
        self.hasNetBoot1Firmware = hasNetBoot1Firmware
        self.attributesFilterList = attributesFilterList
        self.shadowMountPath = shadowMountPath
        self.shadowFilePath = shadowFilePath
        self.machineName = machineName
    }

    /// Decode BSDP sub-options from a DHCP Option 43 byte payload (Apple `BSDP.doc` / `bsdp.h`).
    public static func parse(_ option43: Data) throws -> BSDPOptions {
        let tlvs = try BOOTPPacket.parseTLVList(Array(option43))
        var result = BSDPOptions()

        for tlv in tlvs {
            guard let tag = BSDPTag(rawValue: tlv.code) else { continue }
            let bytes = Array(tlv.value)
            switch tag {
            case .messageType:
                if bytes.count == 1 {
                    result.messageType = BSDPMessageType(rawValue: bytes[0])
                }
            case .version:
                if bytes.count == 2 {
                    result.version = (UInt16(bytes[0]) << 8) | UInt16(bytes[1])
                }
            case .serverIdentifier:
                result.serverIdentifier = NetBootIPv4(bytes: bytes)
            case .serverPriority:
                if bytes.count == 2 {
                    result.serverPriority = (UInt16(bytes[0]) << 8) | UInt16(bytes[1])
                }
            case .replyPort:
                if bytes.count == 2 {
                    result.replyPort = (UInt16(bytes[0]) << 8) | UInt16(bytes[1])
                }
            case .bootImageListPath:
                result.bootImageListPath = String(decoding: bytes, as: UTF8.self)
            case .defaultBootImageID:
                if bytes.count == 4 {
                    let rawID = (UInt32(bytes[0]) << 24) | (UInt32(bytes[1]) << 16)
                        | (UInt32(bytes[2]) << 8) | UInt32(bytes[3])
                    result.defaultBootImageID = BSDPImageID(rawValue: rawID)
                }
            case .selectedBootImageID:
                if bytes.count == 4 {
                    let rawID = (UInt32(bytes[0]) << 24) | (UInt32(bytes[1]) << 16)
                        | (UInt32(bytes[2]) << 8) | UInt32(bytes[3])
                    result.selectedBootImageID = BSDPImageID(rawValue: rawID)
                }
            case .bootImageList:
                // Sub-option 9 may appear multiple times if the list exceeds 255 bytes; append entries.
                var cursor = 0
                while cursor + 5 <= bytes.count {
                    let rawID = (UInt32(bytes[cursor]) << 24) | (UInt32(bytes[cursor + 1]) << 16)
                        | (UInt32(bytes[cursor + 2]) << 8) | UInt32(bytes[cursor + 3])
                    let nameLen = Int(bytes[cursor + 4])
                    cursor += 5
                    guard cursor + nameLen <= bytes.count else { break }
                    let name = String(decoding: bytes[cursor..<(cursor + nameLen)], as: UTF8.self)
                    cursor += nameLen
                    result.bootImageList.append(
                        BSDPImageListEntry(imageID: BSDPImageID(rawValue: rawID), name: name)
                    )
                }
            case .netBoot1Firmware:
                result.hasNetBoot1Firmware = true
            case .bootImageAttributesFilterList:
                // Sub-option 11: sequence of 2-byte big-endian attribute filter words.
                var cursor = 0
                while cursor + 2 <= bytes.count {
                    let word = (UInt16(bytes[cursor]) << 8) | UInt16(bytes[cursor + 1])
                    result.attributesFilterList.append(word)
                    cursor += 2
                }
            case .shadowMountPath:
                result.shadowMountPath = String(decoding: bytes, as: UTF8.self)
            case .shadowFilePath:
                result.shadowFilePath = String(decoding: bytes, as: UTF8.self)
            case .machineName:
                result.machineName = String(decoding: bytes, as: UTF8.self)
            }
        }
        return result
    }

    /// Encode this ``BSDPOptions`` payload into DHCP Option 43 TLV bytes (Apple `BSDP.doc`).
    public func encode() -> Data {
        var tlvs: [DHCPRawOption] = []

        if let messageType {
            tlvs.append(DHCPRawOption(code: BSDPTag.messageType.rawValue, value: Data([messageType.rawValue])))
        }
        if let version {
            tlvs.append(DHCPRawOption(
                code: BSDPTag.version.rawValue,
                value: Data([UInt8((version >> 8) & 0xFF), UInt8(version & 0xFF)])
            ))
        }
        if let serverIdentifier {
            tlvs.append(DHCPRawOption(
                code: BSDPTag.serverIdentifier.rawValue,
                value: Data(serverIdentifier.bytes)
            ))
        }
        if let serverPriority {
            tlvs.append(DHCPRawOption(
                code: BSDPTag.serverPriority.rawValue,
                value: Data([UInt8((serverPriority >> 8) & 0xFF), UInt8(serverPriority & 0xFF)])
            ))
        }
        if let replyPort {
            tlvs.append(DHCPRawOption(
                code: BSDPTag.replyPort.rawValue,
                value: Data([UInt8((replyPort >> 8) & 0xFF), UInt8(replyPort & 0xFF)])
            ))
        }
        if let bootImageListPath {
            tlvs.append(DHCPRawOption(
                code: BSDPTag.bootImageListPath.rawValue,
                value: Data(bootImageListPath.utf8.prefix(255))
            ))
        }
        if let defaultBootImageID {
            tlvs.append(DHCPRawOption(
                code: BSDPTag.defaultBootImageID.rawValue,
                value: Data(defaultBootImageID.bigEndianBytes)
            ))
        }
        if let selectedBootImageID {
            tlvs.append(DHCPRawOption(
                code: BSDPTag.selectedBootImageID.rawValue,
                value: Data(selectedBootImageID.bigEndianBytes)
            ))
        }
        if !bootImageList.isEmpty {
            // Pack entries into 255-byte sub-option 9 chunks so no single TLV length byte overflows.
            var chunk = Data()
            for entry in bootImageList {
                let nameBytes = Array(entry.name.utf8.prefix(250))
                let entrySize = 5 + nameBytes.count
                if !chunk.isEmpty && chunk.count + entrySize > 255 {
                    tlvs.append(DHCPRawOption(code: BSDPTag.bootImageList.rawValue, value: chunk))
                    chunk = Data()
                }
                chunk.append(contentsOf: entry.imageID.bigEndianBytes)
                chunk.append(UInt8(nameBytes.count))
                chunk.append(contentsOf: nameBytes)
            }
            if !chunk.isEmpty {
                tlvs.append(DHCPRawOption(code: BSDPTag.bootImageList.rawValue, value: chunk))
            }
        }
        if hasNetBoot1Firmware {
            tlvs.append(DHCPRawOption(code: BSDPTag.netBoot1Firmware.rawValue, value: Data()))
        }
        if !attributesFilterList.isEmpty {
            var filterData = Data()
            filterData.reserveCapacity(attributesFilterList.count * 2)
            for word in attributesFilterList {
                filterData.append(UInt8((word >> 8) & 0xFF))
                filterData.append(UInt8(word & 0xFF))
            }
            tlvs.append(DHCPRawOption(code: BSDPTag.bootImageAttributesFilterList.rawValue, value: filterData))
        }
        if let shadowMountPath {
            tlvs.append(DHCPRawOption(
                code: BSDPTag.shadowMountPath.rawValue,
                value: Data(shadowMountPath.utf8.prefix(255))
            ))
        }
        if let shadowFilePath {
            tlvs.append(DHCPRawOption(
                code: BSDPTag.shadowFilePath.rawValue,
                value: Data(shadowFilePath.utf8.prefix(255))
            ))
        }
        if let machineName {
            tlvs.append(DHCPRawOption(
                code: BSDPTag.machineName.rawValue,
                value: Data(machineName.utf8.prefix(255))
            ))
        }

        return BOOTPPacket.encodeTLVList(tlvs, includeEndMarker: false)
    }
}

// MARK: - Classic NetBoot 1.0 (`macnc`) Option 43 Sub-Options

/// Classic Apple NetBoot 1.0 (`macnc`) Option 43 sub-option codes for 1999 B&W G3 /
/// early iMac G3 Open Firmware clients (Darwin `bootp/bootplib/macnc_options.h`).
public enum MacNCTag: UInt8, Sendable, Equatable {
    /// Sub-option 230: Client NetBoot protocol version (4B BE `UInt32`, typically `0x00000000`).
    case clientVersion = 230
    /// Sub-option 232: Server NetBoot protocol version (4B BE `UInt32`, typically `0x00000000`).
    case serverVersion = 232
    /// Sub-option 233: Server Info (ASCII server identifier / metadata string).
    case serverInfo = 233
    /// Sub-option 234: Shared System Image AFP path (``MacNCAFPPath`` binary descriptor).
    case sharedSystemImageAFPPath = 234
    /// Sub-option 235: Private / Shadow Image AFP path (``MacNCAFPPath`` binary descriptor).
    case privateImageAFPPath = 235
    /// Sub-option 236: Assigned Client Name (ASCII string).
    case clientName = 236
    /// Sub-option 237: AFP Username & Password credentials (``MacNCAFPAuth``).
    case afpCredentials = 237
    /// Sub-option 238: Shared System Image Filename (ASCII string, e.g. `"NetBoot HD.img"`).
    case sharedSystemImageFilename = 238
    /// Sub-option 239: Private / Shadow Image Filename (ASCII string, e.g. `"client-001122334455.img"`).
    case privateImageFilename = 239
}

/// Binary Apple NetBoot 1.0 (`macnc`) AFP path descriptor encoded inside Option 43 sub-options `234` & `235`.
///
/// Wire layout (Darwin `bootp/bootplib/afp.h` / NetBoot 1.0 `mac-nb-img` binary block):
/// ```
/// Offset  Size    Field
/// 0       1       addressType   (0x00 = IPv4 TCP/DSI)
/// 1       4       serverIP      (4B IPv4 address in network byte order)
/// 5       2       serverPort    (2B big-endian TCP port, default 548 = 0x0224)
/// 7       1       volNameLen    (1B Pascal length of AFP volume name)
/// 8       V       volName       (MacRoman/ASCII AFP volume name)
/// 8+V     4       directoryID   (4B big-endian AFP DirID; 2 = volume root)
/// 12+V    1       pathLen       (1B length of NUL-separated path string)
/// 13+V    P       pathBytes     (NUL-separated AFP path components)
/// ```
public struct MacNCAFPPath: Sendable, Equatable {
    /// AFP-over-TCP server IPv4 address.
    public var serverIP: NetBootIPv4
    /// AFP-over-TCP (DSI) port (default `548`).
    public var serverPort: UInt16
    /// AFP volume name (e.g. `"NetBootImages"` or `"NetBootClients"`).
    public var volumeName: String
    /// Starting AFP directory ID (`2` = AFP volume root per Inside AppleTalk Ch. 13).
    public var directoryID: UInt32
    /// Path components relative to `directoryID` (encoded NUL-separated on the wire).
    public var pathComponents: [String]

    /// Create a NetBoot 1.0 binary AFP path descriptor.
    public init(
        serverIP: NetBootIPv4,
        serverPort: UInt16 = 548,
        volumeName: String,
        directoryID: UInt32 = 2,
        pathComponents: [String]
    ) {
        self.serverIP = serverIP
        self.serverPort = serverPort
        self.volumeName = volumeName
        self.directoryID = directoryID
        self.pathComponents = pathComponents
    }

    /// Encode this AFP path descriptor into its binary wire format.
    public func encode() -> Data {
        let volBytes = Array(volumeName.utf8.prefix(255))
        var pathBytes: [UInt8] = []
        for (i, comp) in pathComponents.enumerated() {
            if i > 0 { pathBytes.append(0x00) }
            pathBytes.append(contentsOf: comp.utf8)
        }
        let clampedPath = Array(pathBytes.prefix(255))

        var out = Data()
        out.reserveCapacity(13 + volBytes.count + clampedPath.count)
        // Address type 0x00 = AFP over TCP/IPv4.
        out.append(0x00)
        out.append(contentsOf: serverIP.bytes)
        out.append(UInt8((serverPort >> 8) & 0xFF))
        out.append(UInt8(serverPort & 0xFF))
        out.append(UInt8(volBytes.count))
        out.append(contentsOf: volBytes)
        out.append(UInt8((directoryID >> 24) & 0xFF))
        out.append(UInt8((directoryID >> 16) & 0xFF))
        out.append(UInt8((directoryID >> 8) & 0xFF))
        out.append(UInt8(directoryID & 0xFF))
        out.append(UInt8(clampedPath.count))
        out.append(contentsOf: clampedPath)
        return out
    }

    /// Decode a binary `macnc` AFP path descriptor from Option 43 sub-option `234` or `235`.
    public static func parse(_ data: Data) -> MacNCAFPPath? {
        let raw = Array(data)
        // Minimum header: 1B type + 4B IP + 2B port + 1B volLen + 4B dirID + 1B pathLen = 13 bytes.
        guard raw.count >= 13, raw[0] == 0x00 else { return nil }
        let ip = NetBootIPv4(raw[1], raw[2], raw[3], raw[4])
        let port = (UInt16(raw[5]) << 8) | UInt16(raw[6])
        let volLen = Int(raw[7])
        guard 8 + volLen + 5 <= raw.count else { return nil }
        let volName = String(decoding: raw[8..<(8 + volLen)], as: UTF8.self)
        let dirOffset = 8 + volLen
        let dirID = (UInt32(raw[dirOffset]) << 24)
            | (UInt32(raw[dirOffset + 1]) << 16)
            | (UInt32(raw[dirOffset + 2]) << 8)
            | UInt32(raw[dirOffset + 3])
        let pathLen = Int(raw[dirOffset + 4])
        let pathStart = dirOffset + 5
        guard pathStart + pathLen <= raw.count else { return nil }
        let pathSlice = raw[pathStart..<(pathStart + pathLen)]
        let components: [String]
        if pathSlice.isEmpty {
            components = []
        } else {
            components = pathSlice.split(separator: 0x00, omittingEmptySubsequences: false)
                .map { String(decoding: $0, as: UTF8.self) }
                .filter { !$0.isEmpty }
        }
        return MacNCAFPPath(
            serverIP: ip,
            serverPort: port,
            volumeName: volName,
            directoryID: dirID,
            pathComponents: components
        )
    }
}

/// AFP credentials carried in NetBoot 1.0 Option 43 sub-option `237`.
///
/// Wire layout: `[1B usernameLen][username bytes][1B passwordLen][password bytes]`.
/// Empty username & password signals Guest (`No User Authent`) AFP login.
public struct MacNCAFPAuth: Sendable, Equatable {
    public var username: String
    public var password: String

    /// Create AFP credentials for NetBoot 1.0 clients.
    public init(username: String = "", password: String = "") {
        self.username = username
        self.password = password
    }

    /// Encode credentials as consecutive length-prefixed ASCII/MacRoman strings.
    public func encode() -> Data {
        let userBytes = Array(username.utf8.prefix(127))
        let passBytes = Array(password.utf8.prefix(127))
        var out = Data()
        out.reserveCapacity(2 + userBytes.count + passBytes.count)
        out.append(UInt8(userBytes.count))
        out.append(contentsOf: userBytes)
        out.append(UInt8(passBytes.count))
        out.append(contentsOf: passBytes)
        return out
    }

    /// Decode credentials from Option 43 sub-option `237`.
    public static func parse(_ data: Data) -> MacNCAFPAuth? {
        let raw = Array(data)
        guard raw.count >= 2 else { return nil }
        let userLen = Int(raw[0])
        guard 1 + userLen < raw.count else { return nil }
        let username = String(decoding: raw[1..<(1 + userLen)], as: UTF8.self)
        let passLenIdx = 1 + userLen
        let passLen = Int(raw[passLenIdx])
        guard passLenIdx + 1 + passLen <= raw.count else { return nil }
        let password = String(decoding: raw[(passLenIdx + 1)..<(passLenIdx + 1 + passLen)], as: UTF8.self)
        return MacNCAFPAuth(username: username, password: password)
    }
}

/// Structured Classic NetBoot 1.0 (`macnc`) Option 43 sub-options (`230, 232–239`).
public struct MacNCOptions: Sendable, Equatable {
    /// Sub-option 230: Client version (4B BE).
    public var clientVersion: UInt32?
    /// Sub-option 232: Server version (4B BE).
    public var serverVersion: UInt32?
    /// Sub-option 233: Server Info string.
    public var serverInfo: String?
    /// Sub-option 234: Shared System Image AFP path.
    public var sharedSystemImageAFPPath: MacNCAFPPath?
    /// Sub-option 235: Private / Shadow Image AFP path.
    public var privateImageAFPPath: MacNCAFPPath?
    /// Sub-option 236: Assigned Client Name.
    public var clientName: String?
    /// Sub-option 237: AFP Username/Password.
    public var afpCredentials: MacNCAFPAuth?
    /// Sub-option 238: Shared System Image Filename.
    public var sharedSystemImageFilename: String?
    /// Sub-option 239: Private / Shadow Image Filename.
    public var privateImageFilename: String?

    /// Create structured NetBoot 1.0 `macnc` options.
    public init(
        clientVersion: UInt32? = nil,
        serverVersion: UInt32? = nil,
        serverInfo: String? = nil,
        sharedSystemImageAFPPath: MacNCAFPPath? = nil,
        privateImageAFPPath: MacNCAFPPath? = nil,
        clientName: String? = nil,
        afpCredentials: MacNCAFPAuth? = nil,
        sharedSystemImageFilename: String? = nil,
        privateImageFilename: String? = nil
    ) {
        self.clientVersion = clientVersion
        self.serverVersion = serverVersion
        self.serverInfo = serverInfo
        self.sharedSystemImageAFPPath = sharedSystemImageAFPPath
        self.privateImageAFPPath = privateImageAFPPath
        self.clientName = clientName
        self.afpCredentials = afpCredentials
        self.sharedSystemImageFilename = sharedSystemImageFilename
        self.privateImageFilename = privateImageFilename
    }

    /// Decode `macnc` sub-options (`230, 232–239`) from a DHCP Option 43 TLV payload.
    public static func parse(_ option43: Data) throws -> MacNCOptions {
        let tlvs = try BOOTPPacket.parseTLVList(Array(option43))
        var result = MacNCOptions()
        for tlv in tlvs {
            guard let tag = MacNCTag(rawValue: tlv.code) else { continue }
            let bytes = Array(tlv.value)
            switch tag {
            case .clientVersion:
                if bytes.count == 4 {
                    result.clientVersion = (UInt32(bytes[0]) << 24) | (UInt32(bytes[1]) << 16)
                        | (UInt32(bytes[2]) << 8) | UInt32(bytes[3])
                }
            case .serverVersion:
                if bytes.count == 4 {
                    result.serverVersion = (UInt32(bytes[0]) << 24) | (UInt32(bytes[1]) << 16)
                        | (UInt32(bytes[2]) << 8) | UInt32(bytes[3])
                }
            case .serverInfo:
                result.serverInfo = String(decoding: bytes, as: UTF8.self)
            case .sharedSystemImageAFPPath:
                result.sharedSystemImageAFPPath = MacNCAFPPath.parse(tlv.value)
            case .privateImageAFPPath:
                result.privateImageAFPPath = MacNCAFPPath.parse(tlv.value)
            case .clientName:
                result.clientName = String(decoding: bytes, as: UTF8.self)
            case .afpCredentials:
                result.afpCredentials = MacNCAFPAuth.parse(tlv.value)
            case .sharedSystemImageFilename:
                result.sharedSystemImageFilename = String(decoding: bytes, as: UTF8.self)
            case .privateImageFilename:
                result.privateImageFilename = String(decoding: bytes, as: UTF8.self)
            }
        }
        return result
    }

    /// Encode `macnc` sub-options (`230, 232–239`) into DHCP Option 43 TLV bytes.
    public func encode() -> Data {
        var tlvs: [DHCPRawOption] = []
        if let clientVersion {
            tlvs.append(DHCPRawOption(code: MacNCTag.clientVersion.rawValue, value: Self.be32Data(clientVersion)))
        }
        if let serverVersion {
            tlvs.append(DHCPRawOption(code: MacNCTag.serverVersion.rawValue, value: Self.be32Data(serverVersion)))
        }
        if let serverInfo {
            tlvs.append(DHCPRawOption(code: MacNCTag.serverInfo.rawValue, value: Data(serverInfo.utf8.prefix(255))))
        }
        if let sharedSystemImageAFPPath {
            tlvs.append(DHCPRawOption(
                code: MacNCTag.sharedSystemImageAFPPath.rawValue,
                value: sharedSystemImageAFPPath.encode()
            ))
        }
        if let privateImageAFPPath {
            tlvs.append(DHCPRawOption(
                code: MacNCTag.privateImageAFPPath.rawValue,
                value: privateImageAFPPath.encode()
            ))
        }
        if let clientName {
            tlvs.append(DHCPRawOption(code: MacNCTag.clientName.rawValue, value: Data(clientName.utf8.prefix(255))))
        }
        if let afpCredentials {
            tlvs.append(DHCPRawOption(code: MacNCTag.afpCredentials.rawValue, value: afpCredentials.encode()))
        }
        if let sharedSystemImageFilename {
            tlvs.append(DHCPRawOption(
                code: MacNCTag.sharedSystemImageFilename.rawValue,
                value: Data(sharedSystemImageFilename.utf8.prefix(255))
            ))
        }
        if let privateImageFilename {
            tlvs.append(DHCPRawOption(
                code: MacNCTag.privateImageFilename.rawValue,
                value: Data(privateImageFilename.utf8.prefix(255))
            ))
        }
        return BOOTPPacket.encodeTLVList(tlvs, includeEndMarker: false)
    }

    private static func be32Data(_ value: UInt32) -> Data {
        Data([
            UInt8((value >> 24) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8(value & 0xFF),
        ])
    }
}

// MARK: - NetBoot Responder State Machine (ProxyDHCP BSDP + Filtered NetBoot 1.0)

/// Descriptor of a servable NetBoot image set passed into ``NetBootProtocolResponder``.
public struct NetBootAdvertisedImage: Sendable, Equatable, Identifiable {
    /// Unique 32-bit Apple BSDP image identifier.
    public let id: BSDPImageID
    /// Human-readable display name (e.g. `"Mac OS 9.2.2 NetBoot"`).
    public var name: String
    /// Relative path served via TFTP for the Open Firmware booter (e.g. `"MacOS9.nbi/Mac OS ROM"`).
    public var booterTFTPPath: String
    /// Relative path of the read-only shared system disk image on the AFP share (e.g. `"MacOS9.nbi/NetBoot HD.img"`).
    public var systemImageRelativePath: String
    /// Target architecture (`"ppc"` or `"i386"`).
    public var architecture: String
    /// Whether this image is advertised as BSDP `Default Boot Image ID` (sub-option 7).
    public var isDefault: Bool

    /// Create an advertised NetBoot image descriptor.
    public init(
        id: BSDPImageID,
        name: String,
        booterTFTPPath: String,
        systemImageRelativePath: String,
        architecture: String = "ppc",
        isDefault: Bool = false
    ) {
        self.id = id
        self.name = name
        self.booterTFTPPath = booterTFTPPath
        self.systemImageRelativePath = systemImageRelativePath
        self.architecture = architecture
        self.isDefault = isDefault
    }
}

/// Non-overlapping IPv4 allocation pool for optional Classic NetBoot 1.0 BOOTP mode.
public struct NetBoot1IPRange: Sendable, Equatable {
    public var start: NetBootIPv4
    public var end: NetBootIPv4

    /// Create an inclusive IPv4 range; returns `nil` if `start > end`.
    public init?(start: NetBootIPv4, end: NetBootIPv4) {
        guard start.rawValue <= end.rawValue else { return nil }
        self.start = start
        self.end = end
    }

    /// Parse `"startIP-endIP"` (e.g. `"192.168.1.240-192.168.1.249"`).
    public init?(rangeString: String) {
        let parts = rangeString.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2,
              let s = NetBootIPv4(string: String(parts[0])),
              let e = NetBootIPv4(string: String(parts[1])) else {
            return nil
        }
        self.init(start: s, end: e)
    }

    /// Whether `ip` lies within `[start, end]` inclusive.
    public func contains(_ ip: NetBootIPv4) -> Bool {
        ip.rawValue >= start.rawValue && ip.rawValue <= end.rawValue
    }

    /// Total number of addresses in `[start, end]`.
    public var count: UInt32 {
        (end.rawValue - start.rawValue) + 1
    }
}

/// Configuration for optional Classic NetBoot 1.0 BOOTP (`macnc`) mode.
///
/// **Safety invariant:** Disabled by default (`isEnabled == false`). When enabled, the responder
/// STILL strictly ignores every non-Apple DHCP/BOOTP packet and ONLY assigns an IP address from
/// `reservations` (MAC-to-IP) or `ipRange` (explicit non-overlapping pool).
public struct NetBoot1Config: Sendable, Equatable {
    /// Disabled by default so AfterTalk never conflicts with an existing LAN DHCP server.
    public var isEnabled: Bool
    /// Optional explicit non-overlapping IPv4 range dedicated exclusively to NetBoot 1.0 Macs.
    public var ipRange: NetBoot1IPRange?
    /// Explicit MAC-to-IPv4 static reservations (`mac -> ip`), evaluated before `ipRange`.
    public var reservations: [NetBootMACAddress: NetBootIPv4]
    /// Subnet mask returned in DHCP Option 1 (default `255.255.255.0`).
    public var subnetMask: NetBootIPv4
    /// Optional default router returned in DHCP Option 3.
    public var router: NetBootIPv4?
    /// Optional DNS server returned in DHCP Option 6.
    public var dnsServer: NetBootIPv4?
    /// Lease time in seconds returned in DHCP Option 51.
    public var leaseTimeSeconds: UInt32

    /// Create a NetBoot 1.0 BOOTP configuration (disabled by default).
    public init(
        isEnabled: Bool = false,
        ipRange: NetBoot1IPRange? = nil,
        reservations: [NetBootMACAddress: NetBootIPv4] = [:],
        subnetMask: NetBootIPv4 = NetBootIPv4(255, 255, 255, 0),
        router: NetBootIPv4? = nil,
        dnsServer: NetBootIPv4? = nil,
        leaseTimeSeconds: UInt32 = BOOTPConstants.defaultNetBoot1LeaseSeconds
    ) {
        self.isEnabled = isEnabled
        self.ipRange = ipRange
        self.reservations = reservations
        self.subnetMask = subnetMask
        self.router = router
        self.dnsServer = dnsServer
        self.leaseTimeSeconds = leaseTimeSeconds
    }
}

/// Per-client shadow mount & filename details injected into BSDP `SELECT` and NetBoot 1.0 replies.
public struct NetBootShadowReplyInfo: Sendable, Equatable {
    /// AFP volume name exporting the shared read-only system `.img` files (e.g. `"NetBootImages"`).
    public var sharedVolumeName: String
    /// AFP volume name exporting per-client writable shadow `.img` files (e.g. `"NetBootClients"`).
    public var shadowVolumeName: String
    /// Relative path to this client's shadow `.img` file inside `shadowVolumeName`.
    public var shadowFileRelativePath: String
    /// Assigned Classic Mac machine name (e.g. `"NetBoot-Mac-112233"`).
    public var machineName: String
    /// Optional AFP username (empty for Guest access).
    public var afpUsername: String
    /// Optional AFP password (empty for Guest access).
    public var afpPassword: String

    /// Create shadow reply metadata.
    public init(
        sharedVolumeName: String = "NetBootImages",
        shadowVolumeName: String = "NetBootClients",
        shadowFileRelativePath: String,
        machineName: String,
        afpUsername: String = "",
        afpPassword: String = ""
    ) {
        self.sharedVolumeName = sharedVolumeName
        self.shadowVolumeName = shadowVolumeName
        self.shadowFileRelativePath = shadowFileRelativePath
        self.machineName = machineName
        self.afpUsername = afpUsername
        self.afpPassword = afpPassword
    }
}

/// Reply produced by ``NetBootProtocolResponder/handleRequest(_:shadowProvider:)``.
public struct NetBootResponderReply: Sendable, Equatable {
    /// Protocol mode that handled this packet.
    public enum Kind: String, Sendable, Equatable {
        case bsdpList = "BSDP LIST"
        case bsdpSelect = "BSDP SELECT"
        case bsdpFailed = "BSDP FAILED"
        case netBoot1BOOTP = "NetBoot 1.0"
    }

    /// Outbound `BOOTREPLY` packet ready to encode and transmit.
    public let packet: BOOTPPacket
    /// UDP destination port (`replyPort` from BSDP sub-option 5, or standard port `68`).
    public let destinationPort: UInt16
    /// Whether the reply should be sent to `255.255.255.255` instead of unicast `ciaddr`/source IP.
    public let shouldBroadcast: Bool
    /// Classification for logging and GUI activity tables.
    public let kind: Kind
    /// Client MAC address formatted as `"xx:xx:xx:xx:xx:xx"`.
    public let clientMAC: String
    /// Assigned IPv4 address for NetBoot 1.0 BOOTP, or `nil` for ProxyDHCP BSDP (`yiaddr == 0.0.0.0`).
    public let assignedIP: NetBootIPv4?
    /// Image name selected/served, if applicable.
    public let imageName: String?
    /// Client hardware architecture/model string from Option 60, if present.
    public let clientHardware: String?
}

/// Pure-Swift, WASI-safe BSDP ProxyDHCP + optional filtered NetBoot 1.0 BOOTP state machine.
///
/// Key safety guarantees:
/// 1. **ProxyDHCP BSDP (`AAPLBSDPC`)** ONLY answers `DHCPINFORM` packets whose Option 60 begins
///    with `"AAPLBSDPC"`, and ALWAYS sets `yiaddr = 0.0.0.0` so the LAN's primary DHCP server is
///    never disrupted.
/// 2. **NetBoot 1.0 BOOTP (`macnc`)** is disabled by default; when enabled, it strictly ignores
///    every non-Apple packet and allocates ONLY from explicit MAC reservations or an explicit
///    non-overlapping IP pool.
public struct NetBootProtocolResponder: Sendable {
    /// IPv4 address of this NetBoot server (advertised in `siaddr`, Option 54, BSDP tag 3, and AFP URLs).
    public var serverIP: NetBootIPv4
    /// AFP-over-TCP (DSI) port where `AFPServer` is serving `NetBootImages` & `NetBootClients` (default `548`).
    public var afpPort: UInt16
    /// Server name placed in the BOOTP `sname` header field and NetBoot 1.0 Server Info (tag 233).
    public var serverName: String
    /// BSDP server priority (`0...65535`, higher preferred).
    public var serverPriority: UInt16
    /// Shared read-only AFP volume name (default `"NetBootImages"`).
    public var sharedVolumeName: String
    /// Read-write per-client shadow AFP volume name (default `"NetBootClients"`).
    public var shadowVolumeName: String
    /// Available NetBoot image sets.
    public var images: [NetBootAdvertisedImage]
    /// Optional Classic NetBoot 1.0 BOOTP settings (disabled by default).
    public var netBoot1: NetBoot1Config

    /// Active NetBoot 1.0 dynamic pool allocations (`MAC -> IPv4`) so retries receive the same IP.
    public private(set) var netBoot1Allocations: [NetBootMACAddress: NetBootIPv4] = [:]

    /// Create a NetBoot protocol responder.
    public init(
        serverIP: NetBootIPv4,
        afpPort: UInt16 = 548,
        serverName: String = "AfterTalk",
        serverPriority: UInt16 = BOOTPConstants.defaultServerPriority,
        sharedVolumeName: String = "NetBootImages",
        shadowVolumeName: String = "NetBootClients",
        images: [NetBootAdvertisedImage] = [],
        netBoot1: NetBoot1Config = NetBoot1Config()
    ) {
        self.serverIP = serverIP
        self.afpPort = afpPort
        self.serverName = serverName
        self.serverPriority = serverPriority
        self.sharedVolumeName = sharedVolumeName
        self.shadowVolumeName = shadowVolumeName
        self.images = images
        self.netBoot1 = netBoot1
    }

    /// Process an incoming BOOTP/DHCP `BOOTREQUEST` packet and synthesize a reply if and only if
    /// it belongs to an Apple BSDP client (or an explicitly eligible Classic NetBoot 1.0 client).
    ///
    /// Returns `nil` (silent ignore) for ALL non-Apple DHCP/BOOTP traffic, BSDP `SELECT` messages
    /// targeted at a different BSDP server IP, or NetBoot 1.0 requests with no available reservation/pool IP.
    public mutating func handleRequest(
        _ request: BOOTPPacket,
        shadowProvider: (_ mac: NetBootMACAddress, _ image: NetBootAdvertisedImage) -> NetBootShadowReplyInfo
    ) -> NetBootResponderReply? {
        // Only handle client-to-server BOOTREQUEST packets (RFC 2131 §2).
        guard request.op == .bootRequest else { return nil }
        guard let mac = request.clientMAC else { return nil }

        let vendorClass = request.vendorClassIdentifier
        let msgType = request.dhcpMessageType

        // Path A: Apple BSDP over DHCPINFORM (RFC 2131 §4.3.5 + Apple BSDP.doc).
        if msgType == .inform,
           let vendorClass,
           let bsdpVendor = BSDPVendorClass.parse(vendorClass),
           let opt43 = request.optionValue(.vendorSpecificInformation),
           let bsdp = try? BSDPOptions.parse(opt43) {
            return handleBSDPInform(
                request: request,
                mac: mac,
                vendor: bsdpVendor,
                bsdp: bsdp,
                shadowProvider: shadowProvider
            )
        }

        // Path B: Optional strictly-filtered Classic NetBoot 1.0 BOOTP (`macnc`, disabled by default).
        if netBoot1.isEnabled {
            let isMacNCVendor = vendorClass.map { vc in
                vc.lowercased() == BOOTPConstants.macNCVendorClass
                    || vc.hasPrefix(BOOTPConstants.bsdpVendorClassPrefix)
            } ?? false

            let hasMacNCSubOptions: Bool = {
                guard let opt43 = request.optionValue(.vendorSpecificInformation),
                      let parsed = try? MacNCOptions.parse(opt43) else {
                    return false
                }
                return parsed.clientVersion != nil
            }()

            // Strictly ignore every non-Apple client!
            guard isMacNCVendor || hasMacNCSubOptions else {
                return nil
            }

            // NetBoot 1.0 clients send either pure BOOTP (no Option 53) or DHCPDISCOVER/DHCPREQUEST.
            if msgType == nil || msgType == .discover || msgType == .request {
                return handleNetBoot1Request(
                    request: request,
                    mac: mac,
                    vendorClass: vendorClass,
                    dhcpType: msgType,
                    shadowProvider: shadowProvider
                )
            }
        }

        // Strictly ignore all non-Apple / non-BSDP DHCP traffic.
        return nil
    }

    // MARK: - BSDP ProxyDHCP Handler

    /// Handle an Apple BSDP `DHCPINFORM` (`LIST` or `SELECT`) without ever assigning `yiaddr`.
    private func handleBSDPInform(
        request: BOOTPPacket,
        mac: NetBootMACAddress,
        vendor: BSDPVendorClass,
        bsdp: BSDPOptions,
        shadowProvider: (_ mac: NetBootMACAddress, _ image: NetBootAdvertisedImage) -> NetBootShadowReplyInfo
    ) -> NetBootResponderReply? {
        guard !images.isEmpty else { return nil }
        guard let bsdpType = bsdp.messageType else { return nil }

        // Reply port: BSDP sub-option 5 overrides UDP port 68 when present and non-zero.
        let replyPort = (bsdp.replyPort ?? 0) > 0 ? bsdp.replyPort! : BOOTPConstants.clientPort
        let hwLabel = vendor.systemIdentifier.map { "\(vendor.architecture)/\($0)" } ?? vendor.architecture

        switch bsdpType {
        case .list:
            // Filter images by client's requested architecture (when specified) and sub-option 11 attribute mask.
            let matching = images.filter { img in
                if !vendor.architecture.isEmpty && !img.architecture.isEmpty {
                    if img.architecture.lowercased() != vendor.architecture.lowercased() {
                        return false
                    }
                }
                if !bsdp.attributesFilterList.isEmpty {
                    return bsdp.attributesFilterList.contains(img.id.attributesWord)
                }
                return true
            }
            guard !matching.isEmpty else { return nil }

            let defaultImage = matching.first(where: \.isDefault) ?? matching[0]
            let listEntries = matching.map { BSDPImageListEntry(imageID: $0.id, name: $0.name) }

            let replyBSDP = BSDPOptions(
                messageType: .list,
                serverIdentifier: serverIP,
                serverPriority: serverPriority,
                defaultBootImageID: defaultImage.id,
                bootImageList: listEntries
            )

            // ProxyDHCP invariant: yiaddr MUST be 0.0.0.0 so we never assign an IP address!
            let reply = BOOTPPacket(
                op: .bootReply,
                htype: request.htype,
                hlen: request.hlen,
                hops: 0,
                xid: request.xid,
                secs: 0,
                flags: request.flags,
                ciaddr: request.ciaddr,
                yiaddr: .zero,
                siaddr: serverIP,
                giaddr: request.giaddr,
                chaddr: request.chaddr,
                sname: serverName,
                file: "",
                hasDHCPMagicCookie: true,
                options: [
                    DHCPRawOption(code: .dhcpMessageType, value: Data([DHCPMessageType.ack.rawValue])),
                    DHCPRawOption(code: .serverIdentifier, value: Data(serverIP.bytes)),
                    DHCPRawOption(code: .vendorClassIdentifier, value: Data(BOOTPConstants.bsdpVendorClassPrefix.utf8)),
                    DHCPRawOption(code: .vendorSpecificInformation, value: replyBSDP.encode()),
                ]
            )

            return NetBootResponderReply(
                packet: reply,
                destinationPort: replyPort,
                shouldBroadcast: request.ciaddr == .zero || request.isBroadcastRequested,
                kind: .bsdpList,
                clientMAC: mac.description,
                assignedIP: nil,
                imageName: defaultImage.name,
                clientHardware: hwLabel.isEmpty ? nil : hwLabel
            )

        case .select:
            // Apple BSDP.doc: If the client included sub-option 3 (Server Identifier) naming a different
            // BSDP server, we MUST silently ignore the SELECT so only the chosen server replies.
            if let targetServer = bsdp.serverIdentifier, targetServer != serverIP {
                return nil
            }

            let requestedID = bsdp.selectedBootImageID
            let selected = requestedID.flatMap { id in images.first(where: { $0.id == id }) }
                ?? images.first(where: \.isDefault)
                ?? images.first

            guard let image = selected,
                  (requestedID == nil || image.id == requestedID) else {
                // Unknown image ID explicitly requested from our server -> respond with BSDP FAILED (3).
                let failBSDP = BSDPOptions(
                    messageType: .failed,
                    serverIdentifier: serverIP
                )
                let reply = BOOTPPacket(
                    op: .bootReply,
                    htype: request.htype,
                    hlen: request.hlen,
                    xid: request.xid,
                    flags: request.flags,
                    ciaddr: request.ciaddr,
                    yiaddr: .zero,
                    siaddr: serverIP,
                    giaddr: request.giaddr,
                    chaddr: request.chaddr,
                    sname: serverName,
                    file: "",
                    hasDHCPMagicCookie: true,
                    options: [
                        DHCPRawOption(code: .dhcpMessageType, value: Data([DHCPMessageType.ack.rawValue])),
                        DHCPRawOption(code: .serverIdentifier, value: Data(serverIP.bytes)),
                        DHCPRawOption(code: .vendorClassIdentifier, value: Data(BOOTPConstants.bsdpVendorClassPrefix.utf8)),
                        DHCPRawOption(code: .vendorSpecificInformation, value: failBSDP.encode()),
                    ]
                )
                return NetBootResponderReply(
                    packet: reply,
                    destinationPort: replyPort,
                    shouldBroadcast: request.ciaddr == .zero || request.isBroadcastRequested,
                    kind: .bsdpFailed,
                    clientMAC: mac.description,
                    assignedIP: nil,
                    imageName: nil,
                    clientHardware: hwLabel.isEmpty ? nil : hwLabel
                )
            }

            // Provision per-client shadow allocation and construct AFP root & shadow mount URLs.
            let shadow = shadowProvider(mac, image)
            let rootAFPURL = Self.makeAFPURL(
                serverIP: serverIP,
                port: afpPort,
                volume: shadow.sharedVolumeName,
                relativePath: image.systemImageRelativePath,
                username: shadow.afpUsername,
                password: shadow.afpPassword
            )
            let shadowMountAFPURL = Self.makeAFPURL(
                serverIP: serverIP,
                port: afpPort,
                volume: shadow.shadowVolumeName,
                relativePath: nil,
                username: shadow.afpUsername,
                password: shadow.afpPassword
            )

            let replyBSDP = BSDPOptions(
                messageType: .select,
                serverIdentifier: serverIP,
                selectedBootImageID: image.id,
                shadowMountPath: shadowMountAFPURL,
                shadowFilePath: shadow.shadowFileRelativePath,
                machineName: shadow.machineName
            )

            // ProxyDHCP invariant: yiaddr MUST be 0.0.0.0; siaddr points to TFTP server, file points to booter.
            let reply = BOOTPPacket(
                op: .bootReply,
                htype: request.htype,
                hlen: request.hlen,
                xid: request.xid,
                flags: request.flags,
                ciaddr: request.ciaddr,
                yiaddr: .zero,
                siaddr: serverIP,
                giaddr: request.giaddr,
                chaddr: request.chaddr,
                sname: serverName,
                file: image.booterTFTPPath,
                hasDHCPMagicCookie: true,
                options: [
                    DHCPRawOption(code: .dhcpMessageType, value: Data([DHCPMessageType.ack.rawValue])),
                    DHCPRawOption(code: .serverIdentifier, value: Data(serverIP.bytes)),
                    DHCPRawOption(code: .vendorClassIdentifier, value: Data(BOOTPConstants.bsdpVendorClassPrefix.utf8)),
                    DHCPRawOption(code: .rootPath, value: Data(rootAFPURL.utf8)),
                    DHCPRawOption(code: .vendorSpecificInformation, value: replyBSDP.encode()),
                ]
            )

            return NetBootResponderReply(
                packet: reply,
                destinationPort: replyPort,
                shouldBroadcast: request.ciaddr == .zero || request.isBroadcastRequested,
                kind: .bsdpSelect,
                clientMAC: mac.description,
                assignedIP: nil,
                imageName: image.name,
                clientHardware: hwLabel.isEmpty ? nil : hwLabel
            )

        case .failed:
            // Server does not respond to client FAILED messages.
            return nil
        }
    }

    // MARK: - Classic NetBoot 1.0 BOOTP (`macnc`) Handler

    /// Handle a strictly-filtered Classic NetBoot 1.0 BOOTP / DHCP request from a 1999 B&W G3 or iMac G3.
    private mutating func handleNetBoot1Request(
        request: BOOTPPacket,
        mac: NetBootMACAddress,
        vendorClass: String?,
        dhcpType: DHCPMessageType?,
        shadowProvider: (_ mac: NetBootMACAddress, _ image: NetBootAdvertisedImage) -> NetBootShadowReplyInfo
    ) -> NetBootResponderReply? {
        guard let image = images.first(where: \.isDefault) ?? images.first else { return nil }
        guard let assignedIP = allocateNetBoot1IP(for: mac) else {
            // No static reservation and no free pool IP -> silently ignore!
            return nil
        }

        let shadow = shadowProvider(mac, image)
        let sharedComponents = image.systemImageRelativePath
            .split(separator: "/")
            .map(String.init)
        let shadowComponents = shadow.shadowFileRelativePath
            .split(separator: "/")
            .map(String.init)

        let sharedFilename = sharedComponents.last ?? image.systemImageRelativePath
        let shadowFilename = shadowComponents.last ?? shadow.shadowFileRelativePath

        let macNCOpts = MacNCOptions(
            serverVersion: 0,
            serverInfo: serverName,
            sharedSystemImageAFPPath: MacNCAFPPath(
                serverIP: serverIP,
                serverPort: afpPort,
                volumeName: shadow.sharedVolumeName,
                directoryID: 2,
                pathComponents: sharedComponents
            ),
            privateImageAFPPath: MacNCAFPPath(
                serverIP: serverIP,
                serverPort: afpPort,
                volumeName: shadow.shadowVolumeName,
                directoryID: 2,
                pathComponents: shadowComponents
            ),
            clientName: shadow.machineName,
            afpCredentials: MacNCAFPAuth(username: shadow.afpUsername, password: shadow.afpPassword),
            sharedSystemImageFilename: sharedFilename,
            privateImageFilename: shadowFilename
        )

        var options: [DHCPRawOption] = []
        if let dhcpType {
            // DHCPDISCOVER -> DHCPOFFER (2); DHCPREQUEST -> DHCPACK (5).
            let replyType: DHCPMessageType = (dhcpType == .discover) ? .offer : .ack
            options.append(DHCPRawOption(code: .dhcpMessageType, value: Data([replyType.rawValue])))
            options.append(DHCPRawOption(code: .leaseTime, value: Self.be32Data(netBoot1.leaseTimeSeconds)))
        }
        options.append(DHCPRawOption(code: .serverIdentifier, value: Data(serverIP.bytes)))
        options.append(DHCPRawOption(code: .subnetMask, value: Data(netBoot1.subnetMask.bytes)))
        if let router = netBoot1.router {
            options.append(DHCPRawOption(code: .router, value: Data(router.bytes)))
        }
        if let dns = netBoot1.dnsServer {
            options.append(DHCPRawOption(code: .dnsServer, value: Data(dns.bytes)))
        }
        options.append(DHCPRawOption(code: .hostName, value: Data(shadow.machineName.utf8)))
        options.append(DHCPRawOption(
            code: .vendorClassIdentifier,
            value: Data((vendorClass ?? BOOTPConstants.macNCVendorClass).utf8)
        ))
        options.append(DHCPRawOption(code: .vendorSpecificInformation, value: macNCOpts.encode()))

        let reply = BOOTPPacket(
            op: .bootReply,
            htype: request.htype,
            hlen: request.hlen,
            hops: 0,
            xid: request.xid,
            secs: 0,
            flags: request.flags,
            ciaddr: request.ciaddr,
            yiaddr: assignedIP,
            siaddr: serverIP,
            giaddr: request.giaddr,
            chaddr: request.chaddr,
            sname: serverName,
            file: image.booterTFTPPath,
            hasDHCPMagicCookie: true,
            options: options
        )

        return NetBootResponderReply(
            packet: reply,
            destinationPort: BOOTPConstants.clientPort,
            shouldBroadcast: request.ciaddr == .zero || request.isBroadcastRequested,
            kind: .netBoot1BOOTP,
            clientMAC: mac.description,
            assignedIP: assignedIP,
            imageName: image.name,
            clientHardware: vendorClass ?? "macnc"
        )
    }

    /// Resolve a NetBoot 1.0 IPv4 address for `mac`: static reservation first, then non-overlapping pool.
    private mutating func allocateNetBoot1IP(for mac: NetBootMACAddress) -> NetBootIPv4? {
        if let reserved = netBoot1.reservations[mac] {
            return reserved
        }
        if let existing = netBoot1Allocations[mac],
           let range = netBoot1.ipRange,
           range.contains(existing) {
            return existing
        }
        guard let range = netBoot1.ipRange else {
            return nil
        }

        let used = Set(netBoot1.reservations.values).union(netBoot1Allocations.values)
        var raw = range.start.rawValue
        while raw <= range.end.rawValue {
            let candidate = NetBootIPv4(rawValue: raw)
            if !used.contains(candidate) && candidate != serverIP {
                netBoot1Allocations[mac] = candidate
                return candidate
            }
            if raw == UInt32.max { break }
            raw += 1
        }
        return nil
    }

    /// Construct a standard Apple NetBoot `afp://` URL (omitting `:548` when using the default DSI port).
    public static func makeAFPURL(
        serverIP: NetBootIPv4,
        port: UInt16,
        volume: String,
        relativePath: String?,
        username: String = "",
        password: String = ""
    ) -> String {
        let auth: String
        if !username.isEmpty {
            let encodedUser = percentEncodePathComponent(username)
            let encodedPass = percentEncodePathComponent(password)
            auth = password.isEmpty ? "\(encodedUser)@" : "\(encodedUser):\(encodedPass)@"
        } else {
            auth = ""
        }
        let portPart = port == 548 ? "" : ":\(port)"
        let encodedVol = percentEncodePathComponent(volume)
        if let relativePath, !relativePath.isEmpty {
            let encodedRel = relativePath
                .split(separator: "/")
                .map { percentEncodePathComponent(String($0)) }
                .joined(separator: "/")
            return "afp://\(auth)\(serverIP)\(portPart)/\(encodedVol)/\(encodedRel)"
        }
        return "afp://\(auth)\(serverIP)\(portPart)/\(encodedVol)"
    }

    /// Minimal RFC 3986 percent-encoder for AFP URL path components (WASI-safe, no Foundation CharacterSet quirks).
    private static func percentEncodePathComponent(_ input: String) -> String {
        let hex: [Character] = ["0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "A", "B", "C", "D", "E", "F"]
        var out = ""
        for byte in input.utf8 {
            let isUnreserved = (byte >= 0x41 && byte <= 0x5A) // A-Z
                || (byte >= 0x61 && byte <= 0x7A)             // a-z
                || (byte >= 0x30 && byte <= 0x39)             // 0-9
                || byte == 0x2D || byte == 0x2E || byte == 0x5F || byte == 0x7E // - . _ ~
            if isUnreserved {
                out.append(Character(UnicodeScalar(byte)))
            } else {
                out.append("%")
                out.append(hex[Int(byte >> 4)])
                out.append(hex[Int(byte & 0x0F)])
            }
        }
        return out
    }

    private static func be32Data(_ value: UInt32) -> Data {
        Data([
            UInt8((value >> 24) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8(value & 0xFF),
        ])
    }
}
