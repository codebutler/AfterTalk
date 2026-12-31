// FuseProtocol.swift
// AFPFuse
//
// Pure-Swift Linux FUSE kernel ABI (protocol 7.31, include/uapi/linux/fuse.h)
// wire-format definitions, canonical Linux errno values, and bounds-checked
// little-endian binary codecs. Zero C/libfuse3 dependencies; runs on Linux & macOS.

public import Foundation

// MARK: - Protocol Constants

/// Protocol version, limits and flag bits of the FUSE kernel interface (`include/uapi/linux/fuse.h`,
/// version 7.31).
public enum FuseProtocolConstants {
    public static let kernelVersion: UInt32 = 7
    public static let kernelMinorVersion: UInt32 = 31
    public static let rootNodeID: UInt64 = 1
    public static let defaultMaxWrite: UInt32 = 65_536
    public static let defaultMaxReadahead: UInt32 = 131_072
    public static let minReadBufferSize: Int = 131_072 + 4096

    // FUSE INIT flags (uapi/linux/fuse.h)
    public static let initAsyncRead: UInt32        = 1 << 0
    public static let initAtomicOTrunc: UInt32     = 1 << 3
    public static let initBigWrites: UInt32        = 1 << 5
    public static let initDoReaddirplus: UInt32    = 1 << 13
    public static let initReaddirplusAuto: UInt32  = 1 << 14

    // FUSE SETATTR valid mask bits
    public static let fattrMode: UInt32      = 1 << 0
    public static let fattrUID: UInt32       = 1 << 1
    public static let fattrGID: UInt32       = 1 << 2
    public static let fattrSize: UInt32      = 1 << 3
    public static let fattrAtime: UInt32     = 1 << 4
    public static let fattrMtime: UInt32     = 1 << 5
    public static let fattrFH: UInt32        = 1 << 6
    public static let fattrAtimeNow: UInt32  = 1 << 7
    public static let fattrMtimeNow: UInt32  = 1 << 8

    // FUSE OPEN flags
    public static let fopenKeepCache: UInt32 = 1 << 1

    // POSIX file type mode bits (identical across Linux & Darwin)
    public static let sIfDir: UInt32 = 0o040000
    public static let sIfReg: UInt32 = 0o100000

    // Linux dirent d_type values
    public static let dtDir: UInt32 = 4
    public static let dtReg: UInt32 = 8

    // Linux open(2) access mode flags (identical across Linux x86_64/arm64)
    public static let oAccMode: UInt32 = 0o3
    public static let oRdOnly: UInt32  = 0
    public static let oWrOnly: UInt32  = 1
    public static let oRdWr: UInt32    = 2
    public static let oTrunc: UInt32   = 0o1000

    // Linux renameat2 flags
    public static let renameNoReplace: UInt32 = 1 << 0
    public static let renameExchange: UInt32  = 1 << 1

    // Linux setxattr flags
    public static let xattrCreate: UInt32  = 0x1
    public static let xattrReplace: UInt32 = 0x2

    // Linux access(2) mask
    public static let wOK: UInt32 = 2
}

// MARK: - Canonical Linux Errno Values

/// Canonical Linux kernel errno numbers (asm-generic/errno-base.h & errno.h).
/// Using explicit constants guarantees FUSE replies carry Linux errno values
/// even when wire-protocol unit tests execute on macOS.
public enum FuseErrno: Int32, Sendable, Equatable {
    case eperm       = 1
    case enoent      = 2
    case eio         = 5
    case ebadf       = 9
    case eagain      = 11
    case enomem      = 12
    case eacces      = 13
    case ebusy       = 16
    case eexist      = 17
    case exdev       = 18
    case enotdir     = 20
    case eisdir      = 21
    case einval      = 22
    case efbig       = 27
    case enospc      = 28
    case erofs       = 30
    case erange      = 34
    case enametoolong = 36
    case enosys      = 38
    case enotempty   = 39
    case enodata     = 61
    case eilseq      = 84
    case eopnotsupp  = 95
    case estale      = 116
}

// MARK: - FUSE Opcodes

