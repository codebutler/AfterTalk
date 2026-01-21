// SMBTypes.swift
// SMBServer
//
// Type definitions for SMB2/3 server operations

import Foundation

/// SMB file handle representing an open file or directory
public struct SMBFileHandle: Sendable, Hashable {
    /// Unique identifier for this handle
    public let id: UInt64

    /// Whether this handle represents a directory
    public let isDirectory: Bool

    /// AFP fork reference (if this is a file)
    public let afpForkRef: UInt16?

    /// AFP directory ID (if this is a directory)
    public let afpDirectoryID: UInt32?

    /// Volume ID this handle belongs to
    public let volumeID: UInt16

    /// File path (for metadata operations)
    public let path: String

    public init(id: UInt64, isDirectory: Bool, afpForkRef: UInt16? = nil, afpDirectoryID: UInt32? = nil, volumeID: UInt16, path: String) {
        self.id = id
        self.isDirectory = isDirectory
        self.afpForkRef = afpForkRef
        self.afpDirectoryID = afpDirectoryID
        self.volumeID = volumeID
        self.path = path
    }

    public static func file(id: UInt64, forkRef: UInt16, volumeID: UInt16, path: String) -> SMBFileHandle {
        SMBFileHandle(id: id, isDirectory: false, afpForkRef: forkRef, volumeID: volumeID, path: path)
    }

    public static func directory(id: UInt64, dirID: UInt32, volumeID: UInt16, path: String) -> SMBFileHandle {
        SMBFileHandle(id: id, isDirectory: true, afpDirectoryID: dirID, volumeID: volumeID, path: path)
    }
}

/// SMB file information
public struct SMBFileInfo: Sendable {
    public let name: String
    public let isDirectory: Bool
    public let size: UInt64
    public let allocationSize: UInt64
    public let creationTime: Date
    public let lastAccessTime: Date
    public let lastWriteTime: Date
    public let changeTime: Date
    public let attributes: SMBFileAttributes
    public let fileId: UInt64

    public init(
        name: String,
        isDirectory: Bool,
        size: UInt64,
        allocationSize: UInt64? = nil,
        creationTime: Date,
        lastAccessTime: Date? = nil,
        lastWriteTime: Date,
        changeTime: Date? = nil,
        attributes: SMBFileAttributes = [],
        fileId: UInt64 = 0
    ) {
        self.name = name
        self.isDirectory = isDirectory
        self.size = size
        self.allocationSize = allocationSize ?? ((size + 4095) / 4096 * 4096)
        self.creationTime = creationTime
        self.lastAccessTime = lastAccessTime ?? lastWriteTime
        self.lastWriteTime = lastWriteTime
        self.changeTime = changeTime ?? lastWriteTime
        self.attributes = isDirectory ? attributes.union(.directory) : attributes
        self.fileId = fileId
    }
}

/// SMB file attributes
public struct SMBFileAttributes: OptionSet, Sendable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    public static let readOnly = SMBFileAttributes(rawValue: 0x0001)
    public static let hidden = SMBFileAttributes(rawValue: 0x0002)
    public static let system = SMBFileAttributes(rawValue: 0x0004)
    public static let directory = SMBFileAttributes(rawValue: 0x0010)
    public static let archive = SMBFileAttributes(rawValue: 0x0020)
    public static let normal = SMBFileAttributes(rawValue: 0x0080)
    public static let temporary = SMBFileAttributes(rawValue: 0x0100)
    public static let sparseFile = SMBFileAttributes(rawValue: 0x0200)
    public static let reparsePoint = SMBFileAttributes(rawValue: 0x0400)
    public static let compressed = SMBFileAttributes(rawValue: 0x0800)
    public static let offline = SMBFileAttributes(rawValue: 0x1000)
    public static let notContentIndexed = SMBFileAttributes(rawValue: 0x2000)
    public static let encrypted = SMBFileAttributes(rawValue: 0x4000)
}

