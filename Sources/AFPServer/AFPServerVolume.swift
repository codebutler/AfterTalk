// AFPServerVolume.swift
// AFPServer
//
// Volume abstraction protocol and local filesystem implementation.

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
import Dispatch
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Logging
public import Utilities
public import AFPProtocol

/// Why a volume could not do what was asked, as an AFP result code.
public struct AFPVolumeError: Error, Sendable {
    public let resultCode: Int32
    public let message: String

    public init(_ code: AFPResultCode, _ message: String = "") {
        self.resultCode = code.rawValue
        self.message = message
    }

    /// An error carrying a raw AFP result code (a backend that reports codes
    /// rather than `AFPResultCode` cases).
    public init(resultCode: Int32, message: String = "") {
        self.resultCode = resultCode
        self.message = message
    }

    public static let objectNotFound = AFPVolumeError(.objectNotFound)
    public static let dirNotFound = AFPVolumeError(.dirNotFound)
    public static let objectExists = AFPVolumeError(.objectExists)
    public static let accessDenied = AFPVolumeError(.accessDenied)
    public static let volLocked = AFPVolumeError(.volLocked)
    public static let dirNotEmpty = AFPVolumeError(.dirNotEmpty)
    public static let diskFull = AFPVolumeError(.diskFull)
}

#if !os(WASI)
extension AFPVolumeError {
    /// The AFP result for an error of the host's file system (*Inside AppleTalk, 2nd Ed.*, Ch. 13: AccessDenied, "User
    /// does not have the access rights"; DiskFull; ObjectNotFound). Everything else is MiscErr.
    init(hostErrno code: Int32, _ action: String) {
        let result: AFPResultCode = switch code {
        case EACCES, EPERM, EROFS: .accessDenied
        case ENOSPC, EDQUOT: .diskFull
        case ENOENT: .objectNotFound
        case EEXIST: .objectExists
        default: .miscErr
        }
        self.init(result, "\(action): errno \(code)")
    }

    /// The same for an error that Foundation throws.
    init(hostError error: any Error, _ action: String) {
        if let error = error as? AFPVolumeError {
            self = error
        } else if let code = Self.hostErrno(of: error) {
            self.init(hostErrno: code, action)
        } else {
            self.init(.miscErr, "\(action): \(error)")
        }
    }

    /// The `errno` behind an error, or the one that says the same.
    private static func hostErrno(of error: any Error) -> Int32? {
        if let error = error as? POSIXError { return error.code.rawValue }
        let error = error as NSError
        if error.domain == NSPOSIXErrorDomain { return Int32(exactly: error.code) }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? any Error, let code = hostErrno(of: underlying) {
            return code
        }
        guard error.domain == NSCocoaErrorDomain else { return nil }
        return switch CocoaError.Code(rawValue: error.code) {
        case .fileReadNoPermission, .fileWriteNoPermission: EACCES
        case .fileWriteVolumeReadOnly: EROFS
        case .fileWriteOutOfSpace: ENOSPC
        case .fileNoSuchFile, .fileReadNoSuchFile: ENOENT
        case .fileWriteFileExists: EEXIST
        default: nil
        }
    }
}
#endif