/// Operation the kernel asks for (`enum fuse_opcode`, `linux/fuse.h`).
public enum FuseOpcode: UInt32, Sendable, Equatable {
    case lookup      = 1
    case forget      = 2
    case getattr     = 3
    case setattr     = 4
    case readlink    = 5
    case symlink     = 6
    case mknod       = 8
    case mkdir       = 9
    case unlink      = 10
    case rmdir       = 11
    case rename      = 12
    case link        = 13
    case open        = 14
    case read        = 15
    case write       = 16
    case statfs      = 17
    case release     = 18
    case fsync       = 20
    case setxattr    = 21
    case getxattr    = 22
    case listxattr   = 23
    case removexattr = 24
    case flush       = 25
    case `init`      = 26
    case opendir     = 27
    case readdir     = 28
    case releasedir  = 29
    case fsyncdir    = 30
    case access      = 34
    case create      = 35
    case destroy     = 38
    case batchForget = 42
    case readdirplus = 44
    case rename2     = 45
}

// MARK: - Wire Headers & Structures

/// Header of every request from the kernel (`struct fuse_in_header`, `linux/fuse.h`).
public struct FuseInHeader: Sendable, Equatable {
    public static let size = 40

    public let len: UInt32
    public let opcode: UInt32
    public let unique: UInt64
    public let nodeid: UInt64
    public let uid: UInt32
    public let gid: UInt32
    public let pid: UInt32

    public init(len: UInt32, opcode: UInt32, unique: UInt64, nodeid: UInt64, uid: UInt32 = 0, gid: UInt32 = 0, pid: UInt32 = 0) {
        self.len = len
        self.opcode = opcode
        self.unique = unique
        self.nodeid = nodeid
        self.uid = uid
        self.gid = gid
        self.pid = pid
    }

    public static func decode(from data: Data) -> FuseInHeader? {
        guard data.count >= size else { return nil }
        let len = data.readLE32(at: 0)
        guard Int(len) >= size, Int(len) <= data.count else { return nil }
        return FuseInHeader(
            len: len,
            opcode: data.readLE32(at: 4),
            unique: data.readLE64(at: 8),
            nodeid: data.readLE64(at: 16),
            uid: data.readLE32(at: 24),
            gid: data.readLE32(at: 28),
            pid: data.readLE32(at: 32)
        )
    }

    public func encode(payload: Data = Data()) -> Data {
        var out = Data(capacity: Self.size + payload.count)
        out.appendLE32(UInt32(Self.size + payload.count))
        out.appendLE32(opcode)
        out.appendLE64(unique)
        out.appendLE64(nodeid)
        out.appendLE32(uid)
        out.appendLE32(gid)
        out.appendLE32(pid)
        out.appendLE32(0) // total_extlen + padding
        out.append(payload)
        return out
    }
}

/// Header of every reply to the kernel (`struct fuse_out_header`, `linux/fuse.h`).
public struct FuseOutHeader: Sendable, Equatable {
    public static let size = 16

    public let len: UInt32
    public let error: Int32
    public let unique: UInt64

    public static func encodeSuccess(unique: UInt64, payload: Data = Data()) -> Data {
        var out = Data(capacity: Self.size + payload.count)
        out.appendLE32(UInt32(Self.size + payload.count))
        out.appendLE32(0)
        out.appendLE64(unique)
        out.append(payload)
        return out
    }

    public static func encodeError(unique: UInt64, errno: FuseErrno) -> Data {
        var out = Data(capacity: Self.size)
        out.appendLE32(UInt32(Self.size))
        out.appendLE32(UInt32(bitPattern: -errno.rawValue))
        out.appendLE64(unique)
        return out
    }

    public static func encodeRawError(unique: UInt64, posixErrno: Int32) -> Data {
        let code = posixErrno > 0 ? -posixErrno : posixErrno
        var out = Data(capacity: Self.size)
        out.appendLE32(UInt32(Self.size))
        out.appendLE32(UInt32(bitPattern: code))
        out.appendLE64(unique)
        return out
    }

    public static func decode(from data: Data) -> FuseOutHeader? {
        guard data.count >= size else { return nil }
        return FuseOutHeader(
            len: data.readLE32(at: 0),
            error: Int32(bitPattern: data.readLE32(at: 4)),
            unique: data.readLE64(at: 8)
        )
    }
}

/// Versions and features the kernel offers (`struct fuse_init_in`, `linux/fuse.h`).
public struct FuseInitIn: Sendable, Equatable {
    public static let minSize = 16
    public let major: UInt32
    public let minor: UInt32
    public let maxReadahead: UInt32
    public let flags: UInt32

