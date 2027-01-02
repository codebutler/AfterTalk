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
public import ClassicMacFormats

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

    /// Whether this version supports reconnect
    var supportsReconnect: Bool {
        return self >= .afp31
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

    /// What a volume can do and whether it can be changed: the Attributes word of FPGetVolParms.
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
    /// The modification date as the server sent it, before the correction for its clock. Only good for comparing
    /// it with an earlier one of the same file. The other dates are corrected (`AFPServerClock`).
    public var serverModificationDate: Date?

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

    /// Locked, invisible and other marks of a file or folder (*Inside AppleTalk, 2nd Ed.*, pp. 13-17, 13-20).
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

    /// Owner, group and permission bits of a file or folder, from AFP 3.0 on.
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