/// Volume info returned by `AFPServerVolume.getVolumeInfo()` for `FPOpenVol` (`0x18`) and
/// `FPGetVolParms` (`0x11`) (*Inside AppleTalk, Second Edition*, Ch. 13, pp. 13-102–13-103,
/// 13-121–13-122; *AFP Version 2.1*, p. 8; *Inside Macintosh: Files*, Ch. 2, pp. 2-59–2-62).
public struct VolumeInfo: Sendable {
    /// Volume attribute flags (`AFPVolumeAttributes`, bit 0 = `kReadOnly`).
    public var attributes: UInt16 = 0
    /// AFP creation timestamp (signed 32-bit seconds since 2000-01-01 00:00:00 UTC).
    public var creationDate: UInt32 = 0
    /// AFP last-modification timestamp (signed 32-bit seconds since 2000-01-01 00:00:00 UTC).
    public var modificationDate: UInt32 = 0
    /// AFP last-backup timestamp (`FPGetVolParms` bit 4 `0x0010`; `0x80000000` = never backed up,
    /// *Inside AppleTalk, 2nd Ed.* Ch. 13 p. 13-10).
    public var backupDate: UInt32 = 0x8000_0000
    /// Available free space in bytes (`0` for read-only disk images).
    public var freeBytes: UInt64 = 0
    /// Total volume capacity in bytes.
    public var totalBytes: UInt64 = 0
    /// Whether the two sizes describe the whole disk that holds a shared folder, so that their
    /// difference says nothing about the size of the shared files.
    public var isWholeHostDisk = false
    /// Allocation block size in bytes (`FPGetVolParms` bit 11 `0x0800`, AFP 2.2+).
    public var blockSize: UInt32 = 4096
    /// CNID of the blessed System Folder from HFS MDB `drFndrInfo[0]` (`0` when unblessed or
    /// not applicable; *Inside Macintosh: Files*, Ch. 2, p. 2-61).
    public var blessedDirectoryID: UInt32 = 0

    public init() {}
}

/// Everything the server tells about a file or folder.
public struct ServerFileInfo: Sendable {
    public var nodeID: UInt32 = 0
    public var parentDirectoryID: UInt32 = 0
    public var isDirectory: Bool = false
    /// Whether this is a symbolic link on the server's disk. AFP clients see its target.
    public var isLink: Bool = false
    public var name: String = ""

    public var attributes: UInt16 = 0
    public var creationDate: UInt32 = 0
    public var modificationDate: UInt32 = 0
    /// AFP Backup Date (bit 4 `0x0010`; *Inside AppleTalk, 2nd Ed.* Ch. 13 p. 13-22).
    /// Defaults to `0x80000000` (minimum signed 32-bit value, meaning "never backed up").
    public var backupDate: UInt32 = 0x8000_0000
    public var finderInfo: Data = Data(count: 32)
    /// Optional 6-byte ProDOS Info (AFP 2.0+ bit 13 `0x2000`; *Inside AppleTalk, 2nd Ed.*
    /// Ch. 13 p. 13-18, Figure 13-4). When `nil`, derived dynamically from `isDirectory` / `finderInfo`.
    public var proDOSInfo: Data? = nil

    public var dataForkLength: Int64 = 0
    public var resourceForkLength: Int64 = 0
    public var offspringCount: UInt16 = 0
    /// The object's permission bits (`rwxrwxrwx`) on the server's disk. Nil where the volume keeps none, and then
    /// clients get the usual ones (AFP 3.0+ `UnixPrivs`, bit 15 `0x8000`).
    public var unixMode: UInt16?

    public init() {}
}

/// Why a fork is being closed.
public enum ForkCloseReason: UInt8, Sendable {
    /// Closed by the client (`FPCloseFork`) or after a completed internal AFP operation.
    case client = 0
    /// Closed by the server during cleanup (session end, server stop, or failed open/copy).
    case cleanup = 1
}

/// An open fork of a file on a shared volume.
public protocol ForkHandle: Sendable {
    func read(offset: Int64, length: Int32) async throws -> Data
    func write(offset: Int64, data: Data) async throws -> Int64
    /// The fork's length; throws when the backend cannot say (never 0 for
    /// "unknown").
    func getLength() async throws -> Int64
    func setLength(_ length: Int64) async throws
    /// Passes on writes that this fork has collected, so that other opens of the file see them. Unlike ``flush()`` it
    /// doesn't wait for the disk.
    func writePending() async throws
    /// Flush any buffered writes for this fork (`FPFlushFork`, `0x0B`).
    func flush() async throws
    /// Durably commit fork data and metadata to stable storage (`FPSyncFork`, `0x4F`, AFP 3.2+).
    /// On macOS uses `fcntl(F_FULLFSYNC)` (with `fsync` fallback); on Linux uses `fsync`.
    func sync() async throws
    func close() async throws
    /// Close the fork, indicating whether the client closed it or the server
    /// is cleaning up an abandoned fork.
    func close(reason: ForkCloseReason) async throws
}

