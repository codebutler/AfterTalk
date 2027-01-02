// AFPServerInfo.swift
// AFPProtocol
//
// What a server says about itself before the login (FPGetSrvrInfo).

import BinaryParsing
#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
import Utilities

// MARK: - Server Info

/// Information about an AFP server returned by FPGetSrvrInfo
public struct AFPServerInfo: Sendable {
    public let serverName: String
    public let machineType: String
    public let afpVersions: [String]
    public let uamList: [String]
    public let volumeIconAndMask: Data?
    public let serverFlags: ServerFlags

    /// Optional fields (AFP 3.0+)
    public let serverSignature: Data?
    public let networkAddresses: [NetworkAddress]
    public let directoryNames: [String]
    public let utf8ServerName: String?

    /// What the server can do: the Flags word of FPGetSrvrInfo (*AFP Version 2.1*, p. 7).
    public struct ServerFlags: OptionSet, Sendable {
        public let rawValue: UInt16

        public init(rawValue: UInt16) {
            self.rawValue = rawValue
        }

        public static let supportsCopyFile = ServerFlags(rawValue: 0x0001)
        public static let supportsChangeablePasswords = ServerFlags(rawValue: 0x0002)
        public static let noSavePassword = ServerFlags(rawValue: 0x0004)
        public static let supportsServerMessages = ServerFlags(rawValue: 0x0008)
        public static let supportsServerSignature = ServerFlags(rawValue: 0x0010)
        public static let supportsTCP = ServerFlags(rawValue: 0x0020)
        public static let supportsServerNotifications = ServerFlags(rawValue: 0x0040)
        public static let supportsReconnect = ServerFlags(rawValue: 0x0080)
        public static let supportsOpenDirectory = ServerFlags(rawValue: 0x0100)
        public static let supportsUTF8ServerName = ServerFlags(rawValue: 0x0200)
        public static let supportsUUIDs = ServerFlags(rawValue: 0x0400)
        public static let supportsSuperClient = ServerFlags(rawValue: 0x8000)
    }

    /// An address at which the server can be reached, as FPGetSrvrInfo lists them from AFP 2.2 on.
    public enum NetworkAddress: Sendable {
        case ip(String, UInt16?)  // IPv4 address with optional port
        case ipv6(String, UInt16?)  // IPv6 address with optional port
        case dns(String)  // DNS name
        case unknown(UInt8, Data)  // Unknown address type
    }

    public init(data: Data) throws {
        // Use swift-binary-parsing for the main parsing
        self = try data.withParserSpan { input in
            // Read offset table
            let machineTypeOffset = try UInt16(parsingBigEndian: &input)
            let afpVersionsOffset = try UInt16(parsingBigEndian: &input)
            let uamOffset = try UInt16(parsingBigEndian: &input)
            let volumeIconOffset = try UInt16(parsingBigEndian: &input)
            let flags = ServerFlags(rawValue: try UInt16(parsingBigEndian: &input))

            // Server name is a Pascal string immediately after flags (MacRoman)
            let serverName = try String(parsingMacRomanPascal: &input)

            // After server name, align to even boundary for optional positional offsets
            // (AFP 2.2/3.x spec; verified against ASIP 6.2.0 SetupGetStatus @ 1006ff9c &
            // ASIP 6.3.3 @ 10071ac0, which reserve positional 2-byte offset slots in order:
            //   slot 0: signatureOffset        (if any of SrvrSig, TCP, OpenDir, UTF8Name set)
            //   slot 1: networkAddressesOffset (if any of TCP, OpenDir, UTF8Name set)
            //   slot 2: directoryNamesOffset   (if any of OpenDir, UTF8Name set)
            //   slot 3: utf8ServerNameOffset   (if UTF8Name set)
            // Bound reads by the earliest variable section offset so pre-2.2 servers never
            // have machineType/versions bytes misinterpreted as optional offsets.)
            let earliestSection: Int = [machineTypeOffset, afpVersionsOffset, uamOffset, volumeIconOffset]
                .filter { $0 > 0 }
                .map { Int($0) }
                .min() ?? data.count

            let slots = Self.optionalOffsets(&input, flags: flags, end: earliestSection)

            var icon: Data?
            if volumeIconOffset > 0 {
                var section = try input.seeking(toAbsoluteOffset: Int(volumeIconOffset))
                icon = try? Data(parsing: &section, byteCount: 256)  // 128 bytes icon + 128 bytes mask
            }
            var signature: Data?
            if flags.contains(.supportsServerSignature), slots.signature > 0 {
                var section = try input.seeking(toAbsoluteOffset: Int(slots.signature))
                signature = try? Data(parsing: &section, byteCount: 16)
            }

            return AFPServerInfo(
                serverName: serverName,
                machineType: try Self.string(&input, at: machineTypeOffset),
                afpVersions: try Self.strings(&input, at: afpVersionsOffset),
                uamList: try Self.strings(&input, at: uamOffset),
                volumeIconAndMask: icon,
                serverFlags: flags,
                serverSignature: signature,
                networkAddresses: flags.contains(.supportsTCP)
                    ? try Self.networkAddresses(&input, at: slots.networkAddresses) : [],
                directoryNames: flags.contains(.supportsOpenDirectory)
                    ? try Self.strings(&input, at: slots.directoryNames) : [],
                utf8ServerName: flags.contains(.supportsUTF8ServerName)
                    ? try Self.utf8String(&input, at: slots.utf8ServerName) : nil
            )
        }
    }