/// SMB access mask for file/directory access
public struct SMBAccessMask: OptionSet, Sendable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    // File-specific access rights
    public static let readData = SMBAccessMask(rawValue: 0x0001)
    public static let writeData = SMBAccessMask(rawValue: 0x0002)
    public static let appendData = SMBAccessMask(rawValue: 0x0004)
    public static let readEA = SMBAccessMask(rawValue: 0x0008)
    public static let writeEA = SMBAccessMask(rawValue: 0x0010)
    public static let execute = SMBAccessMask(rawValue: 0x0020)
    public static let deleteChild = SMBAccessMask(rawValue: 0x0040)
    public static let readAttributes = SMBAccessMask(rawValue: 0x0080)
    public static let writeAttributes = SMBAccessMask(rawValue: 0x0100)

    // Standard access rights
    public static let delete = SMBAccessMask(rawValue: 0x00010000)
    public static let readControl = SMBAccessMask(rawValue: 0x00020000)
    public static let writeDAC = SMBAccessMask(rawValue: 0x00040000)
    public static let writeOwner = SMBAccessMask(rawValue: 0x00080000)
    public static let synchronize = SMBAccessMask(rawValue: 0x00100000)

    // Generic access rights
    public static let genericAll = SMBAccessMask(rawValue: 0x10000000)
    public static let genericExecute = SMBAccessMask(rawValue: 0x20000000)
    public static let genericWrite = SMBAccessMask(rawValue: 0x40000000)
    public static let genericRead = SMBAccessMask(rawValue: 0x80000000)

    // Maximum allowed
    public static let maximumAllowed = SMBAccessMask(rawValue: 0x02000000)

    /// Check if this mask includes read access
    public var hasReadAccess: Bool {
        !self.intersection([.readData, .genericRead, .genericAll, .maximumAllowed]).isEmpty
    }

    /// Check if this mask includes write access
    public var hasWriteAccess: Bool {
        !self.intersection([.writeData, .appendData, .genericWrite, .genericAll, .maximumAllowed]).isEmpty
    }
}

/// SMB create disposition
public enum SMBCreateDisposition: UInt32, Sendable {
    case supersede = 0      // If exists, overwrite. If not, create.
    case open = 1           // If exists, open. If not, fail.
    case create = 2         // If exists, fail. If not, create.
    case openIf = 3         // If exists, open. If not, create.
    case overwrite = 4      // If exists, overwrite. If not, fail.
    case overwriteIf = 5    // If exists, overwrite. If not, create.
}

/// SMB create options
public struct SMBCreateOptions: OptionSet, Sendable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    public static let directoryFile = SMBCreateOptions(rawValue: 0x0001)
    public static let writeThrough = SMBCreateOptions(rawValue: 0x0002)
    public static let sequentialOnly = SMBCreateOptions(rawValue: 0x0004)
    public static let noIntermediateBuffering = SMBCreateOptions(rawValue: 0x0008)
    public static let nonDirectoryFile = SMBCreateOptions(rawValue: 0x0040)
    public static let deleteOnClose = SMBCreateOptions(rawValue: 0x1000)
    public static let openForBackupIntent = SMBCreateOptions(rawValue: 0x4000)
}

/// SMB create action result
public enum SMBCreateAction: UInt32, Sendable {
    case superseded = 0
    case opened = 1
    case created = 2
    case overwritten = 3
}

/// Result of an SMB create operation
public struct SMBCreateResult: Sendable {
    public let handle: SMBFileHandle
    public let action: SMBCreateAction
    public let info: SMBFileInfo

    public init(handle: SMBFileHandle, action: SMBCreateAction, info: SMBFileInfo) {
        self.handle = handle
        self.action = action
        self.info = info
    }
}

/// SMB share type
public enum SMBShareType: UInt8, Sendable {
    case disk = 0x01
    case pipe = 0x02
    case print = 0x03
}

/// SMB share information
public struct SMBShareInfo: Sendable {
    public let name: String
    public let type: SMBShareType
    public let remark: String?

