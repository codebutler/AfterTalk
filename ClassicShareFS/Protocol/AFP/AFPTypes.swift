// AFPTypes.swift
// ClassicShareFS
//
// Core data types and structures for the AFP protocol

import Foundation
import Utilities

// MARK: - AFP Version

/// Supported AFP protocol versions
enum AFPVersion: String, Comparable, CaseIterable, Sendable {
    case afp21 = "AFP2.1"  // Mac OS 8.1, AppleShare 3.0
    case afp22 = "AFP2.2"  // Mac OS 8.5, AppleShare 3.8
    case afp30 = "AFP3.0"  // Mac OS X 10.0
    case afp31 = "AFP3.1"  // Mac OS X 10.2
    case afp32 = "AFP3.2"  // Mac OS X 10.3
    case afp33 = "AFP3.3"  // Mac OS X 10.4
    case afp34 = "AFP3.4"  // Mac OS X 10.5+

    static func < (lhs: AFPVersion, rhs: AFPVersion) -> Bool {
        let order: [AFPVersion] = [.afp21, .afp22, .afp30, .afp31, .afp32, .afp33, .afp34]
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
struct AFPServerInfo: Sendable {
    let serverName: String
    let machineType: String
    let afpVersions: [String]
    let uamList: [String]
    let volumeIconAndMask: Data?
    let serverFlags: ServerFlags

    /// Optional fields (AFP 3.0+)
    let serverSignature: Data?
    let networkAddresses: [NetworkAddress]
    let directoryNames: [String]
    let utf8ServerName: String?

    struct ServerFlags: OptionSet, Sendable {
        let rawValue: UInt16

        static let supportsCopyFile = ServerFlags(rawValue: 0x0001)
        static let supportsChangeablePasswords = ServerFlags(rawValue: 0x0002)
        static let noSavePassword = ServerFlags(rawValue: 0x0004)
        static let supportsServerMessages = ServerFlags(rawValue: 0x0008)
        static let supportsServerSignature = ServerFlags(rawValue: 0x0010)
        static let supportsTCP = ServerFlags(rawValue: 0x0020)
        static let supportsServerNotifications = ServerFlags(rawValue: 0x0040)
        static let supportsReconnect = ServerFlags(rawValue: 0x0080)
        static let supportsOpenDirectory = ServerFlags(rawValue: 0x0100)
        static let supportsUTF8ServerName = ServerFlags(rawValue: 0x0200)
        static let supportsUUIDs = ServerFlags(rawValue: 0x0400)
        static let supportsSuperClient = ServerFlags(rawValue: 0x8000)
    }

    enum NetworkAddress: Sendable {
        case ip(String, UInt16?)  // IPv4 address with optional port
        case ipv6(String, UInt16?)  // IPv6 address with optional port
        case dns(String)  // DNS name
        case unknown(UInt8, Data)  // Unknown address type
    }

    /// Find the best AFP version that both client and server support
    var bestSupportedVersion: AFPVersion {
        // We prefer the newest version available
        let clientVersions: [AFPVersion] = [.afp34, .afp33, .afp32, .afp31, .afp30, .afp22, .afp21]
        for version in clientVersions {
            if afpVersions.contains(version.rawValue) {
                return version
            }
        }
        return .afp22  // Fallback for very old servers
    }

    init(data: Data) throws {
        var reader = DataReader(data: data)

        // Read offset table
        let machineTypeOffset = try reader.readUInt16()
        let afpVersionsOffset = try reader.readUInt16()
        let uamOffset = try reader.readUInt16()
        let volumeIconOffset = try reader.readUInt16()
        let flags = ServerFlags(rawValue: try reader.readUInt16())
        self.serverFlags = flags

        // Server name is a Pascal string immediately after flags (MacRoman for AFP 2.x)
        self.serverName = try reader.readMacRomanPascalString()

        // Optional server signature (AFP 2.1+)
        var signature: Data? = nil
        if flags.contains(.supportsServerSignature) {
            // Align to even boundary
            reader.align(to: 2)
            signature = try? reader.readData(count: 16)
        }
        self.serverSignature = signature

        // Optional network addresses (AFP 3.0+)
        var addresses: [NetworkAddress] = []
        if flags.contains(.supportsTCP) && reader.remaining >= 2 {
            reader.align(to: 2)
            if let count = try? reader.readUInt8(), count > 0 {
                for _ in 0..<count {
                    if let addr = try? Self.parseNetworkAddress(from: &reader) {
                        addresses.append(addr)
                    }
                }
            }
        }
        self.networkAddresses = addresses

        // Parse machine type string at offset (MacRoman for AFP 2.x)
        var machineType = ""
        if machineTypeOffset > 0 {
            var offsetReader = DataReader(data: data)
            try? offsetReader.seek(to: Int(machineTypeOffset))
            machineType = (try? offsetReader.readMacRomanPascalString()) ?? ""
        }
        self.machineType = machineType

        // Parse AFP version strings at offset (ASCII, but use MacRoman for safety)
        var versions: [String] = []
        if afpVersionsOffset > 0 {
            var offsetReader = DataReader(data: data)
            try? offsetReader.seek(to: Int(afpVersionsOffset))
            if let count = try? offsetReader.readUInt8() {
                for _ in 0..<count {
                    if let v = try? offsetReader.readMacRomanPascalString() {
                        versions.append(v)
                    }
                }
            }
        }
        self.afpVersions = versions

        // Parse UAM list at offset (ASCII, but use MacRoman for safety)
        var uams: [String] = []
        if uamOffset > 0 {
            var offsetReader = DataReader(data: data)
            try? offsetReader.seek(to: Int(uamOffset))
            if let count = try? offsetReader.readUInt8() {
                for _ in 0..<count {
                    if let u = try? offsetReader.readMacRomanPascalString() {
                        uams.append(u)
                    }
                }
            }
        }
        self.uamList = uams

        // Parse volume icon at offset (optional)
        var icon: Data? = nil
        if volumeIconOffset > 0 {
            var offsetReader = DataReader(data: data)
            try? offsetReader.seek(to: Int(volumeIconOffset))
            icon = try? offsetReader.readData(count: 256)  // 128 bytes icon + 128 bytes mask
        }
        self.volumeIconAndMask = icon

        // Directory names and UTF-8 server name would be at end
        self.directoryNames = []
        self.utf8ServerName = nil
    }

    private static func parseNetworkAddress(from reader: inout DataReader) throws -> NetworkAddress
    {
        let length = try reader.readUInt8()
        let tag = try reader.readUInt8()
        let addressData = try reader.readData(count: Int(length) - 2)

        switch tag {
        case 0x01:  // IPv4 with port
            guard addressData.count >= 6 else {
                throw AFPError.protocolError("Invalid IPv4 address")
            }
            let ip = "\(addressData[0]).\(addressData[1]).\(addressData[2]).\(addressData[3])"
            let port = addressData.readUInt16(at: 4)
            return .ip(ip, port)

        case 0x02:  // IPv4 without port
            guard addressData.count >= 4 else {
                throw AFPError.protocolError("Invalid IPv4 address")
            }
            let ip = "\(addressData[0]).\(addressData[1]).\(addressData[2]).\(addressData[3])"
            return .ip(ip, nil)

        case 0x03:  // DNS name
            return .dns(String(data: addressData, encoding: .utf8) ?? "")

        case 0x04:  // IPv6 with port
            // IPv6 + 2-byte port
            return .ipv6("", nil)  // Simplified

        case 0x05:  // IPv6 without port
            return .ipv6("", nil)  // Simplified

        default:
            return .unknown(tag, addressData)
        }
    }
}

// MARK: - Volume Info

/// Information about an AFP volume
public struct AFPVolumeInfo: Sendable {
    var volumeID: UInt16 = 0
    var attributes: VolumeAttributes = []
    var signature: UInt16 = 0
    var creationDate: Date?
    var modificationDate: Date?
    var backupDate: Date?

    var totalBytes: UInt64 = 0
    var freeBytes: UInt64 = 0
    var blockSize: UInt32 = 512

    var name: String = ""
    var extendedAttributes: UInt16 = 0

    struct VolumeAttributes: OptionSet, Sendable {
        let rawValue: UInt16

        static let readOnly = VolumeAttributes(rawValue: 0x0001)
        static let hasVolumePassword = VolumeAttributes(rawValue: 0x0002)
        static let supportsFileIDs = VolumeAttributes(rawValue: 0x0004)
        static let supportsCatSearch = VolumeAttributes(rawValue: 0x0008)
        static let supportsBlankAccessPrivs = VolumeAttributes(rawValue: 0x0010)
        static let supportsUnixPrivs = VolumeAttributes(rawValue: 0x0020)
        static let supportsUTF8Names = VolumeAttributes(rawValue: 0x0040)
        static let noNetworkUserIDs = VolumeAttributes(rawValue: 0x0080)
        static let defaultPrivsFromParent = VolumeAttributes(rawValue: 0x0100)
        static let noExchangeFiles = VolumeAttributes(rawValue: 0x0200)
        static let supportsExtAttrs = VolumeAttributes(rawValue: 0x0400)
        static let supportsACLs = VolumeAttributes(rawValue: 0x0800)
        static let caseSensitive = VolumeAttributes(rawValue: 0x1000)
        static let supportsTMLockSteal = VolumeAttributes(rawValue: 0x2000)
    }
}

/// Bitmap for volume parameters to request/return
struct VolumeBitmap: OptionSet, Sendable {
    let rawValue: UInt16

    static let attributes = VolumeBitmap(rawValue: 0x0001)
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
        public static let setCreator = FileAttributes(rawValue: 0x0800)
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

    /// Basic file info bitmap for enumeration
    static let basicFile: FileBitmap = [
        .attributes, .parentDirID, .nodeID,
        .creationDate, .modificationDate,
        .dataForkLength, .resourceForkLength,
        .utf8Name,
    ]

    /// Basic directory info bitmap for enumeration
    static let basicDirectory: FileBitmap = [
        .attributes, .parentDirID, .nodeID,
        .creationDate, .modificationDate,
        .offspringCount,
        .utf8Name,
    ]

    /// Extended bitmap with large file support
    static let extendedFile: FileBitmap = [
        .attributes, .parentDirID, .nodeID,
        .creationDate, .modificationDate,
        .extDataForkLength, .extResourceForkLength,
        .utf8Name, .finderInfo,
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
enum PathnameType: UInt8, Sendable {
    case shortName = 1  // Up to 31 chars, MacRoman encoding
    case longName = 2  // Up to 255 chars, MacRoman encoding
    case utf8Name = 3  // UTF-8 encoding, AFP 3.0+
}

// MARK: - AFP Date Conversion

extension Date {
    /// Create a Date from AFP time (seconds since Jan 1, 2000 00:00:00 UTC)
    init(afpTimestamp: UInt32) {
        // AFP epoch is 2000-01-01 00:00:00 UTC
        let afpEpoch = Date(timeIntervalSince1970: 946_684_800)
        self = afpEpoch.addingTimeInterval(TimeInterval(Int32(bitPattern: afpTimestamp)))
    }

    /// Convert to AFP timestamp
    var afpTimestamp: UInt32 {
        let afpEpoch: TimeInterval = 946_684_800
        let interval = self.timeIntervalSince1970 - afpEpoch
        return UInt32(bitPattern: Int32(interval))
    }
}
