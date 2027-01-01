// IPv4Address.swift
// MacIPGateway
//
// Pure-Swift IPv4 address and CIDR subnet value types used across the MacIP
// control plane, lease manager, IPv4 packet parser, and userspace NAT engine.

public import Foundation

/// A 32-bit IPv4 address stored in host byte order (e.g. `192.168.199.1` = `0xC0A8C701`).
public struct IPv4Address: Hashable, Comparable, Sendable, Codable, CustomStringConvertible {
    public let rawValue: UInt32

    public static let zero = IPv4Address(rawValue: 0)
    public static let broadcast = IPv4Address(rawValue: 0xFFFF_FFFF)
    public static let loopback = IPv4Address(127, 0, 0, 1)
    public static let cloudflareDNS = IPv4Address(1, 1, 1, 1)

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    public init(_ a: UInt8, _ b: UInt8, _ c: UInt8, _ d: UInt8) {
        self.rawValue = (UInt32(a) << 24) | (UInt32(b) << 16) | (UInt32(c) << 8) | UInt32(d)
    }

    /// Parse a big-endian 4-byte slice at `offset`.
    public init?(bigEndianBytes data: Data, at offset: Int = 0) {
        guard offset >= 0, offset + 4 <= data.count else { return nil }
        let base = data.startIndex + offset
        let a = UInt32(data[base])
        let b = UInt32(data[base + 1])
        let c = UInt32(data[base + 2])
        let d = UInt32(data[base + 3])
        self.rawValue = (a << 24) | (b << 16) | (c << 8) | d
    }

    /// Parse dotted-decimal IPv4 string (e.g. `"192.168.199.1"`).
    public init?(_ dotted: String) {
        let trimmed = dotted.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var octets: [UInt8] = []
        octets.reserveCapacity(4)
        for part in parts {
            guard !part.isEmpty, part.allSatisfy(\.isASCII), part.allSatisfy(\.isNumber),
                  let val = UInt8(part) else {
                return nil
            }
            // Reject ambiguous leading zeros like "01" (except "0").
            if part.count > 1 && part.first == "0" { return nil }
            octets.append(val)
        }
        self.init(octets[0], octets[1], octets[2], octets[3])
    }

    public var octets: (UInt8, UInt8, UInt8, UInt8) {
        (
            UInt8((rawValue >> 24) & 0xFF),
            UInt8((rawValue >> 16) & 0xFF),
            UInt8((rawValue >> 8) & 0xFF),
            UInt8(rawValue & 0xFF)
        )
    }

    public var bigEndianBytes: [UInt8] {
        let (a, b, c, d) = octets
        return [a, b, c, d]
    }

    public var bigEndianData: Data {
        Data(bigEndianBytes)
    }

    public var description: String {
        let (a, b, c, d) = octets
        return "\(a).\(b).\(c).\(d)"
    }

    public var isZero: Bool { rawValue == 0 }

    public var isMulticast: Bool {
        (rawValue & 0xF000_0000) == 0xE000_0000
    }

    public static func < (lhs: IPv4Address, rhs: IPv4Address) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// An IPv4 CIDR subnet (e.g. `192.168.199.0/24`).
public struct IPv4Subnet: Hashable, Sendable, Codable, CustomStringConvertible {
    public let network: IPv4Address
    public let prefixLength: UInt8

    /// Default MacIP gateway subnet (`192.168.199.0/24`).
    public static let defaultMacIP = IPv4Subnet(network: IPv4Address(192, 168, 199, 0), prefixLength: 24)!

    public init?(network: IPv4Address, prefixLength: UInt8) {
        guard prefixLength >= 8, prefixLength <= 30 else { return nil }
        let maskBits: UInt32 = prefixLength == 0 ? 0 : (~UInt32(0) << (32 - UInt32(prefixLength)))
        self.network = IPv4Address(rawValue: network.rawValue & maskBits)
        self.prefixLength = prefixLength
    }

    /// Parse CIDR notation such as `"192.168.199.0/24"`.
    public init?(cidr: String) {
        let trimmed = cidr.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2,
              let ip = IPv4Address(String(parts[0])),
              let prefix = UInt8(parts[1]) else {
            return nil
        }
        self.init(network: ip, prefixLength: prefix)
    }

    public var mask: IPv4Address {
        let bits: UInt32 = prefixLength == 0 ? 0 : (~UInt32(0) << (32 - UInt32(prefixLength)))
        return IPv4Address(rawValue: bits)
    }

    public var broadcast: IPv4Address {
        IPv4Address(rawValue: network.rawValue | ~mask.rawValue)
    }

    /// Conventional gateway IP (`.1` in the subnet).
    public var defaultGateway: IPv4Address {
        IPv4Address(rawValue: network.rawValue + 1)
    }

    /// First usable host address after the network address.
    public var firstHost: IPv4Address {
        IPv4Address(rawValue: network.rawValue + 1)
    }

    /// Last usable host address before the broadcast address.
    public var lastHost: IPv4Address {
        IPv4Address(rawValue: broadcast.rawValue - 1)
    }

    /// Default dynamic lease pool range (`192.168.199.10–250` for a `/24`, or clamped
    /// to usable hosts after the gateway on smaller subnets).
    public var defaultDynamicPool: ClosedRange<IPv4Address> {
        let hostCount = broadcast.rawValue - network.rawValue
        if hostCount >= 255 {
            let start = IPv4Address(rawValue: network.rawValue + 10)
            let end = IPv4Address(rawValue: min(broadcast.rawValue - 5, network.rawValue + 250))
            if start <= end {
                return start...end
            }
        }
        let start = IPv4Address(rawValue: min(lastHost.rawValue, defaultGateway.rawValue + 1))
        return start...lastHost
    }

    public func contains(_ address: IPv4Address) -> Bool {
        (address.rawValue & mask.rawValue) == network.rawValue
    }

    public func isUsableHost(_ address: IPv4Address) -> Bool {
        contains(address) && address != network && address != broadcast
    }

    public var description: String {
        "\(network)/\(prefixLength)"
    }
}

/// Best-effort system DNS server detection (reads `/etc/resolv.conf`, falling back to `1.1.1.1`).
public enum SystemDNSResolver {
    public static func defaultDNSServer() -> IPv4Address {
        firstServer(in: "/etc/resolv.conf") ?? .cloudflareDNS
    }

    /// The first DNS server in a file laid out as `resolv.conf(5)` that other computers can reach too.
    static func firstServer(in file: String) -> IPv4Address? {
        guard let contents = try? String(contentsOfFile: file, encoding: .utf8) else { return nil }
        for rawLine in contents.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("nameserver") else { continue }
            let fields = line.split(whereSeparator: \.isWhitespace)
            if fields.count >= 2,
               let ip = IPv4Address(String(fields[1])),
               !ip.isZero,
               ip.octets.0 != 127 {
                return ip
            }
        }
        return nil
    }
}