    public static func decode(from payload: Data) -> FuseInitIn? {
        guard payload.count >= minSize else { return nil }
        return FuseInitIn(
            major: payload.readLE32(at: 0),
            minor: payload.readLE32(at: 4),
            maxReadahead: payload.readLE32(at: 8),
            flags: payload.readLE32(at: 12)
        )
    }
}

/// Versions, features and limits we accept (`struct fuse_init_out`, `linux/fuse.h`).
public struct FuseInitOut: Sendable, Equatable {
    public static let size = 64

    public var major: UInt32 = FuseProtocolConstants.kernelVersion
    public var minor: UInt32 = FuseProtocolConstants.kernelMinorVersion
    public var maxReadahead: UInt32 = FuseProtocolConstants.defaultMaxReadahead
    public var flags: UInt32 = 0
    public var maxBackground: UInt16 = 12
    public var congestionThreshold: UInt16 = 9
    public var maxWrite: UInt32 = FuseProtocolConstants.defaultMaxWrite
    public var timeGran: UInt32 = 1_000_000_000
    public var maxPages: UInt16 = 32

    public init() {}

    public func encode() -> Data {
        var out = Data(capacity: Self.size)
        out.appendLE32(major)
        out.appendLE32(minor)
        out.appendLE32(maxReadahead)
        out.appendLE32(flags)
        out.appendLE16(maxBackground)
        out.appendLE16(congestionThreshold)
        out.appendLE32(maxWrite)
        out.appendLE32(timeGran)
        out.appendLE16(maxPages)
        out.appendLE16(0) // map_alignment
        out.appendLE32(0) // flags2
        for _ in 0..<7 { out.appendLE32(0) } // unused[7]
        return out
    }
}

/// Attributes of a file (`struct fuse_attr`, `linux/fuse.h`).
public struct FuseAttr: Sendable, Equatable {
    public static let size = 88

    public var ino: UInt64
    public var size: UInt64
    public var blocks: UInt64
    public var atime: UInt64
    public var mtime: UInt64
    public var ctime: UInt64
    public var atimeNsec: UInt32 = 0
    public var mtimeNsec: UInt32 = 0
    public var ctimeNsec: UInt32 = 0
    public var mode: UInt32
    public var nlink: UInt32
    public var uid: UInt32
    public var gid: UInt32
    public var rdev: UInt32 = 0
    public var blksize: UInt32 = 4096
    public var flags: UInt32 = 0

    public init(
        ino: UInt64,
        size: UInt64,
        blocks: UInt64,
        atime: UInt64,
        mtime: UInt64,
        ctime: UInt64,
        mode: UInt32,
        nlink: UInt32,
        uid: UInt32,
        gid: UInt32,
        blksize: UInt32 = 4096
    ) {
        self.ino = ino
        self.size = size
        self.blocks = blocks
        self.atime = atime
        self.mtime = mtime
        self.ctime = ctime
        self.mode = mode
        self.nlink = nlink
        self.uid = uid
        self.gid = gid
        self.blksize = blksize
    }

    public func encode() -> Data {
        var out = Data(capacity: Self.size)
        out.appendLE64(ino)
        out.appendLE64(size)
        out.appendLE64(blocks)
        out.appendLE64(atime)
        out.appendLE64(mtime)
        out.appendLE64(ctime)
        out.appendLE32(atimeNsec)
        out.appendLE32(mtimeNsec)
        out.appendLE32(ctimeNsec)
        out.appendLE32(mode)
        out.appendLE32(nlink)
        out.appendLE32(uid)
        out.appendLE32(gid)
        out.appendLE32(rdev)
        out.appendLE32(blksize)
        out.appendLE32(flags)
        return out
    }

    public static func decode(from data: Data, at offset: Int = 0) -> FuseAttr? {
        guard data.count >= offset + Self.size else { return nil }
        return FuseAttr(
            ino: data.readLE64(at: offset),
            size: data.readLE64(at: offset + 8),
            blocks: data.readLE64(at: offset + 16),
            atime: data.readLE64(at: offset + 24),
            mtime: data.readLE64(at: offset + 32),
            ctime: data.readLE64(at: offset + 40),
            mode: data.readLE32(at: offset + 60),
            nlink: data.readLE32(at: offset + 64),
            uid: data.readLE32(at: offset + 68),
            gid: data.readLE32(at: offset + 72),
            blksize: data.readLE32(at: offset + 80)
        )
    }
}

