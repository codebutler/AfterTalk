// NFSConstants.swift
// NFSServer
//
// NFSv3 protocol constants (RFC 1813)

import Foundation

// MARK: - NFS Version

public enum NFSVersion: UInt32 {
    case v2 = 2
    case v3 = 3
}

// MARK: - NFS3 Procedures

public enum NFS3Procedure: UInt32 {
    case null = 0
    case getattr = 1
    case setattr = 2
    case lookup = 3
    case access = 4
    case readlink = 5
    case read = 6
    case write = 7
    case create = 8
    case mkdir = 9
    case symlink = 10
    case mknod = 11
    case remove = 12
    case rmdir = 13
    case rename = 14
    case link = 15
    case readdir = 16
    case readdirplus = 17
    case fsstat = 18
    case fsinfo = 19
    case pathconf = 20
    case commit = 21
}

// MARK: - NFS3 Status Codes

public enum NFS3Status: UInt32, Sendable {
    case ok = 0
    case perm = 1           // Not owner
    case noent = 2          // No such file or directory
    case io = 5             // I/O error
    case nxio = 6           // No such device
    case acces = 13         // Permission denied
    case exist = 17         // File exists
    case xdev = 18          // Attempt to do a cross-device hard link
    case nodev = 19         // No such device
    case notdir = 20        // Not a directory
    case isdir = 21         // Is a directory
    case inval = 22         // Invalid argument
    case fbig = 27          // File too large
    case nospc = 28         // No space left on device
    case rofs = 30          // Read-only file system
    case mlink = 31         // Too many hard links
    case nametoolong = 63   // File name too long
    case notempty = 66      // Directory not empty
    case dquot = 69         // Disc quota exceeded
    case stale = 70         // Stale NFS file handle
    case remote = 71        // Object is remote
    case badhandle = 10001  // Illegal NFS file handle
    case notSync = 10002    // Update synchronization mismatch
    case badCookie = 10003  // READDIR/READDIRPLUS cookie is stale
    case notSupp = 10004    // Operation is not supported
    case tooSmall = 10005   // Buffer or request is too small
    case serverFault = 10006 // An error occurred on the server
    case badType = 10007    // An error occurred on the server (type not supported)
    case jukebox = 10008    // File was on tape (retrieval delayed)
}

// MARK: - File Types

public enum NFS3FileType: UInt32, Sendable {
    case regular = 1
    case directory = 2
    case blockDevice = 3
    case charDevice = 4
    case symlink = 5
    case socket = 6
    case fifo = 7
}

// MARK: - Access Bits (for ACCESS procedure)

public struct NFS3AccessBits: OptionSet, Sendable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    public static let read = NFS3AccessBits(rawValue: 0x0001)
    public static let lookup = NFS3AccessBits(rawValue: 0x0002)
    public static let modify = NFS3AccessBits(rawValue: 0x0004)
    public static let extend = NFS3AccessBits(rawValue: 0x0008)
    public static let delete = NFS3AccessBits(rawValue: 0x0010)
    public static let execute = NFS3AccessBits(rawValue: 0x0020)

    /// All access bits for a readable file
    public static let readableFile: NFS3AccessBits = [.read, .execute]

    /// All access bits for a writable file
    public static let writableFile: NFS3AccessBits = [.read, .modify, .extend, .execute]

    /// All access bits for a readable directory
    public static let readableDir: NFS3AccessBits = [.read, .lookup]

    /// All access bits for a writable directory
    public static let writableDir: NFS3AccessBits = [.read, .lookup, .modify, .extend, .delete]
}

// MARK: - Write Stable Values

public enum NFS3WriteStable: UInt32, Sendable {
    case unstable = 0
    case dataSync = 1
    case fileSync = 2
}

// MARK: - Create Mode

public enum NFS3CreateMode: UInt32, Sendable {
    case unchecked = 0
    case guarded = 1
    case exclusive = 2
}

// MARK: - Limits

public enum NFS3Limits {
    /// Maximum file handle size
    public static let maxFileHandleSize = 64

    /// Maximum path component length
    public static let maxNameLength = 255

    /// Maximum path length
    public static let maxPathLength = 1024

    /// Default read/write size (negotiated via FSINFO)
    public static let defaultRWSize: UInt32 = 65536

    /// Maximum read/write size
    public static let maxRWSize: UInt32 = 1048576  // 1MB
}