    public init(name: String, type: SMBShareType = .disk, remark: String? = nil) {
        self.name = name
        self.type = type
        self.remark = remark
    }
}

/// SMB file information class for queries
public enum SMBFileInfoClass: UInt8, Sendable {
    case basicInformation = 0x04
    case standardInformation = 0x05
    case internalInformation = 0x06
    case eaInformation = 0x07
    case accessInformation = 0x08
    case nameInformation = 0x09
    case positionInformation = 0x0E
    case modeInformation = 0x10
    case alignmentInformation = 0x11
    case allInformation = 0x12
    case endOfFileInformation = 0x14
    case streamInformation = 0x16
    case networkOpenInformation = 0x22
    case attributeTagInformation = 0x23
    case idInformation = 0x3B
}

/// SMB filesystem information class
public enum SMBFilesystemInfoClass: UInt8, Sendable {
    case volumeInformation = 0x01
    case sizeInformation = 0x03
    case deviceInformation = 0x04
    case attributeInformation = 0x05
    case fullSizeInformation = 0x07
    case objectIdInformation = 0x08
    case sectorSizeInformation = 0x0B
}

/// SMB directory query information class
public enum SMBDirectoryInfoClass: UInt8, Sendable {
    case directoryInformation = 0x01
    case fullDirectoryInformation = 0x02
    case bothDirectoryInformation = 0x03
    case idBothDirectoryInformation = 0x25
    case idFullDirectoryInformation = 0x26
}

/// Volume information for filesystem queries
public struct SMBVolumeInfo: Sendable {
    public let creationTime: Date
    public let volumeSerialNumber: UInt32
    public let volumeLabel: String
    public let supportsObjects: Bool

    public init(creationTime: Date = Date(), volumeSerialNumber: UInt32 = 0, volumeLabel: String = "", supportsObjects: Bool = false) {
        self.creationTime = creationTime
        self.volumeSerialNumber = volumeSerialNumber
        self.volumeLabel = volumeLabel
        self.supportsObjects = supportsObjects
    }
}

/// Filesystem size information
public struct SMBFilesystemSizeInfo: Sendable {
    public let totalAllocationUnits: UInt64
    public let availableAllocationUnits: UInt64
    public let sectorsPerAllocationUnit: UInt32
    public let bytesPerSector: UInt32

    public init(totalAllocationUnits: UInt64, availableAllocationUnits: UInt64, sectorsPerAllocationUnit: UInt32 = 8, bytesPerSector: UInt32 = 512) {
        self.totalAllocationUnits = totalAllocationUnits
        self.availableAllocationUnits = availableAllocationUnits
        self.sectorsPerAllocationUnit = sectorsPerAllocationUnit
        self.bytesPerSector = bytesPerSector
    }

    /// Total size in bytes
    public var totalBytes: UInt64 {
        totalAllocationUnits * UInt64(sectorsPerAllocationUnit) * UInt64(bytesPerSector)
    }

    /// Available size in bytes
    public var availableBytes: UInt64 {
        availableAllocationUnits * UInt64(sectorsPerAllocationUnit) * UInt64(bytesPerSector)
    }
}

/// Filesystem attribute information
public struct SMBFilesystemAttributeInfo: Sendable {
    public let attributes: UInt32
    public let maximumComponentNameLength: UInt32
    public let filesystemName: String

    public init(attributes: UInt32 = 0x03, maximumComponentNameLength: UInt32 = 255, filesystemName: String = "NTFS") {
        self.attributes = attributes
        self.maximumComponentNameLength = maximumComponentNameLength
        self.filesystemName = filesystemName
    }

    /// Standard attributes: case-sensitive, case-preserved names
    public static let standard = SMBFilesystemAttributeInfo(
        attributes: 0x03,  // FILE_CASE_SENSITIVE_SEARCH | FILE_CASE_PRESERVED_NAMES
        maximumComponentNameLength: 255,
        filesystemName: "ClassicShare"
    )
}