/// Attributes and how long the kernel may keep them (`struct fuse_attr_out`, `linux/fuse.h`).
public struct FuseAttrOut: Sendable, Equatable {
    public static let size = 104

    public let attrValid: UInt64
    public let attrValidNsec: UInt32
    public let attr: FuseAttr

    public init(attrValid: UInt64 = 1, attrValidNsec: UInt32 = 0, attr: FuseAttr) {
        self.attrValid = attrValid
        self.attrValidNsec = attrValidNsec
        self.attr = attr
    }

    public func encode() -> Data {
        var out = Data(capacity: Self.size)
        out.appendLE64(attrValid)
        out.appendLE32(attrValidNsec)
        out.appendLE32(0) // dummy
        out.append(attr.encode())
        return out
    }
}

/// Result of a name lookup: node and attributes (`struct fuse_entry_out`, `linux/fuse.h`).
public struct FuseEntryOut: Sendable, Equatable {
    public static let size = 128

    public let nodeid: UInt64
    public let generation: UInt64
    public let entryValid: UInt64
    public let attrValid: UInt64
    public let entryValidNsec: UInt32
    public let attrValidNsec: UInt32
    public let attr: FuseAttr

    public init(
        nodeid: UInt64,
        generation: UInt64 = 1,
        entryValid: UInt64 = 1,
        attrValid: UInt64 = 1,
        entryValidNsec: UInt32 = 0,
        attrValidNsec: UInt32 = 0,
        attr: FuseAttr
    ) {
        self.nodeid = nodeid
        self.generation = generation
        self.entryValid = entryValid
        self.attrValid = attrValid
        self.entryValidNsec = entryValidNsec
        self.attrValidNsec = attrValidNsec
        self.attr = attr
    }

    public func encode() -> Data {
        var out = Data(capacity: Self.size)
        out.appendLE64(nodeid)
        out.appendLE64(generation)
        out.appendLE64(entryValid)
        out.appendLE64(attrValid)
        out.appendLE32(entryValidNsec)
        out.appendLE32(attrValidNsec)
        out.append(attr.encode())
        return out
    }
}

/// Flags of an open request (`struct fuse_open_in`, `linux/fuse.h`).
public struct FuseOpenIn: Sendable, Equatable {
    public static let size = 8
    public let flags: UInt32
    public let openFlags: UInt32

    public static func decode(from payload: Data) -> FuseOpenIn? {
        guard payload.count >= size else { return nil }
        return FuseOpenIn(flags: payload.readLE32(at: 0), openFlags: payload.readLE32(at: 4))
    }
}

/// Handle of the opened file (`struct fuse_open_out`, `linux/fuse.h`).
public struct FuseOpenOut: Sendable, Equatable {
    public static let size = 16
    public let fh: UInt64
    public let openFlags: UInt32

    public init(fh: UInt64, openFlags: UInt32 = 0) {
        self.fh = fh
        self.openFlags = openFlags
    }

    public func encode() -> Data {
        var out = Data(capacity: Self.size)
        out.appendLE64(fh)
        out.appendLE32(openFlags)
        out.appendLE32(0) // backing_id / padding
        return out
    }
}

/// Request to create and open a file (`struct fuse_create_in`, `linux/fuse.h`), then the name.
public struct FuseCreateIn: Sendable, Equatable {
    public static let headerSize = 16
    public let flags: UInt32
    public let mode: UInt32
    public let umask: UInt32
    public let openFlags: UInt32
    public let name: String

    public static func decode(from payload: Data) -> FuseCreateIn? {
        guard payload.count > headerSize else { return nil }
        guard let name = payload.readCString(at: headerSize) else { return nil }
        return FuseCreateIn(
            flags: payload.readLE32(at: 0),
            mode: payload.readLE32(at: 4),
            umask: payload.readLE32(at: 8),
            openFlags: payload.readLE32(at: 12),
            name: name
        )
    }
}

/// Request to create a folder (`struct fuse_mkdir_in`, `linux/fuse.h`), then the name.
public struct FuseMkdirIn: Sendable, Equatable {
    public static let headerSize = 8
    public let mode: UInt32
    public let umask: UInt32
    public let name: String

