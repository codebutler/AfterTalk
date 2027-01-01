// BOOTPPacket.swift
// Utilities
//
// BOOTP and DHCP packets, for the NetBoot server and for MacIP, which asks the network for addresses.
//
// - RFC 951: Bootstrap Protocol (BOOTP), section 3
// - RFC 1542: Clarifications and Extensions for BOOTP (packets of at least 300 bytes)
// - RFC 2131: Dynamic Host Configuration Protocol, section 2
// - RFC 2132: DHCP Options and BOOTP Vendor Extensions
//
// The notes on Apple's BSDP and NetBoot 1.0 are explained at the top of BOOTPWire.swift in NetBootServer.

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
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
