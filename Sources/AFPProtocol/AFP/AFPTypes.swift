// AFPTypes.swift
// AfterTalkFS
//
// Core data types and structures for the AFP protocol

import BinaryParsing
#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
public import Utilities

// MARK: - AFP Version

/// Supported AFP protocol versions
/// Note: Classic Mac OS servers (System 6-9) use "AFPVersion X.X" format
/// Modern servers (Mac OS X) use "AFPX.X" format
/// We use the classic format in rawValue since it's the common denominator
public enum AFPVersion: String, Comparable, CaseIterable, Sendable {
    case afp11 = "AFPVersion 1.1"  // System 6.0.x (AppleShare 1.1/2.0), Apple IIgs (GS/OS)
    case afp20 = "AFPVersion 2.0"  // System 6/7, AppleShare 2.0
    case afp21 = "AFPVersion 2.1"  // System 7.5+, AppleShare 3.0
    case afp22 = "AFPVersion 2.2"  // Mac OS 8.5, AppleShare 3.8
    case afp30 = "AFP3.0"  // Mac OS X 10.0
    case afp31 = "AFP3.1"  // Mac OS X 10.2
    case afp32 = "AFP3.2"  // Mac OS X 10.3
    case afp33 = "AFP3.3"  // Mac OS X 10.4
    case afp34 = "AFP3.4"  // Mac OS X 10.5+

    public static func < (lhs: AFPVersion, rhs: AFPVersion) -> Bool {
        let order: [AFPVersion] = [.afp11, .afp20, .afp21, .afp22, .afp30, .afp31, .afp32, .afp33, .afp34]
        guard let lIndex = order.firstIndex(of: lhs),
            let rIndex = order.firstIndex(of: rhs)
        else {
            return false
        }
        return lIndex < rIndex
    }

    /// Whether this version supports large files (>2GB)
    var supportsLargeFiles: Bool {
        return self >= .afp30
    }

    /// Whether this version supports UTF-8 pathnames
    var supportsUTF8: Bool {
        return self >= .afp30
    }

    /// Whether this version supports extended attributes
    var supportsExtendedAttributes: Bool {
        return self >= .afp32
    }