    /// Where the parts are that newer servers add. 0 means that a part is missing.
    private struct OptionalOffsets {
        var signature: UInt16 = 0
        var networkAddresses: UInt16 = 0
        var directoryNames: UInt16 = 0
        var utf8ServerName: UInt16 = 0
    }

    /// Reads the offsets after the server name. Which of them exist depends on the flags.
    private static func optionalOffsets(
        _ input: inout ParserSpan, flags: ServerFlags, end: Int
    ) -> OptionalOffsets {
        var offsets = OptionalOffsets()
        let count: Int
        if flags.contains(.supportsUTF8ServerName) {
            count = 4
        } else if flags.contains(.supportsOpenDirectory) {
            count = 3
        } else if flags.contains(.supportsTCP) {
            count = 2
        } else if flags.contains(.supportsServerSignature) {
            count = 1
        } else {
            return offsets
        }
        if input.startPosition < end, input.startPosition % 2 != 0 {
            _ = try? UInt8(parsing: &input)  // Skip alignment pad byte
        }
        let slots: [WritableKeyPath<OptionalOffsets, UInt16>] = [
            \.signature, \.networkAddresses, \.directoryNames, \.utf8ServerName,
        ]
        for slot in slots.prefix(count) where input.startPosition + 2 <= end {
            offsets[keyPath: slot] = (try? UInt16(parsingBigEndian: &input)) ?? 0
        }
        return offsets
    }

    /// The MacRoman Pascal string at `offset`.
    private static func string(_ input: inout ParserSpan, at offset: UInt16) throws -> String {
        guard offset > 0 else { return "" }
        var section = try input.seeking(toAbsoluteOffset: Int(offset))
        return (try? String(parsingMacRomanPascal: &section)) ?? ""
    }

    /// A count and that many MacRoman Pascal strings at `offset`. Those that can't be read are left out.
    private static func strings(_ input: inout ParserSpan, at offset: UInt16) throws -> [String] {
        guard offset > 0 else { return [] }
        var section = try input.seeking(toAbsoluteOffset: Int(offset))
        guard let count = try? UInt8(parsing: &section) else { return [] }
        var strings: [String] = []
        for _ in 0..<count {
            if let string = try? String(parsingMacRomanPascal: &section) { strings.append(string) }
        }
        return strings
    }