extension ForkHandle {
    /// Write-through handles have nothing to pass on.
    public func writePending() async throws {}

    /// Write-through handles have nothing to flush.
    public func flush() async throws {}

    /// Default durable sync delegates to ``flush()``.
    public func sync() async throws {
        try await flush()
    }

    public func close(reason: ForkCloseReason) async throws {
        try await close()
    }
}

/// The parameters FPSetFileParms, FPSetDirParms and FPSetFileDirParms carry
/// that a volume can keep: each is set only when its `bitmap` bit is.
public struct SettableFileDirParams: Sendable, Equatable {
    /// The request's bitmap (AFP file and directory bitmaps share bits 0, 2, 3, 4, 5, 13;
    /// `FPSetDirParms` additionally permits bits 10..12 for OwnerID/GroupID/AccessRights).
    public var bitmap: UInt16 = 0
    public var attributes: UInt16 = 0
    public var creationDate: UInt32 = 0
    public var modificationDate: UInt32 = 0
    public var backupDate: UInt32 = 0
    public var finderInfo: Data = Data(count: 32)
    /// 4-byte Owner ID (bit 10 `0x0400`, `FPSetDirParms` only).
    public var ownerID: UInt32 = 0
    /// 4-byte Group ID (bit 11 `0x0800`, `FPSetDirParms` only).
    public var groupID: UInt32 = 0
    /// 4-byte Access Rights (bit 12 `0x1000`, `FPSetDirParms` only).
    public var accessRights: UInt32 = 0
    /// 6-byte ProDOS Info (bit 13 `0x2000`, AFP 2.0–2.3 only; *Inside AppleTalk* p. 13-18 Figure 13-4).
    public var proDOSInfo: Data = Data(count: AFPProDOSInfo.wireLength)
    /// AFP 3.0+ UNIX privileges (bit 15 `0x8000`, 16 bytes: UID, GID, Permissions, UA_Permissions).
    public var unixUID: UInt32 = 0
    public var unixGID: UInt32 = 0
    public var unixPermissions: UInt32 = 0
    public var unixAccessRights: UInt32 = 0

    public static let attributesBit: UInt16 = 1 << 0
    public static let creationDateBit: UInt16 = 1 << 2
    public static let modificationDateBit: UInt16 = 1 << 3
    public static let backupDateBit: UInt16 = 1 << 4
    public static let finderInfoBit: UInt16 = 1 << 5
    public static let ownerIDBit: UInt16 = 1 << 10
    public static let groupIDBit: UInt16 = 1 << 11
    public static let accessRightsBit: UInt16 = 1 << 12
    public static let proDOSInfoBit: UInt16 = 1 << 13
    public static let unixPrivsBit: UInt16 = 1 << 15

    public init() {}

    /// Parses the parameters that follow the pathname, in ascending bitmap order
    /// (*Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-132–13-138; *Apple Filing Protocol Reference* AFP 3.0+).
    public init(bitmap: UInt16, parameters: Data, isAFP3: Bool = false) throws {
        self.bitmap = bitmap
        var at = parameters.startIndex
        func take(_ n: Int) throws -> Data {
            guard parameters.endIndex - at >= n else { throw AFPVolumeError(.paramErr, "short parameters") }
            defer { at += n }
            return parameters.subdata(in: at..<(at + n))
        }
        func u16() throws -> UInt16 { let d = try take(2); return UInt16(d[d.startIndex]) << 8 | UInt16(d[d.startIndex + 1]) }
        func u32() throws -> UInt32 { let d = try take(4); return d.reduce(0) { $0 << 8 | UInt32($1) } }
        if bitmap & Self.attributesBit != 0 { attributes = try u16() }
        if bitmap & Self.creationDateBit != 0 { creationDate = try u32() }
        if bitmap & Self.modificationDateBit != 0 { modificationDate = try u32() }
        if bitmap & Self.backupDateBit != 0 { backupDate = try u32() }
        if bitmap & Self.finderInfoBit != 0 { finderInfo = try take(32) }
        if bitmap & Self.ownerIDBit != 0 { ownerID = try u32() }
        if bitmap & Self.groupIDBit != 0 { groupID = try u32() }
        if bitmap & Self.accessRightsBit != 0 { accessRights = try u32() }
        if !isAFP3 && bitmap & Self.proDOSInfoBit != 0 { proDOSInfo = try take(AFPProDOSInfo.wireLength) }
        if isAFP3 && bitmap & Self.unixPrivsBit != 0 {
            unixUID = try u32()
            unixGID = try u32()
            unixPermissions = try u32()
            unixAccessRights = try u32()
        }
    }
}

