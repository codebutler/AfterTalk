// NFSTypes.swift
// NFSServer
//
// NFSv3 data types (RFC 1813)

import Foundation

// MARK: - NFS3 File Handle

/// NFSv3 file handle (opaque, max 64 bytes)
/// Our format: [volumeID: 2] [nodeID: 4] [generation: 2] [reserved: 8]
public struct NFS3FileHandle: Hashable, Sendable {
    public let data: Data

    public init(data: Data) {
        self.data = data
    }

    /// Create a file handle from volume ID and node ID
    public init(volumeID: UInt16, nodeID: UInt32, generation: UInt16 = 0) {
        var buffer = Data(count: 16)
        buffer[0] = UInt8(volumeID >> 8)
        buffer[1] = UInt8(volumeID & 0xFF)
        buffer[2] = UInt8(nodeID >> 24)
        buffer[3] = UInt8((nodeID >> 16) & 0xFF)
        buffer[4] = UInt8((nodeID >> 8) & 0xFF)
        buffer[5] = UInt8(nodeID & 0xFF)
        buffer[6] = UInt8(generation >> 8)
        buffer[7] = UInt8(generation & 0xFF)
        // bytes 8-15 reserved
        self.data = buffer
    }

    /// Extract volume ID from handle
    public var volumeID: UInt16 {
        guard data.count >= 2 else { return 0 }
        return UInt16(data[0]) << 8 | UInt16(data[1])
    }

    /// Extract node ID from handle
    public var nodeID: UInt32 {
        guard data.count >= 6 else { return 0 }
        return UInt32(data[2]) << 24 | UInt32(data[3]) << 16 | UInt32(data[4]) << 8 | UInt32(data[5])
    }

    /// Extract generation from handle
    public var generation: UInt16 {
        guard data.count >= 8 else { return 0 }
        return UInt16(data[6]) << 8 | UInt16(data[7])
    }

    /// Parse from XDR
    public init(reader: inout XDRReader) throws {
        self.data = try reader.readOpaque()
    }

    /// Write to XDR
    public func write(to writer: inout XDRWriter) {
        writer.writeOpaque(data)
    }
}

// MARK: - NFS3 Time

/// NFSv3 time (seconds + nanoseconds)
public struct NFS3Time: Sendable {
    public let seconds: UInt32
    public let nseconds: UInt32

    public init(seconds: UInt32 = 0, nseconds: UInt32 = 0) {
        self.seconds = seconds
        self.nseconds = nseconds
    }

    public init(date: Date) {
        let interval = date.timeIntervalSince1970
        self.seconds = UInt32(max(0, interval))
        self.nseconds = UInt32((interval - Double(seconds)) * 1_000_000_000)
    }

    public init(reader: inout XDRReader) throws {
        self.seconds = try reader.readUInt32()
        self.nseconds = try reader.readUInt32()
    }

    public func write(to writer: inout XDRWriter) {
        writer.writeUInt32(seconds)
        writer.writeUInt32(nseconds)
    }

    public var date: Date {
        return Date(timeIntervalSince1970: TimeInterval(seconds) + TimeInterval(nseconds) / 1_000_000_000)
    }

    public static let zero = NFS3Time(seconds: 0, nseconds: 0)
}

// MARK: - NFS3 File Attributes (fattr3)

/// NFSv3 file attributes
public struct NFS3FileAttr: Sendable {
    public var type: NFS3FileType
    public var mode: UInt32           // Unix permissions
    public var nlink: UInt32          // Number of hard links
    public var uid: UInt32            // Owner UID
    public var gid: UInt32            // Owner GID
    public var size: UInt64           // File size in bytes
    public var used: UInt64           // Disk space used
    public var rdev: (UInt32, UInt32) // Device (major, minor)
    public var fsid: UInt64           // Filesystem ID
    public var fileid: UInt64         // File ID (inode number)
    public var atime: NFS3Time        // Last access time
    public var mtime: NFS3Time        // Last modification time
    public var ctime: NFS3Time        // Last status change time

    public init(
        type: NFS3FileType = .regular,
        mode: UInt32 = 0o644,
        nlink: UInt32 = 1,
        uid: UInt32 = 0,
        gid: UInt32 = 0,
        size: UInt64 = 0,
        used: UInt64 = 0,
        rdev: (UInt32, UInt32) = (0, 0),
        fsid: UInt64 = 0,
        fileid: UInt64 = 0,
        atime: NFS3Time = .zero,
        mtime: NFS3Time = .zero,
        ctime: NFS3Time = .zero
    ) {
        self.type = type
        self.mode = mode
        self.nlink = nlink
        self.uid = uid
        self.gid = gid
        self.size = size
        self.used = used
        self.rdev = rdev
        self.fsid = fsid
        self.fileid = fileid
        self.atime = atime
        self.mtime = mtime
        self.ctime = ctime
    }

