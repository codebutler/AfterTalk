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
// - Apple BSDP Specification (`BSDP.doc` / Darwin `bootp/bootplib/bsdp.h`) &
//   verified Classic Mac OS 9.2.2 `Startup Disk 9.2.6` (`FUN_1001a174`, `FUN_1001a278`,
//   `FUN_1001b5d4`, `FUN_1001b7cc`):
//   Vendor Class `AAPLBSDPC/<arch>/<sys-id>`, Option 43 sub-options 1–11, 128–130,
//   32-bit `bsdp_image_id` layout, ProxyDHCP (`yiaddr == 0.0.0.0`) coexistence,
//   and complete-sub-option boundary chunking for >255B Option 43 replies.
// - Classic Apple NetBoot 1.0 (`macnc`) & Classic Mac OS 9 BSDP (`kind == 0`) verified
//   against `Mac OS ROM 9.6.1` (`MacOS_NB9_2002.elf`: `FUN_0020c788` `TakeApartFilenameTags`,
//   `FUN_0020c980` DHCP/BSDP tag parser, `FUN_0020d234` `/chosen` reader) and
//   `NetBoot Desktop Admin 1.2` (`.CopyAFPPath @ 0x100795e8`, `.DecodeDHCP_Tags @ 0x1007980c`,
//   reference BOOTP packet `@ 0xB0CF0`):
//   Top-level DHCP options `230–239` (`0xE6–0xEF`, NEVER nested in Option 43) and
//   binary `AFPImagePath` wire layout (`[4B IP][2B Port][1B volLen][volName][4B dirID][1B 0x02][1B pathLen][NUL-sep path]`).