/// A volume the AFP server shares: a folder, a disk image or a volume of another server. AFP calls reach
/// the storage only through it.
public protocol AFPServerVolume: Sendable {
    var name: String { get }
    var volumeID: UInt16 { get }
    var isReadOnly: Bool { get }
    /// Whether this volume is backed by a read-only classic Mac disk image (`.dsk`, `.img`,
    /// `.iso`, `.toast`, `.hda`, `.smi`, NDIF) rather than a host directory.
    var isDiskImage: Bool { get }
    /// Whether this volume proxies an upstream AFP-over-TCP (DSI) server without host mounting.
    var isRemoteAFP: Bool { get }
    /// Non-secret upstream proxy configuration when ``isRemoteAFP`` is `true`, otherwise `nil`.
    var remoteAFPConfig: RemoteAFPProxyConfig? { get }
    /// Whether this volume is advertised as an Apple Time Machine AFP target (`_adisk._tcp.`).
    var isTimeMachineTarget: Bool { get }
    /// Optional volume size cap in megabytes (1 MiB = 1,048,576 bytes).
    /// When set, `FPGetVolParms` caps reported total/free capacity and `FPWrite`/`FPWriteExt`/
    /// `FPSetForkParms` reject growth beyond the quota with `kFPDiskFull (-5008)`.
    var quotaMegabytes: UInt64? { get }
    /// Per-volume legacy 2 GB / 4 GB free-space cap for System 7 / Mac OS 8–9 (`Netatalk #3038`).
    var legacyVolumeSizeCap: AFPLegacyVolumeSizeCap { get }
    /// Classic Mac script encoding used for AFP 1.1–2.x names on this volume (`.macRoman` / `.shiftJIS`).
    var macEncoding: MacScriptEncoding { get }
    /// Unicode canonical normalization policy applied to host filenames (`.nfc` / `.nfd` / `.preserve`).
    var unicodeNormalization: AFPUnicodeNormalization { get }
    /// When `true`, enables Fix-a-Fork automatic HFS Type/Creator restoration for files lacking
    /// persisted FinderInfo (never overwriting existing Type/Creator metadata).
    var autoRestoreTypeCreator: Bool { get }