    /// A 2-byte big-endian length and that many UTF-8 bytes at `offset` (AFP 3.0+).
    private static func utf8String(_ input: inout ParserSpan, at offset: UInt16) throws -> String? {
        guard offset > 0 else { return nil }
        var section = try input.seeking(toAbsoluteOffset: Int(offset))
        guard let length = try? UInt16(parsingBigEndian: &section),
              let bytes = try? Data(parsing: &section, byteCount: Int(length)) else { return nil }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// The server's addresses at `offset` (AFP 2.2+).
    private static func networkAddresses(_ input: inout ParserSpan, at offset: UInt16) throws -> [NetworkAddress] {
        guard offset > 0 else { return [] }
        var section = try input.seeking(toAbsoluteOffset: Int(offset))
        guard let count = try? UInt8(parsing: &section) else { return [] }
        var addresses: [NetworkAddress] = []
        for _ in 0..<count {
            if let address = try? parseNetworkAddress(from: &section) { addresses.append(address) }
        }
        return addresses
    }

    /// Internal memberwise initializer
    private init(
        serverName: String,
        machineType: String,
        afpVersions: [String],
        uamList: [String],
        volumeIconAndMask: Data?,
        serverFlags: ServerFlags,
        serverSignature: Data?,
        networkAddresses: [NetworkAddress],
        directoryNames: [String],
        utf8ServerName: String?
    ) {
        self.serverName = serverName
        self.machineType = machineType
        self.afpVersions = afpVersions
        self.uamList = uamList
        self.volumeIconAndMask = volumeIconAndMask
        self.serverFlags = serverFlags
        self.serverSignature = serverSignature
        self.networkAddresses = networkAddresses
        self.directoryNames = directoryNames
        self.utf8ServerName = utf8ServerName
    }

    private static func parseNetworkAddress(from input: inout ParserSpan) throws -> NetworkAddress
    {
        let length = try UInt8(parsing: &input)
        let tag = try UInt8(parsing: &input)
        guard length >= 2 else {
            throw AFPError.protocolError("Invalid address length: \(length)")
        }
        let addressData = try Data(parsing: &input, byteCount: Int(length) - 2)

        // Per Apple Filing Protocol Specification (FPGetSrvrInfo Network Addresses):
        // Tag 0x01: 4-byte IPv4 address (no port)
        // Tag 0x02: 4-byte IPv4 address + 2-byte port
        // Tag 0x03: 4-byte DDP address (net 2B + node 1B + socket 1B)
        // Tag 0x04: DNS name
        // Tag 0x05: SSH tunnel
        // Tag 0x06: 16-byte IPv6 address (no port)
        // Tag 0x07: 16-byte IPv6 address + 2-byte port
        switch tag {
        case 0x01:  // IPv4 without port
            guard addressData.count >= 4 else {
                throw AFPError.protocolError("Invalid IPv4 address: need at least 4 bytes, got \(addressData.count)")
            }
            let b = addressData.startIndex
            let ip = "\(addressData[b]).\(addressData[b + 1]).\(addressData[b + 2]).\(addressData[b + 3])"
            return .ip(ip, nil)

        case 0x02:  // IPv4 with port
            guard addressData.count >= 6 else {
                throw AFPError.protocolError("Invalid IPv4+port address: need 6 bytes, got \(addressData.count)")
            }
            let b = addressData.startIndex
            let ip = "\(addressData[b]).\(addressData[b + 1]).\(addressData[b + 2]).\(addressData[b + 3])"
            let port = addressData.readUInt16(at: 4)
            return .ip(ip, port)

        case 0x04:  // DNS name
            return .dns(String(data: addressData, encoding: .utf8) ?? "")

        case 0x06:  // IPv6 without port (16 bytes)
            guard addressData.count >= 16 else {
                throw AFPError.protocolError("Invalid IPv6 address: need 16 bytes, got \(addressData.count)")
            }
            return .ipv6(formatIPv6(addressData), nil)

        case 0x07:  // IPv6 with port (16 bytes + 2-byte port)
            guard addressData.count >= 18 else {
                throw AFPError.protocolError("Invalid IPv6+port address: need 18 bytes, got \(addressData.count)")
            }
            let port = addressData.readUInt16(at: 16)
            return .ipv6(formatIPv6(addressData), port)

        default:
            return .unknown(tag, addressData)
        }
    }

    private static func formatIPv6(_ data: Data) -> String {
        let groups = (0..<8).map { i -> String in
            let word = data.readUInt16(at: i * 2)
            return String(word, radix: 16)
        }
        return groups.joined(separator: ":")
    }
}