public import Foundation
import Utilities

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
    /// Default Classic Mac NetBoot AFP username emitted in top-level DHCP option `232` (`DHCP_TAG_USER_NAME`).
    ///
    /// Verified against `Mac OS ROM 9.6.1` (`MacOS_NB9_2002.elf` `FUN_0020c980` / `0x1064DB`) and
    /// `.LANDisk` (`LANDisk_922.pef` `.afp_login @ 0x10002840`): Classic Mac OS 9 NetBoot unconditionally
    /// authenticates via AFP `"Cleartxt Passwrd"` with no `"No User Authent"` guest fallback.
    public static let defaultNetBootAFPUsername: String = "netboot"
    /// Default Classic Mac NetBoot AFP password emitted in top-level DHCP option `233` (`DHCP_TAG_PASSWORD`).
    ///
    /// Must be `<= 8` ASCII bytes because `Mac OS ROM 9.6.1` (`FUN_0020c980` `auStack_60`) and AFP 2.2
    /// `"Cleartxt Passwrd"` use a fixed 8-byte zero-padded password buffer.
    public static let defaultNetBootAFPPassword: String = "netboot"
    /// AFP Long Name path type byte (`kFPLongName = 0x02`, Inside AppleTalk Ch. 13) embedded after
    /// `directoryID` in `MacNCAFPPath` (`CopyAFPPath @ 0x100795e8`, reference BOOTP packet `@ 0xB0CF0`).
    public static let afpLongNamePathType: UInt8 = 0x02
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

    /// Create a contiguous IPv4 subnet mask from a CIDR prefix length (`0...32`, e.g. `24` -> `255.255.255.0`).
    public init?(cidrPrefixLength: Int) {
        guard (0...32).contains(cidrPrefixLength) else { return nil }
        let mask: UInt32 = cidrPrefixLength == 0 ? 0 : (~UInt32(0) << UInt32(32 - cidrPrefixLength))
        self.init(rawValue: mask)
    }

    /// Contiguous CIDR prefix length (`0...32`) if this IPv4 address is a valid subnet mask (e.g. `255.255.255.0` -> `24`).
    public var cidrPrefixLength: Int? {
        let v = rawValue
        let leadingOnes = v.leadingZeroBitCount == 0 ? (~v).leadingZeroBitCount : 0
        let expected: UInt32 = leadingOnes == 0 ? 0 : (~UInt32(0) << UInt32(32 - leadingOnes))
        return v == expected ? leadingOnes : nil
    }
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
    /// Root Path (ASCII — Mac OS X BSDP `SELECT` ACK passes `afp://...` shared image URL here, RFC 2132 §3.19).
    /// Note: Classic Mac OS 9 `Mac OS ROM` (`FUN_0020c980`) ignores Option 17 and reads top-level tags `230–239`.
    case rootPath = 17
    /// Vendor-Specific Information (TLV-encapsulated Apple BSDP sub-options `1–11`, `128–130`, RFC 2132 §8.4).
    /// Note: Classic Mac OS 9 `Mac OS ROM` (`FUN_0020c980`) ignores Option 43; `macnc` tags `230–239` are top-level options.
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

    /// Return the concatenated payload of all top-level DHCP options matching raw `code` (RFC 3396).
    ///
    /// RFC 3396 specifies that when an option (such as Option 43 carrying a large BSDP Boot Image List)
    /// exceeds 255 bytes, it may be split across multiple consecutive options with the same code;
    /// receivers concatenate their payloads in order.
    public func optionValue(_ code: UInt8) -> Data? {
        let matches = options.filter { $0.code == code }
        guard !matches.isEmpty else { return nil }
        if matches.count == 1 { return matches[0].value }
        var combined = Data()
        for opt in matches {
            combined.append(opt.value)
        }
        return combined
    }

    /// Return the concatenated payload of all DHCP options with typed ``DHCPOptionCode`` (RFC 3396).
    public func optionValue(_ code: DHCPOptionCode) -> Data? {
        optionValue(code.rawValue)
    }

    /// Return the payload of a top-level Classic Mac NetBoot (`macnc`) DHCP option `230–239` (`0xE6–0xEF`),
    /// per `Mac OS ROM 9.6.1` (`FUN_0020c980`) and `NetBoot Desktop Admin 1.2` (`DecodeDHCP_Tags @ 0x1007980c`).
    public func optionValue(_ tag: MacNCTag) -> Data? {
        optionValue(tag.rawValue)
    }

    /// Decoded top-level Classic Mac NetBoot (`macnc`) DHCP options `230–239` (`0xE6–0xEF`) from this packet.
    public var macNCOptions: MacNCOptions {
        MacNCOptions.parse(from: options)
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
                if opt.value.isEmpty {
                    out.append(opt.code)
                    out.append(0)
                } else if opt.code == DHCPOptionCode.vendorSpecificInformation.rawValue && opt.value.count > 255 {
                    // Mac OS 9.2.2 `Startup Disk 9.2.6` (`FUN_1001a174` line 77 -> `FUN_1001a278`)
                    // parses EACH Option 43 TLV independently without RFC 3396 pre-concatenation!
                    // Split oversized Option 43 payloads strictly on complete sub-option TLV boundaries
                    // whenever the payload is a valid TLV sequence, falling back to raw 255B RFC 3396
                    // chunking only if an individual sub-option exceeds 255 bytes or is non-TLV data.
                    let chunks = Self.splitTLVPayloadAtBoundaries(opt.value, maxChunkSize: 255)
                    for chunk in chunks {
                        out.append(opt.code)
                        out.append(UInt8(chunk.count))
                        out.append(chunk)
                    }
                } else {
                    // RFC 3396: split any non-Option-43 payload larger than 255 bytes into consecutive chunks.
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

    /// Split a TLV-encoded Option 43 payload into chunks of at most `maxChunkSize` bytes (default 255),
    /// breaking **only** on complete sub-option TLV boundaries.
    ///
    /// Required for Mac OS 9.2.2 `Startup Disk 9.2.6` (`FUN_1001a174` line 77 -> `FUN_1001a278`),
    /// which parses each DHCP Option 43 occurrence independently rather than pre-concatenating
    /// RFC 3396 fragments. Falls back to raw `maxChunkSize`-byte splitting only if the input is
    /// malformed or contains a single sub-option exceeding `maxChunkSize`.
    public static func splitTLVPayloadAtBoundaries(_ payload: Data, maxChunkSize: Int = 255) -> [Data] {
        guard payload.count > maxChunkSize, maxChunkSize >= 2 else {
            return [payload]
        }
        let raw = Array(payload)
        var tlvSlices: [Data] = []
        var cursor = 0
        var validTLVs = true

        while cursor < raw.count {
            let code = raw[cursor]
            if code == DHCPOptionCode.pad.rawValue {
                tlvSlices.append(Data([code]))
                cursor += 1
                continue
            }
            if code == DHCPOptionCode.end.rawValue {
                tlvSlices.append(Data([code]))
                cursor += 1
                break
            }
            guard cursor + 1 < raw.count else {
                validTLVs = false
                break
            }
            let len = Int(raw[cursor + 1])
            let total = 2 + len
            guard cursor + total <= raw.count, total <= maxChunkSize else {
                validTLVs = false
                break
            }
            tlvSlices.append(Data(raw[cursor..<(cursor + total)]))
            cursor += total
        }

        guard validTLVs, cursor == raw.count else {
            // Fallback to raw RFC 3396 chunking for non-TLV payloads.
            var rawChunks: [Data] = []
            var idx = payload.startIndex
            while idx < payload.endIndex {
                let end = payload.index(idx, offsetBy: min(maxChunkSize, payload.distance(from: idx, to: payload.endIndex)))
                rawChunks.append(Data(payload[idx..<end]))
                idx = end
            }
            return rawChunks
        }

        // Pack complete sub-option TLVs greedily without splitting any TLV across Option 43 boundaries.
        var chunks: [Data] = []
        var current = Data()
        for slice in tlvSlices {
            if !current.isEmpty && current.count + slice.count > maxChunkSize {
                chunks.append(current)
                current = Data()
            }
            current.append(slice)
        }
        if !current.isEmpty {
            chunks.append(current)
        }
        return chunks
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

    /// Encode this ``BSDPOptions`` payload into one or more DHCP Option 43 chunks of at most
    /// `maxChunkSize` bytes (default 255), splitting **only** on complete sub-option TLV boundaries.
    ///
    /// Mac OS 9.2.2 `Startup Disk 9.2.6` (`FUN_1001a174` line 77 -> `FUN_1001a278`) invokes its
    /// Option 43 sub-option parser independently on each Option 43 TLV without RFC 3396
    /// pre-concatenation. Packing every sub-option (including sub-option 9 Boot Image List chunks)
    /// to fit completely within a single `<= 255`-byte Option 43 chunk guarantees interoperability
    /// with both `Startup Disk 9.2.6` and RFC 3396-concatenating Open Firmware / OS X clients.
    public func encodeOption43Chunks(maxChunkSize: Int = 255) -> [Data] {
        let effectiveMax = max(16, min(255, maxChunkSize))
        let maxSubValue = effectiveMax - 2 // 253 bytes max value so 2B TLV header + value <= 255B

        var chunks: [Data] = []
        var currentChunk = Data()

        func appendSubOption(code: UInt8, value: Data) {
            let clamped = value.count > maxSubValue ? Data(value.prefix(maxSubValue)) : value
            let tlvSize = 2 + clamped.count
            if !currentChunk.isEmpty && currentChunk.count + tlvSize > effectiveMax {
                chunks.append(currentChunk)
                currentChunk = Data()
            }
            currentChunk.append(code)
            currentChunk.append(UInt8(clamped.count))
            currentChunk.append(clamped)
        }

        if let messageType {
            appendSubOption(code: BSDPTag.messageType.rawValue, value: Data([messageType.rawValue]))
        }
        if let version {
            appendSubOption(
                code: BSDPTag.version.rawValue,
                value: Data([UInt8((version >> 8) & 0xFF), UInt8(version & 0xFF)])
            )
        }
        if let serverIdentifier {
            appendSubOption(code: BSDPTag.serverIdentifier.rawValue, value: Data(serverIdentifier.bytes))
        }
        if let serverPriority {
            appendSubOption(
                code: BSDPTag.serverPriority.rawValue,
                value: Data([UInt8((serverPriority >> 8) & 0xFF), UInt8(serverPriority & 0xFF)])
            )
        }
        if let replyPort {
            appendSubOption(
                code: BSDPTag.replyPort.rawValue,
                value: Data([UInt8((replyPort >> 8) & 0xFF), UInt8(replyPort & 0xFF)])
            )
        }
        if let bootImageListPath {
            appendSubOption(
                code: BSDPTag.bootImageListPath.rawValue,
                value: Data(bootImageListPath.utf8.prefix(maxSubValue))
            )
        }
        if let defaultBootImageID {
            appendSubOption(code: BSDPTag.defaultBootImageID.rawValue, value: Data(defaultBootImageID.bigEndianBytes))
        }
        if let selectedBootImageID {
            appendSubOption(code: BSDPTag.selectedBootImageID.rawValue, value: Data(selectedBootImageID.bigEndianBytes))
        }
        if !bootImageList.isEmpty {
            // Pack sub-option 9 entries directly against the remaining byte budget of the current
            // Option 43 chunk so no sub-option 9 TLV is ever split across an Option 43 boundary.
            var listChunk = Data()
            let maxNameBytes = max(0, maxSubValue - 5) // 4B imageID + 1B nameLen + name <= 253B

            for entry in bootImageList {
                let nameBytes = Array(entry.name.utf8.prefix(maxNameBytes))
                let entrySize = 5 + nameBytes.count

                // Remaining payload bytes available for a sub-option 9 TLV inside `currentChunk`.
                var availableForList = effectiveMax - currentChunk.count - 2
                if listChunk.isEmpty && !currentChunk.isEmpty && entrySize > availableForList {
                    // Flush current Option 43 chunk so sub-option 9 starts fresh in the next chunk.
                    chunks.append(currentChunk)
                    currentChunk = Data()
                    availableForList = maxSubValue
                } else if !listChunk.isEmpty && listChunk.count + entrySize > availableForList {
                    // Finish current sub-option 9 TLV, flush current Option 43 chunk, and start a new one.
                    currentChunk.append(BSDPTag.bootImageList.rawValue)
                    currentChunk.append(UInt8(listChunk.count))
                    currentChunk.append(listChunk)
                    chunks.append(currentChunk)
                    currentChunk = Data()
                    listChunk = Data()
                }

                listChunk.append(contentsOf: entry.imageID.bigEndianBytes)
                listChunk.append(UInt8(nameBytes.count))
                listChunk.append(contentsOf: nameBytes)
            }
            if !listChunk.isEmpty {
                appendSubOption(code: BSDPTag.bootImageList.rawValue, value: listChunk)
            }
        }
        if hasNetBoot1Firmware {
            appendSubOption(code: BSDPTag.netBoot1Firmware.rawValue, value: Data())
        }
        if !attributesFilterList.isEmpty {
            var filterData = Data()
            filterData.reserveCapacity(attributesFilterList.count * 2)
            for word in attributesFilterList {
                filterData.append(UInt8((word >> 8) & 0xFF))
                filterData.append(UInt8(word & 0xFF))
            }
            appendSubOption(code: BSDPTag.bootImageAttributesFilterList.rawValue, value: filterData)
        }
        if let shadowMountPath {
            appendSubOption(
                code: BSDPTag.shadowMountPath.rawValue,
                value: Data(shadowMountPath.utf8.prefix(maxSubValue))
            )
        }
        if let shadowFilePath {
            appendSubOption(
                code: BSDPTag.shadowFilePath.rawValue,
                value: Data(shadowFilePath.utf8.prefix(maxSubValue))
            )
        }
        if let machineName {
            appendSubOption(
                code: BSDPTag.machineName.rawValue,
                value: Data(machineName.utf8.prefix(maxSubValue))
            )
        }

        if !currentChunk.isEmpty {
            chunks.append(currentChunk)
        }
        return chunks
    }

    /// Encode this ``BSDPOptions`` payload as one or more top-level DHCP Option 43 (`0x2B`)
    /// ``DHCPRawOption`` entries, each containing only complete sub-option TLVs (<= 255 bytes).
    public func encodeDHCPOptions() -> [DHCPRawOption] {
        let chunks = encodeOption43Chunks(maxChunkSize: 255)
        if chunks.isEmpty {
            return [DHCPRawOption(code: .vendorSpecificInformation, value: Data())]
        }
        return chunks.map { DHCPRawOption(code: .vendorSpecificInformation, value: $0) }
    }

    /// Encode this ``BSDPOptions`` payload into a contiguous DHCP Option 43 TLV byte stream (Apple `BSDP.doc`).
    ///
    /// Note: When placing BSDP options into a ``BOOTPPacket``, prefer ``encodeDHCPOptions()`` (or rely on
    /// ``BOOTPPacket/encode()``, which splits oversized Option 43 payloads strictly on sub-option boundaries
    /// for `Startup Disk 9.2.6` compatibility).
    public func encode() -> Data {
        var combined = Data()
        for chunk in encodeOption43Chunks(maxChunkSize: 255) {
            combined.append(chunk)
        }
        return combined
    }
}

// MARK: - Classic Mac OS 9 / NetBoot 1.0 (`macnc`) Top-Level DHCP Options (230–239)

/// Classic Apple NetBoot (`macnc`) **top-level** DHCP option codes `230–239` (`0xE6–0xEF`).
///
/// **CRITICAL WIRE INVARIANT:** Verified against `Mac OS ROM 9.6.1` (`MacOS_NB9_2002.elf`
/// `FUN_0020c980` & `FUN_0020d234`), `Mac OS ROM 7.8.1` (`MacOS_NB2_2001.elf`), and
/// `NetBoot Desktop Admin 1.2` (`.DecodeDHCP_Tags @ 0x1007980c`, reference BOOTP packet `@ 0xB0CF0`):
/// - Tags `230–239` are **TOP-LEVEL DHCP options** starting at offset `240` (`0xF0`), **NEVER**
///   nested inside DHCP Option 43 (`0x2B`)! `Mac OS ROM` explicitly ignores Option 43 and Option 17.
/// - `Mac OS ROM` reads these top-level options from `/chosen/bootp-response` (NetBoot 1.0) **and**
///   from `/chosen/bsdp-response` (NetBoot 2.0 BSDP `SELECT` ACK for `kind == 0` Classic Mac OS 9).
public enum MacNCTag: UInt8, Sendable, Equatable, CaseIterable {
    /// Top-level DHCP option 230 (`0xE6`, `DHCP_TAG_SERVER_VERS`):
    /// Server NetBoot protocol version (`4B` big-endian `UInt32`, `0x00000000` in Apple reference packet `@ 0xB0CF0`).
    case serverVersion = 230
    /// Top-level DHCP option 231 (`0xE7`, `DHCP_TAG_SERVER_INFO`):
    /// Server metadata / info payload (recognized & logged by `Mac OS ROM` `FUN_0020c980` and `NetBoot Desktop Admin`).
    case serverInfo = 231
    /// Top-level DHCP option 232 (`0xE8`, `DHCP_TAG_USER_NAME`):
    /// ASCII AFP username (`<= 31` bytes; `Mac OS ROM` copies `[tagLen][bytes]` as Pascal string into 32B `local_88`).
    case userName = 232
    /// Top-level DHCP option 233 (`0xE9`, `DHCP_TAG_PASSWORD`):
    /// ASCII AFP password (`<= 8` bytes; `Mac OS ROM` zero-pads into 8B C buffer `auStack_60` for `"Cleartxt Passwrd"`).
    case password = 233
    /// Top-level DHCP option 234 (`0xEA`, `DHCP_TAG_SSW_BOOT` / `DHCP_TAG_SSW_BOOT_VOL`):
    /// Binary ``MacNCAFPPath`` for slot 0 BOOT system image (e.g. `NetBoot HD.img`; sets `hasShadow = 0`, mask `|= 1`).
    case bootImagePath = 234
    /// Top-level DHCP option 235 (`0xEB`, `DHCP_TAG_SSW_PRIVATE` / `DHCP_TAG_SSW_SECONDARY`):
    /// Binary ``MacNCAFPPath`` for slot 1 PRIVATE/extra image (e.g. `Applications HD.img`; sets `hasShadow = 0`, mask `|= 2`).
    case privateImagePath = 235
    /// Top-level DHCP option 236 (`0xEC`, `DHCP_TAG_VM_FILE` / `DHCP_TAG_SSW_VM_FILE`):
    /// Binary ``MacNCAFPPath`` for slot 2 PAGING/VM volume (sets `hasShadow = 0`, mask `|= 4`).
    case vmFilePath = 236
    /// Top-level DHCP option 237 (`0xED`, `DHCP_TAG_MACOS_MACHINE_NAME`):
    /// ASCII machine name (`<= 63` bytes -> `/chosen/AAPL,MacOSMachineName`; shares handler with Option 12).
    case machineName = 237
    /// Top-level DHCP option 238 (`0xEE`, `DHCP_TAG_SSW_SHADOW_BOOT` / `DHCP_TAG_SSW_SHADOW_SYSTEM`):
    /// Binary ``MacNCAFPPath`` for slot 0 writable COW shadow `.img` (sets slot 0 `hasShadow = 1` in `AAPL,LANDiskInfo`).
    case shadowBootImagePath = 238
    /// Top-level DHCP option 239 (`0xEF`, `DHCP_TAG_SSW_SHADOW_PRIVATE`):
    /// Binary ``MacNCAFPPath`` for slot 1 writable COW shadow `.img` (sets slot 1 `hasShadow = 1` in `AAPL,LANDiskInfo`).
    case shadowPrivateImagePath = 239
}

/// Binary Classic Mac NetBoot `AFPImagePath` descriptor encoded inside **top-level** DHCP options
/// `234`, `235`, `236`, `238`, and `239` (`0xEA–0xEC`, `0xEE–0xEF`).
///
/// Exact wire layout independently verified across three authentic Apple binaries:
/// 1. `Mac OS ROM 9.6.1` (`MacOS_NB9_2002.elf` `FUN_0020c788` `TakeApartFilenameTags`, `0x0020c7b8–0x0020c8a0`)
/// 2. `NetBoot Desktop Admin 1.2` (`.CopyAFPPath__FPvP12AFPImagePath @ 0x100795e8`)
/// 3. Apple's hardcoded reference BOOTP packet in `NetBoot Desktop Admin 1.2` `@ 0xB0CF0`:
///    `ea 19 11 c9 16 58 02 24 06 4e 43 52 6f 6f 74 00 00 00 02 02 06 53 68 61 72 65 64`
///
/// ```
/// Offset   Size   Field         Description
/// ------   ----   -----         -----------
/// +0       4      serverIP      4B IPv4 address in network byte order (NO leading 0x00 byte!)
/// +4       2      serverPort    2B big-endian TCP port (0x0224 = 548)
/// +6       1      volNameLen    1B Pascal length V of AFP volume name (V <= 27)
/// +7       V      volName       V bytes MacRoman/ASCII AFP volume name (e.g. "NetBootImages")
/// +7+V     4      directoryID   4B big-endian AFP DirID (0x00000002 = volume root)
/// +11+V    1      pathType      1B AFP PathType = 0x02 (kFPLongName; Inside AppleTalk Ch. 13)
/// +12+V    1      pathLen       1B length P of NUL-separated AFP path bytes
/// +13+V    P      pathBytes     P bytes NUL-separated AFP path components (e.g. "MacOS9.nbi\0NetBoot HD.img")
/// ```
public struct MacNCAFPPath: Sendable, Equatable {
    /// AFP-over-TCP server IPv4 address.
    /// Note: `.LANDisk` (`LANDisk_922.pef` `.GetSession @ 0x10001c54`) shares one AFP session across
    /// boot + shadow images on the same IP.
    public var serverIP: NetBootIPv4
    /// AFP-over-TCP (DSI) port (default `548` / `0x0224`).
    /// Note: `.LANDisk` (`.afp_login @ 0x10002840`) hardcodes TCP port `548`.
    public var serverPort: UInt16
    /// AFP volume name (`<= 27` bytes per Inside AppleTalk Ch. 13 & `Mac OS ROM` `0x1C` Pascal clamp).
    public var volumeName: String
    /// Starting AFP directory ID (`2` = AFP volume root per Inside AppleTalk Ch. 13).
    public var directoryID: UInt32
    /// 1-byte AFP PathType following `directoryID` (mandatory `0x02` = `kFPLongName` per
    /// `NetBoot Desktop Admin` `.CopyAFPPath @ 0x100795e8` & reference packet `@ 0xB0CF0`).
    public var pathType: UInt8
    /// Path components relative to `directoryID` (encoded NUL-separated on the wire).
    public var pathComponents: [String]

    /// Create a Classic Mac NetBoot binary `AFPImagePath` descriptor.
    public init(
        serverIP: NetBootIPv4,
        serverPort: UInt16 = 548,
        volumeName: String,
        directoryID: UInt32 = 2,
        pathType: UInt8 = BOOTPConstants.afpLongNamePathType,
        pathComponents: [String]
    ) {
        self.serverIP = serverIP
        self.serverPort = serverPort
        self.volumeName = volumeName
        self.directoryID = directoryID
        self.pathType = pathType
        self.pathComponents = pathComponents
    }

    /// Encode this `AFPImagePath` descriptor into its authentic Classic Mac binary wire layout
    /// (`[4B IP][2B Port][1B volLen][volName][4B dirID][1B pathType=0x02][1B pathLen][NUL-sep path]`).
    public func encode() -> Data {
        // Inside AppleTalk Ch. 13 & `Mac OS ROM` `FUN_0020c788`: volume names are clamped to 27 bytes (0x1C w/ length byte).
        // Names are Mac Roman, as everywhere in AFP 2.x.
        let volBytes = Array(MacRomanCodec.encodeWithReplacement(volumeName).prefix(27))
        var pathBytes: [UInt8] = []
        for (i, comp) in pathComponents.enumerated() {
            if i > 0 { pathBytes.append(0x00) }
            pathBytes.append(contentsOf: MacRomanCodec.encodeWithReplacement(comp))
        }
        // Keep the total DHCP option payload <= 255 bytes (`13 + volBytes.count + pathBytes.count <= 255`).
        let maxPathLen = max(0, min(255, 255 - 13 - volBytes.count))
        let clampedPath = Array(pathBytes.prefix(maxPathLen))

        var out = Data()
        out.reserveCapacity(13 + volBytes.count + clampedPath.count)
        // +0..+3: 4B IPv4 address in network byte order (NO leading 0x00 byte).
        out.append(contentsOf: serverIP.bytes)
        // +4..+5: 2B big-endian TCP port (0x0224 = 548).
        out.append(UInt8((serverPort >> 8) & 0xFF))
        out.append(UInt8(serverPort & 0xFF))
        // +6..+6+V: 1B Pascal length + AFP volume name bytes.
        out.append(UInt8(volBytes.count))
        out.append(contentsOf: volBytes)
        // +7+V..+10+V: 4B big-endian AFP DirID (2 = volume root).
        out.append(UInt8((directoryID >> 24) & 0xFF))
        out.append(UInt8((directoryID >> 16) & 0xFF))
        out.append(UInt8((directoryID >> 8) & 0xFF))
        out.append(UInt8(directoryID & 0xFF))
        // +11+V: Mandatory 1B AFP PathType = 0x02 (kFPLongName) per CopyAFPPath @ 0x100795e8.
        out.append(pathType)
        // +12+V..: 1B pathLen + NUL-separated AFP path components.
        out.append(UInt8(clampedPath.count))
        out.append(contentsOf: clampedPath)
        return out
    }

    /// Decode a binary `AFPImagePath` descriptor from top-level DHCP option `234`, `235`, `236`, `238`, or `239`
    /// (`TakeApartFilenameTags @ 0x0020c788`, `CopyAFPPath @ 0x100795e8`).
    public static func parse(_ data: Data) -> MacNCAFPPath? {
        let raw = Array(data)
        // Minimum layout: 4B IP + 2B port + 1B volLen + 4B dirID + 1B pathType + 1B pathLen = 13 bytes.
        guard raw.count >= 13 else { return nil }
        let ip = NetBootIPv4(raw[0], raw[1], raw[2], raw[3])
        let port = (UInt16(raw[4]) << 8) | UInt16(raw[5])
        let volLen = Int(raw[6])
        guard 7 + volLen + 6 <= raw.count else { return nil }
        let volName = MacRomanCodec.decode(Array(raw[7..<(7 + volLen)])) ?? ""
        let dirOffset = 7 + volLen
        let dirID = (UInt32(raw[dirOffset]) << 24)
            | (UInt32(raw[dirOffset + 1]) << 16)
            | (UInt32(raw[dirOffset + 2]) << 8)
            | UInt32(raw[dirOffset + 3])
        // +11+V: 1B AFP PathType (0x02 = kFPLongName).
        let pathType = raw[dirOffset + 4]
        let pathLen = Int(raw[dirOffset + 5])
        let pathStart = dirOffset + 6
        guard pathStart + pathLen <= raw.count else { return nil }
        let pathSlice = raw[pathStart..<(pathStart + pathLen)]
        let components: [String]
        if pathSlice.isEmpty {
            components = []
        } else {
            components = pathSlice.split(separator: 0x00, omittingEmptySubsequences: false)
                .map { MacRomanCodec.decode(Array($0)) ?? "" }
                .filter { !$0.isEmpty }
        }
        return MacNCAFPPath(
            serverIP: ip,
            serverPort: port,
            volumeName: volName,
            directoryID: dirID,
            pathType: pathType,
            pathComponents: components
        )
    }
}

/// Structured Classic Mac NetBoot (`macnc`) **top-level** DHCP options (`230–239` / `0xE6–0xEF`).
///
/// Emitted directly as top-level DHCP options in both:
/// 1. NetBoot 2.0 BSDP `SELECT` ACK for Classic Mac OS 9 (`kind == 0`, stored in `/chosen/bsdp-response`), and
/// 2. NetBoot 1.0 BOOTP/DHCP replies (`macnc`, stored in `/chosen/bootp-response`).
///
/// Verified against `Mac OS ROM 9.6.1` (`MacOS_NB9_2002.elf` `FUN_0020d234` + `FUN_0020c980`) and
/// `NetBoot Desktop Admin 1.2` (`.DecodeDHCP_Tags @ 0x1007980c`).
///
/// Text is Mac Roman, as in the paths of the same reply: the boot client passes the user name and password on to
/// the AFP server as they are, and that compares Mac Roman bytes (*Inside AppleTalk, 2nd Ed.*, Ch. 13, FPLogin).
public struct MacNCOptions: Sendable, Equatable {
    /// Top-level DHCP option 230 (`0xE6`, `DHCP_TAG_SERVER_VERS`): 4B BE `UInt32` (`0x00000000`).
    public var serverVersion: UInt32?
    /// Top-level DHCP option 231 (`0xE7`, `DHCP_TAG_SERVER_INFO`): optional Mac Roman server info payload.
    public var serverInfo: String?
    /// Top-level DHCP option 232 (`0xE8`, `DHCP_TAG_USER_NAME`): Mac Roman AFP username (`<= 31` bytes).
    public var userName: String?
    /// Top-level DHCP option 233 (`0xE9`, `DHCP_TAG_PASSWORD`): Mac Roman AFP password (`<= 8` bytes).
    public var password: String?
    /// Top-level DHCP option 234 (`0xEA`, `DHCP_TAG_SSW_BOOT`): slot 0 shared boot system `.img` path.
    public var bootImagePath: MacNCAFPPath?
    /// Top-level DHCP option 235 (`0xEB`, `DHCP_TAG_SSW_PRIVATE`): slot 1 optional private/extra `.img` path (e.g. `Applications HD.img`).
    public var privateImagePath: MacNCAFPPath?
    /// Top-level DHCP option 236 (`0xEC`, `DHCP_TAG_VM_FILE`): slot 2 optional VM/paging `.img` path.
    public var vmFilePath: MacNCAFPPath?
    /// Top-level DHCP option 237 (`0xED`, `DHCP_TAG_MACOS_MACHINE_NAME`): Mac Roman machine name (`<= 63` bytes).
    public var machineName: String?
    /// Top-level DHCP option 238 (`0xEE`, `DHCP_TAG_SSW_SHADOW_BOOT`): slot 0 writable COW shadow `.img` path.
    public var shadowBootImagePath: MacNCAFPPath?
    /// Top-level DHCP option 239 (`0xEF`, `DHCP_TAG_SSW_SHADOW_PRIVATE`): slot 1 writable COW shadow `.img` path.
    public var shadowPrivateImagePath: MacNCAFPPath?

    /// Create structured Classic Mac NetBoot top-level DHCP options (`230–239`).
    public init(
        serverVersion: UInt32? = nil,
        serverInfo: String? = nil,
        userName: String? = nil,
        password: String? = nil,
        bootImagePath: MacNCAFPPath? = nil,
        privateImagePath: MacNCAFPPath? = nil,
        vmFilePath: MacNCAFPPath? = nil,
        machineName: String? = nil,
        shadowBootImagePath: MacNCAFPPath? = nil,
        shadowPrivateImagePath: MacNCAFPPath? = nil
    ) {
        self.serverVersion = serverVersion
        self.serverInfo = serverInfo
        self.userName = userName
        self.password = password
        self.bootImagePath = bootImagePath
        self.privateImagePath = privateImagePath
        self.vmFilePath = vmFilePath
        self.machineName = machineName
        self.shadowBootImagePath = shadowBootImagePath
        self.shadowPrivateImagePath = shadowPrivateImagePath
    }

    /// True if at least one `macnc` option (`230–239`) is present.
    public var hasAnyOption: Bool {
        serverVersion != nil || serverInfo != nil || userName != nil || password != nil
            || bootImagePath != nil || privateImagePath != nil || vmFilePath != nil
            || machineName != nil || shadowBootImagePath != nil || shadowPrivateImagePath != nil
    }

    /// Parse top-level `macnc` DHCP options (`230–239`) from a ``BOOTPPacket``'s top-level `options` array
    /// (`Mac OS ROM 9.6.1` `FUN_0020c980`, `NetBoot Desktop Admin` `.DecodeDHCP_Tags @ 0x1007980c`).
    public static func parse(from options: [DHCPRawOption]) -> MacNCOptions {
        var result = MacNCOptions()
        for opt in options {
            guard let tag = MacNCTag(rawValue: opt.code) else { continue }
            let bytes = Array(opt.value)
            switch tag {
            case .serverVersion:
                if bytes.count == 4 {
                    result.serverVersion = (UInt32(bytes[0]) << 24) | (UInt32(bytes[1]) << 16)
                        | (UInt32(bytes[2]) << 8) | UInt32(bytes[3])
                }
            case .serverInfo:
                result.serverInfo = MacRomanCodec.decode(bytes)
            case .userName:
                result.userName = MacRomanCodec.decode(bytes)
            case .password:
                result.password = MacRomanCodec.decode(bytes)
            case .bootImagePath:
                result.bootImagePath = MacNCAFPPath.parse(opt.value)
            case .privateImagePath:
                result.privateImagePath = MacNCAFPPath.parse(opt.value)
            case .vmFilePath:
                result.vmFilePath = MacNCAFPPath.parse(opt.value)
            case .machineName:
                result.machineName = MacRomanCodec.decode(bytes)
            case .shadowBootImagePath:
                result.shadowBootImagePath = MacNCAFPPath.parse(opt.value)
            case .shadowPrivateImagePath:
                result.shadowPrivateImagePath = MacNCAFPPath.parse(opt.value)
            }
        }
        return result
    }

    /// Parse top-level `macnc` DHCP options (`230–239`) directly from a ``BOOTPPacket``.
    public static func parse(from packet: BOOTPPacket) -> MacNCOptions {
        parse(from: packet.options)
    }

    /// Encode populated `macnc` tags (`230–239`) as **top-level** ``DHCPRawOption`` entries
    /// (NEVER encapsulated inside DHCP Option 43!).
    public func encodeOptions() -> [DHCPRawOption] {
        var out: [DHCPRawOption] = []
        if let serverVersion {
            out.append(DHCPRawOption(code: MacNCTag.serverVersion.rawValue, value: Self.be32Data(serverVersion)))
        }
        if let serverInfo {
            out.append(DHCPRawOption(code: MacNCTag.serverInfo.rawValue, value: MacRomanCodec.encodeWithReplacement(serverInfo).prefix(255)))
        }
        if let userName {
            // `Mac OS ROM` `FUN_0020c980`: copies `[tagLen][bytes]` as Pascal string into 32B `local_88` (max 31 chars).
            out.append(DHCPRawOption(code: MacNCTag.userName.rawValue, value: MacRomanCodec.encodeWithReplacement(userName).prefix(31)))
        }
        if let password {
            // `Mac OS ROM` `FUN_0020c980`: zero-pads into 8B C buffer `auStack_60` (max 8 bytes for Cleartxt Passwrd).
            out.append(DHCPRawOption(code: MacNCTag.password.rawValue, value: MacRomanCodec.encodeWithReplacement(password).prefix(8)))
        }
        if let bootImagePath {
            out.append(DHCPRawOption(code: MacNCTag.bootImagePath.rawValue, value: bootImagePath.encode()))
        }
        if let privateImagePath {
            out.append(DHCPRawOption(code: MacNCTag.privateImagePath.rawValue, value: privateImagePath.encode()))
        }
        if let vmFilePath {
            out.append(DHCPRawOption(code: MacNCTag.vmFilePath.rawValue, value: vmFilePath.encode()))
        }
        if let machineName {
            // `Mac OS ROM` `FUN_0020c980`: max 63 bytes -> `/chosen/AAPL,MacOSMachineName`.
            out.append(DHCPRawOption(code: MacNCTag.machineName.rawValue, value: MacRomanCodec.encodeWithReplacement(machineName).prefix(63)))
        }
        if let shadowBootImagePath {
            out.append(DHCPRawOption(code: MacNCTag.shadowBootImagePath.rawValue, value: shadowBootImagePath.encode()))
        }
        if let shadowPrivateImagePath {
            out.append(DHCPRawOption(
                code: MacNCTag.shadowPrivateImagePath.rawValue,
                value: shadowPrivateImagePath.encode()
            ))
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
    /// Emitted in top-level DHCP tag `234` (`DHCP_TAG_SSW_BOOT`) for Classic Mac OS 9 (`kind == 0`).
    public var systemImageRelativePath: String
    /// Optional relative path of a secondary private/applications disk image on the AFP share
    /// (e.g. `"MacOS92Default.nbi/Applications HD.img"` from `NBImageInfo.plist` `PrivateImage`).
    /// Emitted in top-level DHCP tag `235` (`DHCP_TAG_SSW_PRIVATE`) for Classic Mac OS 9 (`kind == 0`).
    public var privateImageRelativePath: String?
    /// The kinds of Mac that can start from it (`"ppc"`, `"i386"`). Empty: any.
    public var architectures: [String]
    /// Booters that are for one kind of Mac only, by architecture. Others get ``booterTFTPPath``.
    public var bootersByArchitecture: [String: String]
    /// Whether this image is advertised as BSDP `Default Boot Image ID` (sub-option 7).
    public var isDefault: Bool

    /// Create an advertised NetBoot image descriptor.
    public init(
        id: BSDPImageID,
        name: String,
        booterTFTPPath: String,
        systemImageRelativePath: String,
        privateImageRelativePath: String? = nil,
        architectures: [String] = ["ppc"],
        bootersByArchitecture: [String: String] = [:],
        isDefault: Bool = false
    ) {
        self.id = id
        self.name = name
        self.booterTFTPPath = booterTFTPPath
        self.systemImageRelativePath = systemImageRelativePath
        self.privateImageRelativePath = privateImageRelativePath
        self.architectures = architectures
        self.bootersByArchitecture = bootersByArchitecture
        self.isDefault = isDefault
    }

    /// Whether a Mac that names `architecture` in its vendor class can start from this image. One that
    /// names none may try.
    func supports(_ architecture: String) -> Bool {
        architecture.isEmpty || architectures.isEmpty
            || architectures.contains { $0.lowercased() == architecture.lowercased() }
    }

    /// The booter for a Mac of `architecture`.
    func booterPath(for architecture: String) -> String {
        bootersByArchitecture[architecture.lowercased()] ?? booterTFTPPath
    }
}

extension [NetBootAdvertisedImage] {
    /// The image a Mac gets that asks for none: the default one, if it can start from that.
    func defaultImage(for architecture: String) -> NetBootAdvertisedImage? {
        let usable = filter { $0.supports(architecture) }
        return usable.first(where: \.isDefault) ?? usable.first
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

    /// Parse `"startIP-endIP"` (e.g. `"172.29.84.200-172.29.84.219"`).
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

    /// Total number of addresses in `[start, end]` (clamped safely for full `0.0.0.0...255.255.255.255` range).
    public var count: UInt32 {
        UInt32(clamping: UInt64(end.rawValue) - UInt64(start.rawValue) + 1)
    }

    /// Split a raw `"startIP-endIP"` range string into separate editable Start and End IP strings.
    public static func splitRangeText(_ raw: String) -> (start: String, end: String) {
        let trimmed = trimASCIIWhitespace(raw)
        guard !trimmed.isEmpty else { return ("", "") }
        let parts = trimmed.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        if parts.count == 2 {
            return (String(trimASCIIWhitespace(String(parts[0]))), String(trimASCIIWhitespace(String(parts[1]))))
        }
        return (String(trimmed), "")
    }

    /// Re-join separate Start and End IP strings into canonical `"startIP-endIP"` text (or `""` if both are empty).
    public static func joinRangeText(start: String, end: String) -> String {
        let s = trimASCIIWhitespace(start)
        let e = trimASCIIWhitespace(end)
        if s.isEmpty && e.isEmpty { return "" }
        return "\(s)-\(e)"
    }
}

/// Ordered MAC-to-IPv4 static reservation entry for NetBoot 1.0 BOOTP editors and config serialization.
public struct NetBoot1StaticReservationEntry: Sendable, Equatable {
    public var mac: String
    public var ip: String

    public init(mac: String, ip: String) {
        self.mac = mac
        self.ip = ip
    }

    /// Parse comma-, semicolon-, or newline-separated `"MAC=IP"` pairs into ordered normalized entries.
    public static func parseList(_ raw: String) -> [NetBoot1StaticReservationEntry] {
        let trimmed = trimASCIIWhitespace(raw)
        guard !trimmed.isEmpty else { return [] }
        var entries: [NetBoot1StaticReservationEntry] = []
        var indexByMAC: [String: Int] = [:]
        let tokens = trimmed.split(whereSeparator: { $0 == "," || $0 == ";" || $0 == "\n" || $0 == "\r" })
        for tokenSub in tokens {
            let token = trimASCIIWhitespace(String(tokenSub))
            if token.isEmpty { continue }
            let parts = token.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2,
                  let mac = NetBootMACAddress(string: String(parts[0])),
                  let ip = NetBootIPv4(string: String(parts[1])) else {
                continue
            }
            let macStr = mac.description
            let ipStr = ip.description
            if let existing = indexByMAC[macStr] {
                entries[existing] = NetBoot1StaticReservationEntry(mac: macStr, ip: ipStr)
            } else {
                indexByMAC[macStr] = entries.count
                entries.append(NetBoot1StaticReservationEntry(mac: macStr, ip: ipStr))
            }
        }
        return entries
    }

    /// Serialize ordered reservation entries into canonical comma-separated `"mac=ip"` text.
    public static func formatList(_ entries: [NetBoot1StaticReservationEntry]) -> String {
        entries.map { "\($0.mac)=\($0.ip)" }.joined(separator: ", ")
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
    /// Relative path to this client's slot 0 writable boot shadow `.img` inside `shadowVolumeName`
    /// (emitted in top-level DHCP tag `238` `DHCP_TAG_SSW_SHADOW_BOOT` for Classic Mac OS 9).
    public var shadowFileRelativePath: String
    /// Optional relative path to this client's slot 1 writable private shadow `.img` inside `shadowVolumeName`
    /// (emitted in top-level DHCP tag `239` `DHCP_TAG_SSW_SHADOW_PRIVATE` when present).
    public var privateShadowFileRelativePath: String?
    /// Assigned Classic Mac machine name (e.g. `"NetBoot-112233"`, emitted in top-level DHCP tag `237`).
    public var machineName: String
    /// AFP username emitted in top-level DHCP tag `232` (`DHCP_TAG_USER_NAME`) for `.LANDisk` `"Cleartxt Passwrd"`.
    public var afpUsername: String
    /// AFP password (`<= 8` ASCII bytes) emitted in top-level DHCP tag `233` (`DHCP_TAG_PASSWORD`).
    public var afpPassword: String

    /// Create shadow reply metadata.
    public init(
        sharedVolumeName: String = "NetBootImages",
        shadowVolumeName: String = "NetBootClients",
        shadowFileRelativePath: String,
        privateShadowFileRelativePath: String? = nil,
        machineName: String,
        afpUsername: String = BOOTPConstants.defaultNetBootAFPUsername,
        afpPassword: String = BOOTPConstants.defaultNetBootAFPPassword
    ) {
        self.sharedVolumeName = sharedVolumeName
        self.shadowVolumeName = shadowVolumeName
        self.shadowFileRelativePath = shadowFileRelativePath
        self.privateShadowFileRelativePath = privateShadowFileRelativePath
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
    /// When each entry of `netBoot1Allocations` may be given to another Mac.
    private var netBoot1Expirations: [NetBootMACAddress: Date] = [:]
    /// Seconds an address stays reserved after a DHCPOFFER (RFC 2131 §3.1 step 2).
    private static let offerHoldSeconds: TimeInterval = 120
    /// Shortest reservation for a plain BOOTP client. BOOTP has no lease (RFC 1534 §2), so the
    /// client never renews and would keep using the address after a short lease.
    private static let minimumBOOTPHoldSeconds: TimeInterval = 86_400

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
    ///
    /// - Parameter now: Current time, used for NetBoot 1.0 lease expiry.
    public mutating func handleRequest(
        _ request: BOOTPPacket,
        now: Date = Date(),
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

            // Classic Mac OS NetBoot 1.0 clients emit tag 230 (`DHCP_TAG_SERVER_VERS`) as a TOP-LEVEL
            // DHCP option (`Mac OS ROM` `FUN_0020c980`, `NetBoot Desktop Admin` `.DecodeDHCP_Tags @ 0x1007980c`).
            let hasMacNCTopLevelOptions = MacNCOptions.parse(from: request.options).serverVersion != nil

            // Strictly ignore every non-Apple client!
            guard isMacNCVendor || hasMacNCTopLevelOptions else {
                return nil
            }

            // NetBoot 1.0 clients send either pure BOOTP (no Option 53) or DHCPDISCOVER/DHCPREQUEST.
            if msgType == nil || msgType == .discover || msgType == .request {
                return handleNetBoot1Request(
                    request: request,
                    mac: mac,
                    vendorClass: vendorClass,
                    dhcpType: msgType,
                    now: now,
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
                guard img.supports(vendor.architecture) else { return false }
                if !bsdp.attributesFilterList.isEmpty {
                    return bsdp.attributesFilterList.contains(img.id.attributesWord)
                }
                return true
            }
            guard !matching.isEmpty else { return nil }

            let defaultImage = matching.first(where: \.isDefault) ?? matching[0]
            // The default image comes first, because entries are dropped from the end below.
            var listEntries = ([defaultImage] + matching.filter { $0.id != defaultImage.id })
                .map { BSDPImageListEntry(imageID: $0.id, name: $0.name) }

            func makeReply() -> BOOTPPacket {
                let replyBSDP = BSDPOptions(
                    messageType: .list,
                    serverIdentifier: serverIP,
                    serverPriority: serverPriority,
                    defaultBootImageID: defaultImage.id,
                    bootImageList: listEntries
                )

                var replyOptions: [DHCPRawOption] = [
                    DHCPRawOption(code: .dhcpMessageType, value: Data([DHCPMessageType.ack.rawValue])),
                    DHCPRawOption(code: .serverIdentifier, value: Data(serverIP.bytes)),
                    DHCPRawOption(code: .vendorClassIdentifier, value: Data(BOOTPConstants.bsdpVendorClassPrefix.utf8)),
                ]
                // Emit Option 43 split strictly on complete sub-option boundaries so `Startup Disk 9.2.6`
                // (`FUN_1001a174` line 77 -> `FUN_1001a278`) parses every chunk cleanly without RFC 3396 concat.
                replyOptions.append(contentsOf: replyBSDP.encodeDHCPOptions())

                // ProxyDHCP invariant: yiaddr MUST be 0.0.0.0 so we never assign an IP address!
                return BOOTPPacket(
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
                    options: replyOptions
                )
            }

            var reply = makeReply()
            // The client may limit the size of a reply, IP and UDP headers included; every client takes 576 bytes
            // (RFC 2132 §9.10). Leave out the last images rather than send a list it can't receive.
            if let limitBytes = request.optionValue(.maxMessageSize), limitBytes.count == 2 {
                let announced = limitBytes.reduce(0) { $0 << 8 | Int($1) }
                let limit = max(576, announced) - 28
                while listEntries.count > 1, reply.encode().count > limit {
                    listEntries.removeLast()
                    reply = makeReply()
                }
            }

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
                ?? images.defaultImage(for: vendor.architecture)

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

            // Provision per-client shadow allocation.
            let shadow = shadowProvider(mac, image)

            var replyOptions: [DHCPRawOption] = [
                DHCPRawOption(code: .dhcpMessageType, value: Data([DHCPMessageType.ack.rawValue])),
                DHCPRawOption(code: .serverIdentifier, value: Data(serverIP.bytes)),
                DHCPRawOption(code: .vendorClassIdentifier, value: Data(BOOTPConstants.bsdpVendorClassPrefix.utf8)),
            ]

            if image.id.kind == .macOS9 {
                // Classic Mac OS 9 BSDP SELECT ACK (`kind == 0`):
                // Verified against `Mac OS ROM 9.6.1` (`MacOS_NB9_2002.elf` `FUN_0020d234` + `FUN_0020c980`):
                // Open Firmware saves this SELECT ACK in `/chosen/bsdp-response`. `Mac OS ROM` walks
                // `/chosen/dhcp-response` and then `/chosen/bsdp-response` at offset 240, reading ONLY
                // top-level DHCP options `230, 232, 233, 234, [235], 237, 238, [239]`.
                // Option 17 (`root-path`) and Option 43 sub-options `128/129/130` are Mac OS X ONLY and
                // are explicitly ignored by `Mac OS ROM`!
                let replyBSDP = BSDPOptions(
                    messageType: .select,
                    serverIdentifier: serverIP,
                    selectedBootImageID: image.id
                )
                replyOptions.append(contentsOf: replyBSDP.encodeDHCPOptions())
                let macNCOpts = buildMacNCOptions(image: image, shadow: shadow, includeServerInfo: false)
                replyOptions.append(contentsOf: macNCOpts.encodeOptions())
            } else {
                // Mac OS X (`kind == 1/2`) & Diagnostics (`kind == 3`): Option 17 `root-path` +
                // Option 43 sub-options `128/129/130` (`shadowMountPath`, `shadowFilePath`, `machineName`).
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
                replyOptions.append(DHCPRawOption(code: .rootPath, value: Data(rootAFPURL.utf8)))
                replyOptions.append(contentsOf: replyBSDP.encodeDHCPOptions())
            }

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
                file: image.booterPath(for: vendor.architecture),
                hasDHCPMagicCookie: true,
                options: replyOptions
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
        now: Date,
        shadowProvider: (_ mac: NetBootMACAddress, _ image: NetBootAdvertisedImage) -> NetBootShadowReplyInfo
    ) -> NetBootResponderReply? {
        guard let image = images.defaultImage(for: "ppc") else { return nil }
        // A DHCPREQUEST that names another server declines our offer (RFC 2131 §4.3.2).
        let chosenServer = request.serverIdentifier
        if dhcpType == .request, let chosenServer, chosenServer != serverIP { return nil }
        let isKnownClient = netBoot1.reservations[mac] != nil || netBoot1Allocations[mac] != nil
        let requested = request.optionValue(.requestedIPAddress).flatMap { NetBootIPv4(bytes: Array($0)) }
            ?? (request.ciaddr == .zero ? nil : request.ciaddr)
        // Without a server identifier the client confirms or renews an address. If it has none from here, another
        // server gave it the address, and only that one may answer.
        if dhcpType == .request, chosenServer == nil, requested != nil, !isKnownClient { return nil }
        guard let assignedIP = allocateNetBoot1IP(for: mac, dhcpType: dhcpType, now: now) else {
            // No static reservation and no free pool IP -> silently ignore!
            return nil
        }
        if dhcpType == .request, let requested, requested != assignedIP {
            return netBoot1Refusal(request: request, mac: mac, image: image, vendorClass: vendorClass)
        }

        let shadow = shadowProvider(mac, image)
        // Build authentic top-level DHCP options `230–239` (`0xE6–0xEF`) per `Mac OS ROM 9.6.1`
        // (`FUN_0020c980`) and `NetBoot Desktop Admin 1.2` (`.DecodeDHCP_Tags @ 0x1007980c`).
        // NEVER wrap `macnc` options inside DHCP Option 43 (`0x2B`)!
        let macNCOpts = buildMacNCOptions(image: image, shadow: shadow, includeServerInfo: true)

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
        options.append(contentsOf: macNCOpts.encodeOptions())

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
            file: image.booterPath(for: "ppc"),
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

    /// DHCPNAK for a request for an address other than the client's own (RFC 2131 §4.3.2, table 3 in §4.3.1). The
    /// client then starts over with DHCPDISCOVER.
    private func netBoot1Refusal(
        request: BOOTPPacket,
        mac: NetBootMACAddress,
        image: NetBootAdvertisedImage,
        vendorClass: String?
    ) -> NetBootResponderReply {
        let reply = BOOTPPacket(
            op: .bootReply,
            htype: request.htype,
            hlen: request.hlen,
            hops: 0,
            xid: request.xid,
            secs: 0,
            flags: request.flags,
            ciaddr: .zero,
            yiaddr: .zero,
            siaddr: .zero,
            giaddr: request.giaddr,
            chaddr: request.chaddr,
            sname: "",
            file: "",
            hasDHCPMagicCookie: true,
            options: [
                DHCPRawOption(code: .dhcpMessageType, value: Data([DHCPMessageType.nak.rawValue])),
                DHCPRawOption(code: .serverIdentifier, value: Data(serverIP.bytes)),
            ]
        )
        return NetBootResponderReply(
            packet: reply,
            destinationPort: BOOTPConstants.clientPort,
            // The address in the request is not valid, so only a broadcast is sure to arrive.
            shouldBroadcast: true,
            kind: .netBoot1BOOTP,
            clientMAC: mac.description,
            assignedIP: nil,
            imageName: image.name,
            clientHardware: vendorClass ?? "macnc"
        )
    }

    /// Build authentic top-level Classic Mac NetBoot DHCP options (`230–239`) shared by
    /// Classic Mac OS 9 BSDP `SELECT` ACK (`kind == 0`, `/chosen/bsdp-response`) and
    /// NetBoot 1.0 BOOTP replies (`/chosen/bootp-response`).
    ///
    /// Verified against `Mac OS ROM 9.6.1` (`FUN_0020d234`, `FUN_0020c980`, `FUN_0020c788`) and
    /// `.LANDisk` (`LANDisk_922.pef` `.afp_login @ 0x10002840`, `.InitCOWShadowMap @ 0x10001ab4`).
    private func buildMacNCOptions(
        image: NetBootAdvertisedImage,
        shadow: NetBootShadowReplyInfo,
        includeServerInfo: Bool
    ) -> MacNCOptions {
        let sharedComponents = image.systemImageRelativePath
            .split(separator: "/")
            .map(String.init)
        let privateComponents = image.privateImageRelativePath?
            .split(separator: "/")
            .map(String.init)
        let shadowComponents = shadow.shadowFileRelativePath
            .split(separator: "/")
            .map(String.init)
        let privateShadowComponents = shadow.privateShadowFileRelativePath?
            .split(separator: "/")
            .map(String.init)

        // `.LANDisk` hardcodes `"Cleartxt Passwrd"` with no guest fallback; fall back to default
        // NetBoot credentials if caller left username empty so tags 232 & 233 are always populated.
        let effectiveUser = shadow.afpUsername.isEmpty ? BOOTPConstants.defaultNetBootAFPUsername : shadow.afpUsername
        let effectivePass = shadow.afpUsername.isEmpty ? BOOTPConstants.defaultNetBootAFPPassword : shadow.afpPassword

        let bootPath = MacNCAFPPath(
            serverIP: serverIP,
            serverPort: afpPort,
            volumeName: shadow.sharedVolumeName,
            directoryID: 2,
            pathComponents: sharedComponents
        )
        let privatePath: MacNCAFPPath? = (privateComponents?.isEmpty == false)
            ? MacNCAFPPath(
                serverIP: serverIP,
                serverPort: afpPort,
                volumeName: shadow.sharedVolumeName,
                directoryID: 2,
                pathComponents: privateComponents!
            )
            : nil
        let shadowBootPath: MacNCAFPPath? = !shadowComponents.isEmpty
            ? MacNCAFPPath(
                serverIP: serverIP,
                serverPort: afpPort,
                volumeName: shadow.shadowVolumeName,
                directoryID: 2,
                pathComponents: shadowComponents
            )
            : nil
        let shadowPrivatePath: MacNCAFPPath? = (privateShadowComponents?.isEmpty == false)
            ? MacNCAFPPath(
                serverIP: serverIP,
                serverPort: afpPort,
                volumeName: shadow.shadowVolumeName,
                directoryID: 2,
                pathComponents: privateShadowComponents!
            )
            : nil

        return MacNCOptions(
            serverVersion: 0,
            serverInfo: includeServerInfo ? serverName : nil,
            userName: effectiveUser,
            password: effectivePass,
            bootImagePath: bootPath,
            privateImagePath: privatePath,
            vmFilePath: nil,
            machineName: shadow.machineName,
            shadowBootImagePath: shadowBootPath,
            shadowPrivateImagePath: shadowPrivatePath
        )
    }

    /// Whether the NetBoot 1.0 pool address of `mac` is still leased at `now`.
    public func isNetBoot1LeaseActive(for mac: NetBootMACAddress, now: Date = Date()) -> Bool {
        netBoot1Expirations[mac].map { $0 > now } ?? false
    }

    /// End of the reservation made by a reply to `dhcpType` at `now`.
    private func netBoot1Expiry(dhcpType: DHCPMessageType?, now: Date) -> Date {
        // RFC 2131 §3.3: 0xFFFFFFFF is an infinite lease.
        let lease = netBoot1.leaseTimeSeconds == .max
            ? Date.distantFuture
            : now.addingTimeInterval(TimeInterval(netBoot1.leaseTimeSeconds))
        switch dhcpType {
        case .discover: return now.addingTimeInterval(Self.offerHoldSeconds)
        case nil: return max(lease, now.addingTimeInterval(Self.minimumBOOTPHoldSeconds))
        default: return lease
        }
    }

    /// Resolve a NetBoot 1.0 IPv4 address for `mac`: static reservation first, then non-overlapping pool.
    ///
    /// Prefers an address that was never assigned, then the one whose lease expired longest ago
    /// (RFC 2131 §4.3.1).
    private mutating func allocateNetBoot1IP(
        for mac: NetBootMACAddress,
        dhcpType: DHCPMessageType?,
        now: Date
    ) -> NetBootIPv4? {
        let expiry = netBoot1Expiry(dhcpType: dhcpType, now: now)
        if let reserved = netBoot1.reservations[mac] {
            return reserved
        }
        if let existing = netBoot1Allocations[mac],
           let range = netBoot1.ipRange,
           range.contains(existing) {
            netBoot1Expirations[mac] = max(expiry, netBoot1Expirations[mac] ?? expiry)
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
                netBoot1Expirations[mac] = expiry
                return candidate
            }
            if raw == UInt32.max { break }
            raw += 1
        }

        let reserved = Set(netBoot1.reservations.values)
        guard let oldest = netBoot1Expirations
            .filter({ entry in
                entry.value <= now
                    && netBoot1Allocations[entry.key].map { range.contains($0) && !reserved.contains($0) && $0 != serverIP } == true
            })
            .min(by: { $0.value < $1.value }),
            let address = netBoot1Allocations.removeValue(forKey: oldest.key) else {
            return nil
        }
        netBoot1Expirations.removeValue(forKey: oldest.key)
        netBoot1Allocations[mac] = address
        netBoot1Expirations[mac] = expiry
        return address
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