    public static func decode(from payload: Data) -> FuseMkdirIn? {
        guard payload.count > headerSize else { return nil }
        guard let name = payload.readCString(at: headerSize) else { return nil }
        return FuseMkdirIn(mode: payload.readLE32(at: 0), umask: payload.readLE32(at: 4), name: name)
    }
}

/// Request to read from a file (`struct fuse_read_in`, `linux/fuse.h`).
public struct FuseReadIn: Sendable, Equatable {
    public static let size = 40
    public let fh: UInt64
    public let offset: UInt64
    public let size: UInt32
    public let readFlags: UInt32
    public let lockOwner: UInt64
    public let flags: UInt32

    public static func decode(from payload: Data) -> FuseReadIn? {
        guard payload.count >= Self.size else { return nil }
        return FuseReadIn(
            fh: payload.readLE64(at: 0),
            offset: payload.readLE64(at: 8),
            size: payload.readLE32(at: 16),
            readFlags: payload.readLE32(at: 20),
            lockOwner: payload.readLE64(at: 24),
            flags: payload.readLE32(at: 32)
        )
    }
}

/// Request to write to a file (`struct fuse_write_in`, `linux/fuse.h`), then the data.
public struct FuseWriteIn: Sendable, Equatable {
    public static let headerSize = 40
    public let fh: UInt64
    public let offset: UInt64
    public let size: UInt32
    public let writeFlags: UInt32
    public let lockOwner: UInt64
    public let flags: UInt32
    public let data: Data

    public static func decode(from payload: Data) -> FuseWriteIn? {
        guard payload.count >= headerSize else { return nil }
        let size = payload.readLE32(at: 16)
        guard payload.count >= headerSize + Int(size) else { return nil }
        let start = payload.startIndex + headerSize
        let body = Data(payload[start..<(start + Int(size))])
        return FuseWriteIn(
            fh: payload.readLE64(at: 0),
            offset: payload.readLE64(at: 8),
            size: size,
            writeFlags: payload.readLE32(at: 20),
            lockOwner: payload.readLE64(at: 24),
            flags: payload.readLE32(at: 32),
            data: body
        )
    }
}

/// Number of bytes written (`struct fuse_write_out`, `linux/fuse.h`).
public struct FuseWriteOut: Sendable, Equatable {
    public static let size = 8
    public let size: UInt32

    public init(size: UInt32) { self.size = size }

    public func encode() -> Data {
        var out = Data(capacity: Self.size)
        out.appendLE32(size)
        out.appendLE32(0)
        return out
    }
}

/// Request to close a file (`struct fuse_release_in`, `linux/fuse.h`).
public struct FuseReleaseIn: Sendable, Equatable {
    public static let size = 24
    public let fh: UInt64
    public let flags: UInt32
    public let releaseFlags: UInt32

    public static func decode(from payload: Data) -> FuseReleaseIn? {
        guard payload.count >= size else { return nil }
        return FuseReleaseIn(
            fh: payload.readLE64(at: 0),
            flags: payload.readLE32(at: 8),
            releaseFlags: payload.readLE32(at: 12)
        )
    }
}

/// Request sent when a program closes its descriptor (`struct fuse_flush_in`, `linux/fuse.h`).
public struct FuseFlushIn: Sendable, Equatable {
    public static let size = 24
    public let fh: UInt64

    public static func decode(from payload: Data) -> FuseFlushIn? {
        guard payload.count >= size else { return nil }
        return FuseFlushIn(fh: payload.readLE64(at: 0))
    }
}

/// `struct fuse_fsync_in` (`include/uapi/linux/fuse.h`): `fh`, `fsync_flags`, `padding`. Shorter
/// than `struct fuse_flush_in`, which also has a lock owner.
public struct FuseFsyncIn: Sendable, Equatable {
    public static let size = 16
    public let fh: UInt64

    public static func decode(from payload: Data) -> FuseFsyncIn? {
        guard payload.count >= size else { return nil }
        return FuseFsyncIn(fh: payload.readLE64(at: 0))
    }
}