    public func write(to writer: inout XDRWriter) {
        writer.writeUInt32(type.rawValue)
        writer.writeUInt32(mode)
        writer.writeUInt32(nlink)
        writer.writeUInt32(uid)
        writer.writeUInt32(gid)
        writer.writeUInt64(size)
        writer.writeUInt64(used)
        writer.writeUInt32(rdev.0)  // specdata1
        writer.writeUInt32(rdev.1)  // specdata2
        writer.writeUInt64(fsid)
        writer.writeUInt64(fileid)
        atime.write(to: &writer)
        mtime.write(to: &writer)
        ctime.write(to: &writer)
    }

    /// Write as optional post-op attributes (success case)
    public func writeAsPostOp(to writer: inout XDRWriter) {
        writer.writeUInt32(1)  // attributes follow
        write(to: &writer)
    }

    /// Write empty post-op attributes (no attributes)
    public static func writeEmptyPostOp(to writer: inout XDRWriter) {
        writer.writeUInt32(0)  // no attributes
    }
}

// MARK: - NFS3 Set Attributes (sattr3)

/// How to set a time attribute
public enum NFS3SetTime: Sendable {
    case dontChange
    case setToServerTime
    case setToClientTime(NFS3Time)
}

/// NFSv3 set attributes (for SETATTR, CREATE, etc.)
public struct NFS3SetAttr: Sendable {
    public var mode: UInt32?
    public var uid: UInt32?
    public var gid: UInt32?
    public var size: UInt64?
    public var atime: NFS3SetTime
    public var mtime: NFS3SetTime

    public init(
        mode: UInt32? = nil,
        uid: UInt32? = nil,
        gid: UInt32? = nil,
        size: UInt64? = nil,
        atime: NFS3SetTime = .dontChange,
        mtime: NFS3SetTime = .dontChange
    ) {
        self.mode = mode
        self.uid = uid
        self.gid = gid
        self.size = size
        self.atime = atime
        self.mtime = mtime
    }

    public init(reader: inout XDRReader) throws {
        // Each field has a boolean "set" indicator
        if try reader.readBool() {
            self.mode = try reader.readUInt32()
        } else {
            self.mode = nil
        }

        if try reader.readBool() {
            self.uid = try reader.readUInt32()
        } else {
            self.uid = nil
        }

        if try reader.readBool() {
            self.gid = try reader.readUInt32()
        } else {
            self.gid = nil
        }

        if try reader.readBool() {
            self.size = try reader.readUInt64()
        } else {
            self.size = nil
        }

        // atime: 0=don't change, 1=set to server time, 2=set to client time
        let atimeHow = try reader.readUInt32()
        switch atimeHow {
        case 0:
            self.atime = .dontChange
        case 1:
            self.atime = .setToServerTime
        case 2:
            self.atime = .setToClientTime(try NFS3Time(reader: &reader))
        default:
            self.atime = .dontChange
        }

        let mtimeHow = try reader.readUInt32()
        switch mtimeHow {
        case 0:
            self.mtime = .dontChange
        case 1:
            self.mtime = .setToServerTime
        case 2:
            self.mtime = .setToClientTime(try NFS3Time(reader: &reader))
        default:
            self.mtime = .dontChange
        }
    }
}

// MARK: - NFS3 WCC (Weak Cache Consistency)

/// Pre-operation attributes for WCC
public struct NFS3PreOpAttr: Sendable {
    public let size: UInt64
    public let mtime: NFS3Time
    public let ctime: NFS3Time

    public init(size: UInt64 = 0, mtime: NFS3Time = .zero, ctime: NFS3Time = .zero) {
        self.size = size
        self.mtime = mtime
        self.ctime = ctime
    }

    public init(from attr: NFS3FileAttr) {
        self.size = attr.size
        self.mtime = attr.mtime
        self.ctime = attr.ctime
    }

    public func write(to writer: inout XDRWriter) {
        writer.writeUInt64(size)
        mtime.write(to: &writer)
        ctime.write(to: &writer)
    }
}

/// Weak cache consistency data
public struct NFS3WccData: Sendable {
    public let before: NFS3PreOpAttr?
    public let after: NFS3FileAttr?

    public init(before: NFS3PreOpAttr? = nil, after: NFS3FileAttr? = nil) {
        self.before = before
        self.after = after
    }

    public func write(to writer: inout XDRWriter) {
        // Pre-op attributes (optional)
        if let before = before {
            writer.writeUInt32(1)  // attributes present
            before.write(to: &writer)
        } else {
            writer.writeUInt32(0)
        }

        // Post-op attributes (optional)
        if let after = after {
            after.writeAsPostOp(to: &writer)
        } else {
            NFS3FileAttr.writeEmptyPostOp(to: &writer)
        }
    }

    public static let empty = NFS3WccData()
}

// MARK: - NFS3 Directory Entry