    /// Throws when the backend cannot say (the client then gets an AFP
    /// error, never a volume of zero bytes).
    func getVolumeInfo() async throws -> VolumeInfo
    func enumerate(directoryID: UInt32, path: String) async throws -> [ServerFileInfo]
    func getFileDirParams(directoryID: UInt32, path: String) async throws -> ServerFileInfo
    func createFile(directoryID: UInt32, name: String) async throws
    func createDirectory(directoryID: UInt32, name: String) async throws -> UInt32
    func delete(directoryID: UInt32, path: String) async throws
    func rename(directoryID: UInt32, oldPath: String, newName: String) async throws
    func openFork(directoryID: UInt32, path: String, resourceFork: Bool, accessMode: UInt16) async throws -> any ForkHandle
    /// Keeps what FPSetFileParms / FPSetDirParms / FPSetFileDirParms set.
    func setFileDirParams(directoryID: UInt32, path: String, params: SettableFileDirParams) async throws
    /// FPMoveAndRename: move the object at (`directoryID`, `path`) into the
    /// directory `destinationID`, named `newName` (nil: keep its name).
    /// Volumes that cannot move throw `callNotSupported`.
    func move(directoryID: UInt32, path: String, to destinationID: UInt32, newName: String?) async throws
    /// Flush any buffered volume writes or metadata (`FPFlush`).
    func flush() async throws
    /// Durably commit metadata for a specific directory (`FPSyncDir`, `0x4E`, AFP 3.2+).
    func syncDirectory(directoryID: UInt32) async throws
    /// The volume's own Desktop database storage; nil uses the server's
    /// in-memory one.
    var desktopDatabase: (any AFPDesktopDatabase)? { get }
    /// Optional live metadata update hook invoked by ``AFPServerCore/updateVolume``
    /// when a running volume is renamed or toggled read-only.
    func updateVolumeMetadata(name: String?, isReadOnly: Bool?)
    /// Optional live Time Machine & quota metadata update hook invoked by
    /// ``AFPServerCore/updateVolume``.
    func updateTimeMachineMetadata(isTimeMachineTarget: Bool?, quotaMegabytes: UInt64??)
    /// Optional live quirk-guard metadata update hook invoked by ``AFPServerCore/updateVolume``.
    func updateQuirkGuardMetadata(legacyVolumeSizeCap: AFPLegacyVolumeSizeCap?, autoRestoreTypeCreator: Bool?)
    /// Monotonic catalog modification stamp for `FPCatSearch` / `FPCatSearchExt` (`kFPCatalogChanged`, `-5037`).
    ///
    /// Incremented whenever the volume's directory tree or searchable catalog metadata changes
    /// so paused `CatPosition` cursors detect mutations reliably (*AFP Version 2.1* pp. 23, 28).
    func catalogModificationStamp() async -> UInt64
    /// Load what this volume keeps outside itself (IDs, attributes, Desktop database) from
    /// `directory`, and save changes there from now on. Called by ``AFPServerCore`` before the
    /// volume is served, when ``AFPServerConfig/volumeStateDirectory`` is set. A volume that
    /// cannot use it goes on in memory.
    func openStateStore(in directory: URL) async
    /// Save what is unsaved and release the store (server stopped or volume removed).
    func closeStateStore() async
}

extension AFPServerVolume {
    public var isDiskImage: Bool { false }
    public var isRemoteAFP: Bool { false }
    public var remoteAFPConfig: RemoteAFPProxyConfig? { nil }
    public var isTimeMachineTarget: Bool { false }
    public var quotaMegabytes: UInt64? { nil }
    public var legacyVolumeSizeCap: AFPLegacyVolumeSizeCap { .none }
    public var macEncoding: MacScriptEncoding { .macRoman }
    public var unicodeNormalization: AFPUnicodeNormalization { .nfc }
    public var autoRestoreTypeCreator: Bool { false }

    /// Volumes that keep no Finder info accept the call and keep nothing,
    /// which is what every volume did before the call existed.
    public func setFileDirParams(directoryID: UInt32, path: String, params: SettableFileDirParams) async throws {
        if isReadOnly { throw AFPVolumeError.volLocked }
    }

    public func move(directoryID: UInt32, path: String, to destinationID: UInt32, newName: String?) async throws {
        throw AFPVolumeError(.callNotSupported, "this volume cannot move objects")
    }

    /// Write-through volumes have nothing to flush.
    public func flush() async throws {}

    /// Default directory sync delegates to ``flush()``.
    public func syncDirectory(directoryID: UInt32) async throws {
        try await flush()
    }

    public var desktopDatabase: (any AFPDesktopDatabase)? { nil }

    public func updateVolumeMetadata(name: String?, isReadOnly: Bool?) {}

    public func updateTimeMachineMetadata(isTimeMachineTarget: Bool?, quotaMegabytes: UInt64??) {}

    public func updateQuirkGuardMetadata(legacyVolumeSizeCap: AFPLegacyVolumeSizeCap?, autoRestoreTypeCreator: Bool?) {}

    public func catalogModificationStamp() async -> UInt64 { 0 }

    /// Disk images and remote volumes have IDs of their own; there is nothing to keep.
    public func openStateStore(in directory: URL) async {}

    public func closeStateStore() async {}
}