/// Request to change attributes. A mask says which fields count (`struct fuse_setattr_in`,
/// `linux/fuse.h`).
public struct FuseSetattrIn: Sendable, Equatable {
    public static let size = 88
    public let valid: UInt32
    public let fh: UInt64
    public let size: UInt64
    /// Seconds since 1970. The kernel sends its signed `time64_t` in an unsigned field.
    public let atime: Int64
    public let mtime: Int64
    public let ctime: Int64
    public let mode: UInt32
    public let uid: UInt32
    public let gid: UInt32

    public static func decode(from payload: Data) -> FuseSetattrIn? {
        guard payload.count >= Self.size else { return nil }
        return FuseSetattrIn(
            valid: payload.readLE32(at: 0),
            fh: payload.readLE64(at: 8),
            size: payload.readLE64(at: 16),
            atime: Int64(bitPattern: payload.readLE64(at: 32)),
            mtime: Int64(bitPattern: payload.readLE64(at: 40)),
            ctime: Int64(bitPattern: payload.readLE64(at: 48)),
            mode: payload.readLE32(at: 68),
            uid: payload.readLE32(at: 76),
            gid: payload.readLE32(at: 80)
        )
    }
}

/// Request to rename or move (`struct fuse_rename_in` and `fuse_rename2_in`, `linux/fuse.h`).
public struct FuseRenameIn: Sendable, Equatable {
    public let newDir: UInt64
    public let flags: UInt32
    public let oldName: String
    public let newName: String

    public static func decodeRename1(from payload: Data) -> FuseRenameIn? {
        guard payload.count > 8 else { return nil }
        let newDir = payload.readLE64(at: 0)
        guard let (oldName, nextOffset) = payload.readCStringWithNextOffset(at: 8),
              let newName = payload.readCString(at: nextOffset) else {
            return nil
        }
        return FuseRenameIn(newDir: newDir, flags: 0, oldName: oldName, newName: newName)
    }

    public static func decodeRename2(from payload: Data) -> FuseRenameIn? {
        guard payload.count > 16 else { return nil }
        let newDir = payload.readLE64(at: 0)
        let flags = payload.readLE32(at: 8)
        guard let (oldName, nextOffset) = payload.readCStringWithNextOffset(at: 16),
              let newName = payload.readCString(at: nextOffset) else {
            return nil
        }
        return FuseRenameIn(newDir: newDir, flags: flags, oldName: oldName, newName: newName)
    }
}

/// Size and free space of the volume (`struct fuse_kstatfs`, `linux/fuse.h`).
public struct FuseStatfsOut: Sendable, Equatable {
    public static let size = 80

    public let blocks: UInt64
    public let bfree: UInt64
    public let bavail: UInt64
    public let files: UInt64
    public let ffree: UInt64
    public let bsize: UInt32
    public let namelen: UInt32
    public let frsize: UInt32

    public init(
        blocks: UInt64,
        bfree: UInt64,
        bavail: UInt64,
        files: UInt64 = 1_000_000,
        ffree: UInt64 = 1_000_000,
        bsize: UInt32 = 4096,
        namelen: UInt32 = 31,
        frsize: UInt32 = 4096
    ) {
        self.blocks = blocks
        self.bfree = bfree
        self.bavail = bavail
        self.files = files
        self.ffree = ffree
        self.bsize = bsize
        self.namelen = namelen
        self.frsize = frsize
    }

    public func encode() -> Data {
        var out = Data(capacity: Self.size)
        out.appendLE64(blocks)
        out.appendLE64(bfree)
        out.appendLE64(bavail)
        out.appendLE64(files)
        out.appendLE64(ffree)
        out.appendLE32(bsize)
        out.appendLE32(namelen)
        out.appendLE32(frsize)
        out.appendLE32(0) // padding
        for _ in 0..<6 { out.appendLE32(0) } // spare[6]
        return out
    }
}

/// Request to read or list extended attributes (`struct fuse_getxattr_in`, `linux/fuse.h`).
public struct FuseGetxattrIn: Sendable, Equatable {
    public static let headerSize = 8
    public let size: UInt32
    public let name: String

    public static func decode(from payload: Data) -> FuseGetxattrIn? {
        guard payload.count >= headerSize else { return nil }
        let size = payload.readLE32(at: 0)
        let name = payload.count > headerSize ? (payload.readCString(at: headerSize) ?? "") : ""
        return FuseGetxattrIn(size: size, name: name)
    }
}