/// Entry in READDIR response
public struct NFS3DirEntry: Sendable {
    public let fileID: UInt64
    public let name: String
    public let cookie: UInt64

    public init(fileID: UInt64, name: String, cookie: UInt64) {
        self.fileID = fileID
        self.name = name
        self.cookie = cookie
    }
}

/// Entry in READDIRPLUS response (includes attributes)
public struct NFS3DirEntryPlus: Sendable {
    public let fileID: UInt64
    public let name: String
    public let cookie: UInt64
    public let attributes: NFS3FileAttr?
    public let fileHandle: NFS3FileHandle?

    public init(fileID: UInt64, name: String, cookie: UInt64, attributes: NFS3FileAttr? = nil, fileHandle: NFS3FileHandle? = nil) {
        self.fileID = fileID
        self.name = name
        self.cookie = cookie
        self.attributes = attributes
        self.fileHandle = fileHandle
    }
}

// MARK: - NFS3 Filesystem Info

/// Filesystem statistics (FSSTAT response)
public struct NFS3FSStats: Sendable {
    public var totalBytes: UInt64
    public var freeBytes: UInt64
    public var availableBytes: UInt64
    public var totalFiles: UInt64
    public var freeFiles: UInt64
    public var availableFiles: UInt64
    public var invarsec: UInt32  // Time in seconds file system won't change

    public init(
        totalBytes: UInt64 = 0,
        freeBytes: UInt64 = 0,
        availableBytes: UInt64 = 0,
        totalFiles: UInt64 = 0,
        freeFiles: UInt64 = 0,
        availableFiles: UInt64 = 0,
        invarsec: UInt32 = 0
    ) {
        self.totalBytes = totalBytes
        self.freeBytes = freeBytes
        self.availableBytes = availableBytes
        self.totalFiles = totalFiles
        self.freeFiles = freeFiles
        self.availableFiles = availableFiles
        self.invarsec = invarsec
    }
}

/// Filesystem info (FSINFO response)
public struct NFS3FSInfo: Sendable {
    public var rtmax: UInt32       // Maximum read transfer size
    public var rtpref: UInt32      // Preferred read transfer size
    public var rtmult: UInt32      // Suggested read transfer size multiple
    public var wtmax: UInt32       // Maximum write transfer size
    public var wtpref: UInt32      // Preferred write transfer size
    public var wtmult: UInt32      // Suggested write transfer size multiple
    public var dtpref: UInt32      // Preferred READDIR size
    public var maxfilesize: UInt64 // Maximum file size
    public var timeDelta: NFS3Time // Server time granularity
    public var properties: UInt32  // FSF flags

    public init(
        rtmax: UInt32 = NFS3Limits.defaultRWSize,
        rtpref: UInt32 = NFS3Limits.defaultRWSize,
        rtmult: UInt32 = 4096,
        wtmax: UInt32 = NFS3Limits.defaultRWSize,
        wtpref: UInt32 = NFS3Limits.defaultRWSize,
        wtmult: UInt32 = 4096,
        dtpref: UInt32 = 8192,
        maxfilesize: UInt64 = UInt64.max,
        timeDelta: NFS3Time = NFS3Time(seconds: 1, nseconds: 0),
        properties: UInt32 = 0x0007  // FSF_LINK | FSF_SYMLINK | FSF_HOMOGENEOUS
    ) {
        self.rtmax = rtmax
        self.rtpref = rtpref
        self.rtmult = rtmult
        self.wtmax = wtmax
        self.wtpref = wtpref
        self.wtmult = wtmult
        self.dtpref = dtpref
        self.maxfilesize = maxfilesize
        self.timeDelta = timeDelta
        self.properties = properties
    }

    public static let fsfLink: UInt32 = 0x0001
    public static let fsfSymlink: UInt32 = 0x0002
    public static let fsfHomogeneous: UInt32 = 0x0008
    public static let fsfCanSetTime: UInt32 = 0x0010
}

/// Path configuration (PATHCONF response)
public struct NFS3PathConf: Sendable {
    public var linkMax: UInt32        // Maximum number of hard links
    public var nameMax: UInt32        // Maximum file name length
    public var noTrunc: Bool          // Server rejects names longer than nameMax
    public var chownRestricted: Bool  // Only root can chown
    public var caseInsensitive: Bool  // File names are case-insensitive
    public var casePreserving: Bool   // File names preserve case

    public init(
        linkMax: UInt32 = 32767,
        nameMax: UInt32 = 255,
        noTrunc: Bool = true,
        chownRestricted: Bool = true,
        caseInsensitive: Bool = true,
        casePreserving: Bool = true
    ) {
        self.linkMax = linkMax
        self.nameMax = nameMax
        self.noTrunc = noTrunc
        self.chownRestricted = chownRestricted
        self.caseInsensitive = caseInsensitive
        self.casePreserving = casePreserving
    }
}
