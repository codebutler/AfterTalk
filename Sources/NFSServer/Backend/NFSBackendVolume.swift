// NFSBackendVolume.swift
// NFSServer
//
// Protocol for NFS backend storage implementations

import Foundation

/// Result of a readdir operation
public struct ReaddirResult: Sendable {
    public let entries: [NFS3DirEntry]
    public let eof: Bool  // True if no more entries

    public init(entries: [NFS3DirEntry], eof: Bool) {
        self.entries = entries
        self.eof = eof
    }
}

/// Result of a readdirplus operation (includes attributes)
public struct ReaddirPlusResult: Sendable {
    public let entries: [NFS3DirEntryPlus]
    public let eof: Bool

    public init(entries: [NFS3DirEntryPlus], eof: Bool) {
        self.entries = entries
        self.eof = eof
    }
}

/// Result of a read operation
public struct ReadResult: Sendable {
    public let data: Data
    public let eof: Bool
    public let attributes: NFS3FileAttr?

    public init(data: Data, eof: Bool, attributes: NFS3FileAttr? = nil) {
        self.data = data
        self.eof = eof
        self.attributes = attributes
    }
}

/// Result of a write operation
public struct WriteResult: Sendable {
    public let count: UInt32
    public let committed: NFS3WriteStable
    public let verf: UInt64  // Write verifier
    public let wcc: NFS3WccData

    public init(count: UInt32, committed: NFS3WriteStable = .fileSync, verf: UInt64 = 0, wcc: NFS3WccData = .empty) {
        self.count = count
        self.committed = committed
        self.verf = verf
        self.wcc = wcc
    }
}

/// Result of a lookup operation
public struct LookupResult: Sendable {
    public let handle: NFS3FileHandle
    public let attributes: NFS3FileAttr?
    public let dirAttributes: NFS3FileAttr?

    public init(handle: NFS3FileHandle, attributes: NFS3FileAttr? = nil, dirAttributes: NFS3FileAttr? = nil) {
        self.handle = handle
        self.attributes = attributes
        self.dirAttributes = dirAttributes
    }
}

/// Result of a create operation
public struct CreateResult: Sendable {
    public let handle: NFS3FileHandle?
    public let attributes: NFS3FileAttr?
    public let wcc: NFS3WccData

    public init(handle: NFS3FileHandle? = nil, attributes: NFS3FileAttr? = nil, wcc: NFS3WccData = .empty) {
        self.handle = handle
        self.attributes = attributes
        self.wcc = wcc
    }
}

/// Protocol for NFS backend volume implementations
///
/// Implementations provide file operations for a single mounted volume.
/// The AFP backend maps these to AFP protocol calls.
public protocol NFSBackendVolume: Sendable {
    /// Volume identifier
    var volumeID: UInt16 { get }

    /// Export path (e.g., "/MacVolume")
    var exportPath: String { get }

    /// Get file attributes
    func getAttr(nodeID: UInt32) async throws -> NFS3FileAttr

    /// Set file attributes
    func setAttr(nodeID: UInt32, attributes: NFS3SetAttr) async throws -> NFS3WccData

    /// Lookup a file by name in a directory
    func lookup(dirNodeID: UInt32, name: String) async throws -> LookupResult

    /// Check access permissions
    func access(nodeID: UInt32, requested: NFS3AccessBits) async throws -> (NFS3AccessBits, NFS3FileAttr?)

    /// Read a symbolic link
    func readlink(nodeID: UInt32) async throws -> (String, NFS3FileAttr?)

    /// Read file data
    func read(nodeID: UInt32, offset: UInt64, count: UInt32) async throws -> ReadResult

    /// Write file data
    func write(nodeID: UInt32, offset: UInt64, data: Data, stable: NFS3WriteStable) async throws -> WriteResult

    /// Create a new file
    func create(dirNodeID: UInt32, name: String, attributes: NFS3SetAttr, mode: NFS3CreateMode) async throws -> CreateResult

    /// Create a directory
    func mkdir(dirNodeID: UInt32, name: String, attributes: NFS3SetAttr) async throws -> CreateResult

    /// Remove a file
    func remove(dirNodeID: UInt32, name: String) async throws -> NFS3WccData

    /// Remove a directory
    func rmdir(dirNodeID: UInt32, name: String) async throws -> NFS3WccData

    /// Rename a file or directory
    func rename(fromDirNodeID: UInt32, fromName: String, toDirNodeID: UInt32, toName: String) async throws -> (NFS3WccData, NFS3WccData)

    /// Read directory entries
    func readdir(nodeID: UInt32, cookie: UInt64, cookieVerf: UInt64, count: UInt32) async throws -> (ReaddirResult, NFS3FileAttr?, UInt64)

    /// Read directory entries with attributes
    func readdirplus(nodeID: UInt32, cookie: UInt64, cookieVerf: UInt64, dirCount: UInt32, maxCount: UInt32) async throws -> (ReaddirPlusResult, NFS3FileAttr?, UInt64)

    /// Get filesystem statistics
    func fsstat() async throws -> (NFS3FSStats, NFS3FileAttr?)

    /// Get filesystem info
    func fsinfo() async throws -> (NFS3FSInfo, NFS3FileAttr?)

    /// Get path configuration
    func pathconf(nodeID: UInt32) async throws -> (NFS3PathConf, NFS3FileAttr?)

    /// Commit written data to stable storage
    func commit(nodeID: UInt32, offset: UInt64, count: UInt32) async throws -> (NFS3WccData, UInt64)
}

/// Errors from NFS backend operations
public enum NFSBackendError: Error {
    case noSuchFile
    case notADirectory
    case isADirectory
    case accessDenied
    case fileExists
    case directoryNotEmpty
    case readOnly
    case noSpace
    case nameTooLong
    case ioError(String)
    case staleHandle
    case notSupported
}

/// Map backend errors to NFS status codes
extension NFSBackendError {
    public var nfsStatus: NFS3Status {
        switch self {
        case .noSuchFile: return .noent
        case .notADirectory: return .notdir
        case .isADirectory: return .isdir
        case .accessDenied: return .acces
        case .fileExists: return .exist
        case .directoryNotEmpty: return .notempty
        case .readOnly: return .rofs
        case .noSpace: return .nospc
        case .nameTooLong: return .nametoolong
        case .ioError: return .io
        case .staleHandle: return .stale
        case .notSupported: return .notSupp
        }
    }
}