/// Request to set an extended attribute (`struct fuse_setxattr_in`, `linux/fuse.h`).
public struct FuseSetxattrIn: Sendable, Equatable {
    public static let headerSize = 8
    public let size: UInt32
    public let flags: UInt32
    public let name: String
    public let value: Data

    public static func decode(from payload: Data) -> FuseSetxattrIn? {
        guard payload.count > headerSize else { return nil }
        let size = payload.readLE32(at: 0)
        let flags = payload.readLE32(at: 4)
        guard let (name, nextOffset) = payload.readCStringWithNextOffset(at: headerSize),
              payload.count >= nextOffset + Int(size) else {
            return nil
        }
        let start = payload.startIndex + nextOffset
        let value = Data(payload[start..<(start + Int(size))])
        return FuseSetxattrIn(size: size, flags: flags, name: name, value: value)
    }
}

/// Writes folder entries, each padded to 8 bytes (`struct fuse_dirent` and `fuse_direntplus`,
/// `linux/fuse.h`).
public enum FuseDirentEncoder {
    public static func encodedSize(nameByteCount: Int) -> Int {
        (24 + nameByteCount + 7) & ~7
    }

    public static func appendDirent(
        to out: inout Data,
        ino: UInt64,
        off: UInt64,
        type: UInt32,
        name: String
    ) {
        let nameBytes = Array(name.utf8)
        let total = encodedSize(nameByteCount: nameBytes.count)
        out.appendLE64(ino)
        out.appendLE64(off)
        out.appendLE32(UInt32(nameBytes.count))
        out.appendLE32(type)
        out.append(contentsOf: nameBytes)
        let pad = total - (24 + nameBytes.count)
        if pad > 0 {
            out.append(contentsOf: repeatElement(UInt8(0), count: pad))
        }
    }

    public static func encodedPlusSize(nameByteCount: Int) -> Int {
        FuseEntryOut.size + encodedSize(nameByteCount: nameByteCount)
    }

    public static func appendDirentPlus(
        to out: inout Data,
        entry: FuseEntryOut,
        ino: UInt64,
        off: UInt64,
        type: UInt32,
        name: String
    ) {
        out.append(entry.encode())
        appendDirent(to: &out, ino: ino, off: off, type: type, name: name)
    }
}

// MARK: - Little-Endian Binary Helpers

extension Data {
    public func readLE16(at offset: Int) -> UInt16 {
        let base = startIndex + offset
        return UInt16(self[base]) | (UInt16(self[base + 1]) << 8)
    }

    public func readLE32(at offset: Int) -> UInt32 {
        let base = startIndex + offset
        return UInt32(self[base])
            | (UInt32(self[base + 1]) << 8)
            | (UInt32(self[base + 2]) << 16)
            | (UInt32(self[base + 3]) << 24)
    }

    public func readLE64(at offset: Int) -> UInt64 {
        UInt64(readLE32(at: offset)) | (UInt64(readLE32(at: offset + 4)) << 32)
    }

    public mutating func appendLE16(_ v: UInt16) {
        append(UInt8(truncatingIfNeeded: v))
        append(UInt8(truncatingIfNeeded: v >> 8))
    }

    public mutating func appendLE32(_ v: UInt32) {
        append(UInt8(truncatingIfNeeded: v))
        append(UInt8(truncatingIfNeeded: v >> 8))
        append(UInt8(truncatingIfNeeded: v >> 16))
        append(UInt8(truncatingIfNeeded: v >> 24))
    }

    public mutating func appendLE64(_ v: UInt64) {
        appendLE32(UInt32(truncatingIfNeeded: v))
        appendLE32(UInt32(truncatingIfNeeded: v >> 32))
    }

    public func readCString(at offset: Int) -> String? {
        readCStringWithNextOffset(at: offset)?.0
    }

    public func readCStringWithNextOffset(at offset: Int) -> (String, Int)? {
        guard offset >= 0, offset <= count else { return nil }
        let start = startIndex + offset
        var cursor = start
        while cursor < endIndex && self[cursor] != 0 {
            cursor += 1
        }
        let str = String(decoding: self[start..<cursor], as: UTF8.self)
        let nextOffset = (cursor < endIndex) ? (cursor - startIndex + 1) : (endIndex - startIndex)
        return (str, nextOffset)
    }
}