    /// Whether this version supports reconnect
    var supportsReconnect: Bool {
        return self >= .afp31
    }
}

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

    /// Find the best AFP version that both client and server support
    var bestSupportedVersion: AFPVersion {
        return AFPVersionNegotiator.selectVersion(serverVersions: afpVersions) ?? .afp20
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

// MARK: - Volume Info

/// Information about an AFP volume
public struct AFPVolumeInfo: Sendable {
    public var volumeID: UInt16 = 0
    public var attributes: VolumeAttributes = []
    public var signature: UInt16 = 0
    public var creationDate: Date?
    public var modificationDate: Date?
    public var backupDate: Date?

    public var totalBytes: UInt64 = 0
    public var freeBytes: UInt64 = 0
    public var blockSize: UInt32 = 512

    public var name: String = ""
    public var extendedAttributes: UInt16 = 0

    public init() {}

    public struct VolumeAttributes: OptionSet, Sendable {
        public let rawValue: UInt16

        public init(rawValue: UInt16) {
            self.rawValue = rawValue
        }

        public static let readOnly = VolumeAttributes(rawValue: 0x0001)
        public static let hasVolumePassword = VolumeAttributes(rawValue: 0x0002)
        public static let supportsFileIDs = VolumeAttributes(rawValue: 0x0004)
        public static let supportsCatSearch = VolumeAttributes(rawValue: 0x0008)
        public static let supportsBlankAccessPrivs = VolumeAttributes(rawValue: 0x0010)
        public static let supportsUnixPrivs = VolumeAttributes(rawValue: 0x0020)
        public static let supportsUTF8Names = VolumeAttributes(rawValue: 0x0040)
        public static let noNetworkUserIDs = VolumeAttributes(rawValue: 0x0080)
        public static let defaultPrivsFromParent = VolumeAttributes(rawValue: 0x0100)
        public static let noExchangeFiles = VolumeAttributes(rawValue: 0x0200)
        public static let supportsExtAttrs = VolumeAttributes(rawValue: 0x0400)
        public static let supportsACLs = VolumeAttributes(rawValue: 0x0800)
        public static let caseSensitive = VolumeAttributes(rawValue: 0x1000)
        public static let supportsTMLockSteal = VolumeAttributes(rawValue: 0x2000)
    }
}

/// Bitmap for volume parameters to request/return
public struct VolumeBitmap: OptionSet, Sendable {
    public let rawValue: UInt16

    public init(rawValue: UInt16) {
        self.rawValue = rawValue
    }

    public static let attributes = VolumeBitmap(rawValue: 0x0001)
    static let signature = VolumeBitmap(rawValue: 0x0002)
    static let creationDate = VolumeBitmap(rawValue: 0x0004)
    static let modificationDate = VolumeBitmap(rawValue: 0x0008)
    static let backupDate = VolumeBitmap(rawValue: 0x0010)
    static let volumeID = VolumeBitmap(rawValue: 0x0020)
    static let bytesFree = VolumeBitmap(rawValue: 0x0040)
    static let bytesTotal = VolumeBitmap(rawValue: 0x0080)
    static let name = VolumeBitmap(rawValue: 0x0100)
    static let extBytesFree = VolumeBitmap(rawValue: 0x0200)
    static let extBytesTotal = VolumeBitmap(rawValue: 0x0400)
    static let blockSize = VolumeBitmap(rawValue: 0x0800)

    /// Common bitmap for basic volume info
    static let basic: VolumeBitmap = [.attributes, .volumeID, .name]

    /// Full bitmap for complete volume info
    static let full: VolumeBitmap = [
        .attributes, .signature, .creationDate, .modificationDate,
        .volumeID, .extBytesFree, .extBytesTotal, .blockSize, .name,
    ]
}

// MARK: - File/Directory Info

/// Information about a file or directory
public struct AFPFileInfo: Sendable {
    public var nodeID: UInt32 = 0
    public var parentDirectoryID: UInt32 = 0
    public var isDirectory: Bool = false

    public var attributes: FileAttributes = []
    public var creationDate: Date?
    public var modificationDate: Date?
    public var backupDate: Date?
    public var accessDate: Date?

    public var dataForkLength: Int64 = 0
    public var resourceForkLength: Int64 = 0

    public var finderInfo: FinderInfo?

    public var name: String = ""

    /// Whether this is a system folder that should be hidden at the volume root.
    /// Classic Mac OS creates these with hardcoded English names (not localized)
    /// and the Finder hides them by dirID, not by invisible flag.
    /// See Inside Macintosh: Macintosh Toolbox Essentials, line 45707.
    public var isSystemFolder: Bool {
        guard isDirectory, parentDirectoryID == 2 else { return false }
        switch name {
        case "Desktop Folder", "Trash", "Temporary Items",
             "TheFindByContentFolder", "TheVolumeSettingsFolder",
             "Network Trash Folder":
            return true
        default:
            return false
        }
    }

    // Directory-specific
    public var offspringCount: UInt16 = 0

    // Unix permissions (AFP 3.0+)
    public var unixPermissions: UnixPermissions?

    public init(nodeID: UInt32 = 0, parentDirectoryID: UInt32 = 0, isDirectory: Bool = false, name: String = "") {
        self.nodeID = nodeID
        self.parentDirectoryID = parentDirectoryID
        self.isDirectory = isDirectory
        self.name = name
    }

    public struct FileAttributes: OptionSet, Sendable {
        public let rawValue: UInt16

        public init(rawValue: UInt16) {
            self.rawValue = rawValue
        }

        public static let invisible = FileAttributes(rawValue: 0x0001)
        public static let isMultiUser = FileAttributes(rawValue: 0x0002)
        public static let isSystem = FileAttributes(rawValue: 0x0004)
        public static let dAlreadyOpen = FileAttributes(rawValue: 0x0008)  // Dir: mounted
        public static let rAlreadyOpen = FileAttributes(rawValue: 0x0010)
        public static let writeInhibit = FileAttributes(rawValue: 0x0020)
        public static let backupNeeded = FileAttributes(rawValue: 0x0040)
        public static let renameInhibit = FileAttributes(rawValue: 0x0080)
        public static let deleteInhibit = FileAttributes(rawValue: 0x0100)
        public static let copyProtect = FileAttributes(rawValue: 0x0400)
        /// Bit 15: Set/Clear flag for FPSetFileParms / FPSetDirParms (1 = set bits, 0 = clear bits)
        public static let setClear = FileAttributes(rawValue: 0x8000)
    }

    public struct UnixPermissions: Sendable {
        public var uid: UInt32
        public var gid: UInt32
        public var permissions: UInt32  // Standard Unix mode bits
        public var accessRights: UInt32
    }
}

/// Bitmap for file/directory parameters
struct FileBitmap: OptionSet, Sendable {
    let rawValue: UInt16

    static let attributes = FileBitmap(rawValue: 0x0001)
    static let parentDirID = FileBitmap(rawValue: 0x0002)
    static let creationDate = FileBitmap(rawValue: 0x0004)
    static let modificationDate = FileBitmap(rawValue: 0x0008)
    static let backupDate = FileBitmap(rawValue: 0x0010)
    static let finderInfo = FileBitmap(rawValue: 0x0020)
    static let longName = FileBitmap(rawValue: 0x0040)  // MacRoman, up to 31 chars
    static let shortName = FileBitmap(rawValue: 0x0080)  // MacRoman, up to 12 chars
    static let nodeID = FileBitmap(rawValue: 0x0100)
    static let dataForkLength = FileBitmap(rawValue: 0x0200)
    static let resourceForkLength = FileBitmap(rawValue: 0x0400)
    static let extDataForkLength = FileBitmap(rawValue: 0x0800)  // 64-bit, AFP 3.0+
    static let launchLimit = FileBitmap(rawValue: 0x1000)
    static let utf8Name = FileBitmap(rawValue: 0x2000)  // UTF-8, AFP 3.0+
    static let extResourceForkLength = FileBitmap(rawValue: 0x4000)  // 64-bit, AFP 3.0+
    static let unixPrivileges = FileBitmap(rawValue: 0x8000)  // AFP 3.0+

    /// Directory-specific bits (use same bitmap)
    static let offspringCount = FileBitmap(rawValue: 0x0200)
    static let ownerID = FileBitmap(rawValue: 0x0400)
    static let groupID = FileBitmap(rawValue: 0x0800)
    static let accessRights = FileBitmap(rawValue: 0x1000)

    /// Basic file info bitmap for enumeration (AFP 3.0+, uses UTF-8 names)
    static let basicFile: FileBitmap = [
        .attributes, .parentDirID, .nodeID,
        .creationDate, .modificationDate,
        .dataForkLength, .resourceForkLength,
        .utf8Name,
    ]

    /// Basic directory info bitmap for enumeration (AFP 3.0+, uses UTF-8 names)
    static let basicDirectory: FileBitmap = [
        .attributes, .parentDirID, .nodeID,
        .creationDate, .modificationDate,
        .offspringCount,
        .utf8Name,
    ]

    /// Extended bitmap with large file support (AFP 3.0+)
    static let extendedFile: FileBitmap = [
        .attributes, .parentDirID, .nodeID,
        .creationDate, .modificationDate,
        .extDataForkLength, .extResourceForkLength,
        .utf8Name, .finderInfo,
    ]

    /// File bitmap for AFP 2.x (Classic Mac) - uses MacRoman long names
    static let classicFile: FileBitmap = [
        .attributes, .parentDirID, .nodeID,
        .creationDate, .modificationDate,
        .dataForkLength, .resourceForkLength,
        .finderInfo, .longName,
    ]

    /// Directory bitmap for AFP 2.x (Classic Mac) - uses MacRoman long names
    static let classicDirectory: FileBitmap = [
        .attributes, .parentDirID, .nodeID,
        .creationDate, .modificationDate,
        .offspringCount,
        .finderInfo, .longName,
    ]
}

// MARK: - Fork Access

/// Access mode for opening forks
public struct ForkAccessMode: OptionSet, Sendable {
    public let rawValue: UInt16

    public init(rawValue: UInt16) {
        self.rawValue = rawValue
    }

    public static let read = ForkAccessMode(rawValue: 0x0001)
    public static let write = ForkAccessMode(rawValue: 0x0002)
    public static let denyRead = ForkAccessMode(rawValue: 0x0010)
    public static let denyWrite = ForkAccessMode(rawValue: 0x0020)

    public static let readOnly: ForkAccessMode = [.read, .denyWrite]
    public static let readWrite: ForkAccessMode = [.read, .write]
}

// MARK: - Path Types

/// AFP pathname type
public enum PathnameType: UInt8, Sendable {
    case shortName = 1  // Up to 31 chars, MacRoman encoding
    case longName = 2  // Up to 255 chars, MacRoman encoding
    case utf8Name = 3  // UTF-8 encoding, AFP 3.0+
}

// MARK: - AFP Date Conversion
// Date extension moved to AFPDateConverter.swift
