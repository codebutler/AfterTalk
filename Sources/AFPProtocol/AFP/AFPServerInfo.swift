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

    public enum NetworkAddress: Sendable {
        case ip(String, UInt16?)  // IPv4 address with optional port
        case ipv6(String, UInt16?)  // IPv6 address with optional port
        case dns(String)  // DNS name
        case unknown(UInt8, Data)  // Unknown address type
    }

    public init(data: Data) throws {
        // Use swift-binary-parsing for the main parsing
        let result: AFPServerInfo = try data.withParserSpan { input in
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

            let optionalSlotCount: Int
            if flags.contains(.supportsUTF8ServerName) {
                optionalSlotCount = 4
            } else if flags.contains(.supportsOpenDirectory) {
                optionalSlotCount = 3
            } else if flags.contains(.supportsTCP) {
                optionalSlotCount = 2
            } else if flags.contains(.supportsServerSignature) {
                optionalSlotCount = 1
            } else {
                optionalSlotCount = 0
            }

            if optionalSlotCount > 0 && input.startPosition < earliestSection {
                if input.startPosition % 2 != 0 && input.count >= 1 {
                    _ = try? UInt8(parsing: &input)  // Skip alignment pad byte
                }
            }

            func readOptionalSlot() -> UInt16 {
                guard input.startPosition + 2 <= earliestSection, input.count >= 2 else { return 0 }
                return (try? UInt16(parsingBigEndian: &input)) ?? 0
            }

            let signatureOffset: UInt16 = optionalSlotCount >= 1 ? readOptionalSlot() : 0
            let networkAddressesOffset: UInt16 = optionalSlotCount >= 2 ? readOptionalSlot() : 0
            let directoryNamesOffset: UInt16 = optionalSlotCount >= 3 ? readOptionalSlot() : 0
            let utf8ServerNameOffset: UInt16 = optionalSlotCount >= 4 ? readOptionalSlot() : 0

            // Parse machine type string at offset (MacRoman)
            var machineType = ""
            if machineTypeOffset > 0 {
                var offsetSpan = try input.seeking(toAbsoluteOffset: Int(machineTypeOffset))
                machineType = (try? String(parsingMacRomanPascal: &offsetSpan)) ?? ""
            }

            // Parse AFP version strings at offset
            var versions: [String] = []
            if afpVersionsOffset > 0 {
                var offsetSpan = try input.seeking(toAbsoluteOffset: Int(afpVersionsOffset))
                if let count = try? UInt8(parsing: &offsetSpan) {
                    for _ in 0..<count {
                        if let v = try? String(parsingMacRomanPascal: &offsetSpan) {
                            versions.append(v)
                        }
                    }
                }
            }

            // Parse UAM list at offset
            var uams: [String] = []
            if uamOffset > 0 {
                var offsetSpan = try input.seeking(toAbsoluteOffset: Int(uamOffset))
                if let count = try? UInt8(parsing: &offsetSpan) {
                    for _ in 0..<count {
                        if let u = try? String(parsingMacRomanPascal: &offsetSpan) {
                            uams.append(u)
                        }
                    }
                }
            }

            // Parse volume icon at offset (optional)
            var icon: Data? = nil
            if volumeIconOffset > 0 {
                var offsetSpan = try input.seeking(toAbsoluteOffset: Int(volumeIconOffset))
                icon = try? Data(parsing: &offsetSpan, byteCount: 256)  // 128 bytes icon + 128 bytes mask
            }

            // Parse server signature at offset (AFP 2.2+)
            var signature: Data? = nil
            if flags.contains(.supportsServerSignature), signatureOffset > 0 {
                var offsetSpan = try input.seeking(toAbsoluteOffset: Int(signatureOffset))
                signature = try? Data(parsing: &offsetSpan, byteCount: 16)
            }

            // Parse network addresses at offset (AFP 2.2+, requires supportsTCP flag)
            var addresses: [NetworkAddress] = []
            if flags.contains(.supportsTCP), networkAddressesOffset > 0 {
                var offsetSpan = try input.seeking(toAbsoluteOffset: Int(networkAddressesOffset))
                if let count = try? UInt8(parsing: &offsetSpan), count > 0 {
                    for _ in 0..<count {
                        if let addr = try? Self.parseNetworkAddress(from: &offsetSpan) {
                            addresses.append(addr)
                        }
                    }
                }
            }

            // Parse directory service names at offset (AFP 3.0+, requires supportsOpenDirectory flag)
            var directoryNames: [String] = []
            if flags.contains(.supportsOpenDirectory), directoryNamesOffset > 0 {
                var offsetSpan = try input.seeking(toAbsoluteOffset: Int(directoryNamesOffset))
                if let count = try? UInt8(parsing: &offsetSpan), count > 0 {
                    for _ in 0..<count {
                        if let name = try? String(parsingMacRomanPascal: &offsetSpan) {
                            directoryNames.append(name)
                        }
                    }
                }
            }

            // Parse UTF-8 server name at offset (AFP 3.0+, 2-byte big-endian length + UTF-8 bytes)
            var utf8ServerName: String? = nil
            if flags.contains(.supportsUTF8ServerName), utf8ServerNameOffset > 0 {
                var offsetSpan = try input.seeking(toAbsoluteOffset: Int(utf8ServerNameOffset))
                if let nameLen = try? UInt16(parsingBigEndian: &offsetSpan),
                   let nameData = try? Data(parsing: &offsetSpan, byteCount: Int(nameLen)) {
                    utf8ServerName = String(decoding: nameData, as: UTF8.self)
                }
            }

            return AFPServerInfo(
                serverName: serverName,
                machineType: machineType,
                afpVersions: versions,
                uamList: uams,
                volumeIconAndMask: icon,
                serverFlags: flags,
                serverSignature: signature,
                networkAddresses: addresses,
                directoryNames: directoryNames,
                utf8ServerName: utf8ServerName
            )
        }
        self = result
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
