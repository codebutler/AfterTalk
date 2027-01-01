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

/// Error type for volume operations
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

/// File/directory info for enumeration and getFileDirParams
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

/// Protocol for fork handles
public protocol ForkHandle: Sendable {
    func read(offset: Int64, length: Int32) async throws -> Data
    func write(offset: Int64, data: Data) async throws -> Int64
    /// The fork's length; throws when the backend cannot say (never 0 for
    /// "unknown").
    func getLength() async throws -> Int64
    func setLength(_ length: Int64) async throws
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

/// Protocol for AFP volume backends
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

#if !os(WASI) // FileHandle, URL resource values: a wasm embedder supplies its own volume
// MARK: - Local Filesystem Volume

/// Thread-safe mutable metadata storage for ``LocalFilesystemVolume`` so live
/// ``AFPServerCore/updateVolume(volumeID:name:isReadOnly:access:isTimeMachineTarget:quotaMegabytes:)``
/// calls can rename, toggle read-only/Time Machine status, or change volume quotas without
/// replacing the volume actor or discarding its assigned AFP directory NodeIDs (`CNID`s).
private final class LocalVolumeMetadataBox: @unchecked Sendable {
    private let lock = PlatformLock()
    private var _name: String
    private var _isReadOnly: Bool
    private var _isTimeMachineTarget: Bool
    private var _quotaMegabytes: UInt64?
    private var _legacyVolumeSizeCap: AFPLegacyVolumeSizeCap
    private var _autoRestoreTypeCreator: Bool

    init(
        name: String,
        isReadOnly: Bool,
        isTimeMachineTarget: Bool = false,
        quotaMegabytes: UInt64? = nil,
        legacyVolumeSizeCap: AFPLegacyVolumeSizeCap = .none,
        autoRestoreTypeCreator: Bool = false
    ) {
        self._name = name
        self._isReadOnly = isReadOnly
        self._isTimeMachineTarget = isTimeMachineTarget
        self._quotaMegabytes = (quotaMegabytes ?? 0) > 0 ? quotaMegabytes : nil
        self._legacyVolumeSizeCap = legacyVolumeSizeCap
        self._autoRestoreTypeCreator = autoRestoreTypeCreator
    }

    var name: String {
        get { lock.withLock { _name } }
        set { lock.withLock { _name = newValue } }
    }

    var isReadOnly: Bool {
        get { lock.withLock { _isReadOnly } }
        set { lock.withLock { _isReadOnly = newValue } }
    }

    var isTimeMachineTarget: Bool {
        get { lock.withLock { _isTimeMachineTarget } }
        set { lock.withLock { _isTimeMachineTarget = newValue } }
    }

    var quotaMegabytes: UInt64? {
        get { lock.withLock { _quotaMegabytes } }
        set { lock.withLock { _quotaMegabytes = (newValue ?? 0) > 0 ? newValue : nil } }
    }

    var legacyVolumeSizeCap: AFPLegacyVolumeSizeCap {
        get { lock.withLock { _legacyVolumeSizeCap } }
        set { lock.withLock { _legacyVolumeSizeCap = newValue } }
    }

    var autoRestoreTypeCreator: Bool {
        get { lock.withLock { _autoRestoreTypeCreator } }
        set { lock.withLock { _autoRestoreTypeCreator = newValue } }
    }
}

/// Thread-safe O(1) volume quota tracker shared between ``LocalFilesystemVolume`` and its open
/// ``LocalForkHandle`` instances.
///
/// Tracks logical bytes stored inside `rootPath` (including `.sparsebundle` bands and `._*`
/// AppleDouble sidecars) so `FPWrite`, `FPWriteExt`, and `FPSetForkParms` enforce volume quotas
/// in O(1) time without rescanning the directory tree on every write packet, while
/// `FPGetVolParms` refreshes the exact usage from disk so external changes are reflected.
final class VolumeQuotaTracker: @unchecked Sendable {
    /// Bytes per megabyte (1 MiB = 1,048,576 bytes, matching AFP/Netatalk `vol size limit`).
    static let bytesPerMegabyte: UInt64 = 1_048_576

    private let lock = PlatformLock()
    private let rootPath: URL
    private var _quotaBytes: UInt64?
    private var _usedBytes: UInt64?
    private var lastScan: ContinuousClock.Instant?
    /// Everything reserved by ``reserveGrowth(_:)`` so far.
    private var grown: UInt64 = 0

    init(rootPath: URL, quotaMegabytes: UInt64?) {
        self.rootPath = rootPath
        self._quotaBytes = Self.quotaBytes(forMegabytes: quotaMegabytes)
    }

    static func quotaBytes(forMegabytes megabytes: UInt64?) -> UInt64? {
        guard let mb = megabytes, mb > 0 else { return nil }
        let (bytes, overflow) = mb.multipliedReportingOverflow(by: bytesPerMegabyte)
        return overflow ? UInt64.max : bytes
    }

    /// Update the active quota limit in megabytes (`nil` or `0` disables quota enforcement).
    func setQuotaMegabytes(_ megabytes: UInt64?) {
        lock.withLock {
            _quotaBytes = Self.quotaBytes(forMegabytes: megabytes)
        }
    }

    /// Current quota cap in bytes, or `nil` if unlimited.
    var quotaBytes: UInt64? {
        lock.withLock { _quotaBytes }
    }

    /// Recompute exact bytes used under `rootPath` and cache the result.
    ///
    /// Walks `rootPath` including hidden files and `.sparsebundle` band subdirectories,
    /// skipping symbolic links so external targets are never counted.
    @discardableResult
    func refreshUsedBytesFromDisk() -> UInt64 {
        let grownBefore = lock.withLock { grown }
        let computed = Self.computeDirectoryUsedBytes(at: rootPath)
        return lock.withLock {
            // Forks grow on their own queues meanwhile. The scan may have missed that, and counting
            // it twice only lasts until the next scan.
            let used = computed &+ (grown &- grownBefore)
            _usedBytes = used
            lastScan = .now
            return used
        }
    }

    /// The usage for `FPGetVolParms`, which the Finder asks for all the time. Between scans of the
    /// disk, at most one per `maxAge`, it is kept up to date by ``reserveGrowth(_:)`` and
    /// ``recordShrink(_:)``.
    func usedBytes(maxAge: Duration = .seconds(30)) -> UInt64 {
        let known = lock.withLock { () -> UInt64? in
            guard let used = _usedBytes, let lastScan, .now - lastScan < maxAge else { return nil }
            return used
        }
        return known ?? refreshUsedBytesFromDisk()
    }

    /// Atomically check and reserve `delta` bytes of growth before extending a fork.
    ///
    /// Throws ``AFPVolumeError/diskFull`` (`kFPDiskFull -5008`) without mutating tracked usage
    /// when a quota is active and `usedBytes + delta > quotaBytes`.
    func reserveGrowth(_ delta: UInt64) throws {
        guard delta > 0 else { return }
        let activeQuota = lock.withLock { _quotaBytes }
        guard activeQuota != nil else { return }

        // Lazily initialize baseline usage from disk once when a quota is active.
        let needsInit = lock.withLock { _usedBytes == nil }
        if needsInit {
            let scanned = Self.computeDirectoryUsedBytes(at: rootPath)
            lock.withLock {
                if _usedBytes == nil {
                    _usedBytes = scanned
                }
            }
        }

        try lock.withLock {
            guard let currentLimit = _quotaBytes else { return }
            let currentUsed = _usedBytes ?? 0
            let (projected, overflow) = currentUsed.addingReportingOverflow(delta)
            if overflow || projected > currentLimit {
                throw AFPVolumeError(.diskFull, "Volume quota (\(currentLimit) bytes) exceeded")
            }
            _usedBytes = projected
            grown &+= delta
        }
    }

    /// Subtract `delta` bytes when a fork is truncated, a file is deleted, or a reserved write fails.
    func recordShrink(_ delta: UInt64) {
        guard delta > 0 else { return }
        lock.withLock {
            if let current = _usedBytes {
                _usedBytes = current > delta ? (current - delta) : 0
            }
        }
    }

    /// Invalidate cached usage so the next quota check rescans disk (e.g. after directory removal).
    func markDirty() {
        lock.withLock { _usedBytes = nil }
    }

    /// Compute total regular-file bytes inside `rootURL` (including hidden files and subdirectories,
    /// excluding symlinks).
    static func computeDirectoryUsedBytes(at rootURL: URL) -> UInt64 {
        let fm = FileManager.default
        let resolvedRoot = rootURL.standardizedFileURL.resolvingSymlinksInPath()
        guard let enumerator = fm.enumerator(
            at: resolvedRoot,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
            options: [],
            errorHandler: { _, _ in true }
        ) else {
            return 0
        }
        var total: UInt64 = 0
        for case let fileURL as URL in enumerator {
            guard let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                  vals.isSymbolicLink != true,
                  vals.isRegularFile == true,
                  let size = vals.fileSize,
                  size > 0 else {
                continue
            }
            let (sum, overflow) = total.addingReportingOverflow(UInt64(size))
            total = overflow ? UInt64.max : sum
        }
        return total
    }

    /// Compute quota-capped `(totalBytes, freeBytes)` given raw host volume capacity and current
    /// logical usage inside the share.
    ///
    /// Pure function exposed for unit testing of `FPGetVolParms` 32-bit & 64-bit reporting.
    static func applyQuota(
        hostTotal: UInt64,
        hostFree: UInt64,
        usedBytes: UInt64,
        quotaMegabytes: UInt64?
    ) -> (totalBytes: UInt64, freeBytes: UInt64) {
        guard let limit = quotaBytes(forMegabytes: quotaMegabytes) else {
            return (hostTotal, hostFree)
        }
        let effectiveTotal = hostTotal > 0 ? min(limit, hostTotal) : limit
        let quotaRemaining = usedBytes >= effectiveTotal ? 0 : (effectiveTotal - usedBytes)
        let effectiveFree = hostTotal > 0 ? min(quotaRemaining, hostFree) : quotaRemaining
        return (effectiveTotal, effectiveFree)
    }
}

/// Off-cooperative-pool durable filesystem sync helpers for AFP 3.2 `FPSyncDir` (`0x4E`) and
/// `FPSyncFork` (`0x4F`).
///
/// Authoritative references:
/// - *Apple Filing Protocol Reference* (AFP 3.2+, `FPSyncDir` / `FPSyncFork`)
/// - Apple Time Machine Network Interface Specification (requires `F_FULLFSYNC` on macOS
///   to flush drive write caches and prevent `.sparsebundle` corruption on power loss)
/// - Netatalk `etc/afpd/fork.c` (`afp_syncfork`) & `etc/afpd/directory.c` (`afp_syncdir`)
///
/// Dispatches blocking `open`/`fcntl`/`fsync`/`close` syscalls onto a dedicated non-cooperative
/// `DispatchQueue` so Swift's cooperative thread pool is never blocked (verified under
/// `LIBDISPATCH_COOPERATIVE_POOL_STRICT=1`).
enum AFPVolumeDurableSync {
    private static let syncQueue = DispatchQueue(
        label: "com.codebutler.aftertalk.afp.durablesync",
        qos: .userInitiated,
        attributes: .concurrent
    )

    /// Durably commit an open file descriptor to stable storage.
    ///
    /// - Parameters:
    ///   - fd: Open POSIX file descriptor.
    ///   - fullSync: When `true` (`FPSyncFork` / `FPSyncDir`), attempts `fcntl(fd, F_FULLFSYNC)`
    ///     on macOS first and falls back to `fsync(fd)` if the underlying filesystem returns an
    ///     error (e.g. `ENOTSUP` / `EINVAL` on virtual filesystems). On Linux uses `fsync(fd)`.
    static func syncFileDescriptor(_ fd: Int32, fullSync: Bool) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
            syncQueue.async {
                if let err = performSync(fd: fd, fullSync: fullSync) {
                    cont.resume(throwing: err)
                } else {
                    cont.resume(returning: ())
                }
            }
        }
    }

    /// Open a directory at `path` read-only and durably commit its directory entries/metadata
    /// (`FPSyncDir`, `0x4E`).
    static func syncDirectory(at path: String) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
            syncQueue.async {
                let fd = unsafe open(path, O_RDONLY | O_DIRECTORY)
                if fd < 0 {
                    let err = errno
                    if err == ENOENT || err == ENOTDIR {
                        cont.resume(throwing: AFPVolumeError.dirNotFound)
                    } else {
                        cont.resume(throwing: AFPVolumeError(.miscErr, "open dir for sync failed: errno=\(err)"))
                    }
                    return
                }
                defer { close(fd) }
                if let err = performSync(fd: fd, fullSync: true) {
                    cont.resume(throwing: err)
                } else {
                    cont.resume(returning: ())
                }
            }
        }
    }

    private static func performSync(fd: Int32, fullSync: Bool) -> AFPVolumeError? {
        #if canImport(Darwin)
        if fullSync {
            if fcntl(fd, F_FULLFSYNC) == 0 {
                return nil
            }
            // Fall back to fsync() on filesystems that do not support F_FULLFSYNC.
        }
        if fsync(fd) == 0 {
            return nil
        }
        return AFPVolumeError(.miscErr, "fsync failed: errno=\(errno)")
        #elseif canImport(Glibc)
        _ = fullSync
        if fsync(fd) == 0 {
            return nil
        }
        return AFPVolumeError(.miscErr, "fsync failed: errno=\(errno)")
        #else
        _ = (fd, fullSync)
        return nil
        #endif
    }
}

/// Local filesystem volume implementation
public actor LocalFilesystemVolume: AFPServerVolume {
    /// File system calls block, so they run on the volume's own queue.
    private nonisolated let ioExecutor = BlockingIOExecutor(label: "com.codebutler.aftertalk.volume.io")
    public nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe ioExecutor.asUnownedSerialExecutor() }

    private let logger = Logger(label: "com.codebutler.aftertalk.volume")

    private nonisolated let metadata: LocalVolumeMetadataBox
    private nonisolated let quotaTracker: VolumeQuotaTracker
    public nonisolated var name: String { metadata.name }
    public nonisolated let volumeID: UInt16
    public nonisolated let rootPath: URL
    public nonisolated var isReadOnly: Bool { metadata.isReadOnly }
    public nonisolated var isTimeMachineTarget: Bool { metadata.isTimeMachineTarget }
    public nonisolated var quotaMegabytes: UInt64? { metadata.quotaMegabytes }
    public nonisolated var legacyVolumeSizeCap: AFPLegacyVolumeSizeCap { metadata.legacyVolumeSizeCap }
    public nonisolated var autoRestoreTypeCreator: Bool { metadata.autoRestoreTypeCreator }
    public nonisolated let macEncoding: MacScriptEncoding
    public nonisolated let unicodeNormalization: AFPUnicodeNormalization
    /// When `true`, synthesizes HFS FinderInfo type `'dimg'` (`0x64696D67`) / creator `'ddsk'` (`0x6464736B`)
    /// for `.img`/`.dmg`/`.dsk`/`.smi` files that lack persisted FinderInfo.
    ///
    /// Required for Classic Mac OS 9 NetBoot `.LANDisk` (`LANDisk_922.pef` `.OpenImageFile @ 0x10001f08`,
    /// `.afp_get_filetype @ 0x1000318c`), which calls `FPGetForkParms` (`0x0E`, bitmap `0x0020`) on both
    /// the shared system `.img` and per-client shadow `.img` and aborts mount (`return -1`) if the HFS
    /// File Type is not `'dimg'`.
    public nonisolated let synthesizeDiskImageFinderInfo: Bool

    // Node ID tracking (keyed by the exact host path, ``pathKey(_:)``)
    private var pathToNodeID: [[UInt8]: UInt32] = [:]
    private var nodeIDToPath: [UInt32: String] = [:]
    /// The ID last given to an entry of a folder under a name, whatever its case (``siblingKey(_:)``).
    /// Finds an entry again whose spelling changed (``settled(_:)``).
    private var siblingIDs: [[UInt8]: UInt32] = [:]
    /// In-memory cache of 32-byte Classic Mac HFS FinderInfo set via `FPSetFileDirParms` (`0x23`),
    /// `FPSetFileParms` (`0x1E`), or `FPSetDirParms` (`0x1D`), keyed by path.
    /// Also kept on disk (``persistFinderInfo(_:isDirectory:resolvedURL:relativePath:)``).
    private var finderInfoCache: [[UInt8]: Data] = [:]
    /// Cached Fix-a-Fork auto-detected HFS Type/Creator keyed by path and validated
    /// against `(modificationDate, dataForkLength)` so repeated directory enumerations avoid
    /// redundant header reads.
    private var fixAForkCache: [[UInt8]: (modDate: UInt32, size: Int64, restored: (type: Utilities.FourCharCode, creator: Utilities.FourCharCode)?)] = [:]
    /// In-memory cache of 6-byte ProDOS Info (bit 13 `0x2000`; *Inside AppleTalk* p. 13-18)
    /// for Apple IIgs GS/OS clients, keyed by path.
    private var proDOSInfoCache: [[UInt8]: AFPProDOSInfo] = [:]
    /// In-memory cache of AFP file/directory attribute bits (bit 0 `0x0001`; *Inside AppleTalk* pp. 13-17, 13-20–13-21)
    /// set via `FPSetFileParms`/`FPSetDirParms`/`FPSetFileDirParms`, keyed by path.
    private var attributesCache: [[UInt8]: UInt16] = [:]
    /// In-memory cache of AFP Backup Dates (bit 4 `0x0010`; *Inside AppleTalk* p. 13-22)
    /// set via `FPSetFileParms`/`FPSetDirParms`/`FPSetFileDirParms`, keyed by path.
    private var backupDateCache: [[UInt8]: UInt32] = [:]
    /// Creation dates set by clients (bit 2 `0x0004`; *Inside AppleTalk, 2nd Ed.* Ch. 13 p. 13-22),
    /// keyed by path. Only macOS lets a file's creation date be set, so elsewhere it is kept
    /// here and reported instead of the host's. Always empty on macOS.
    private var creationDateCache: [[UInt8]: UInt32] = [:]
    /// Monotonic counter incremented on every catalog mutation so `FPCatSearch` / `FPCatSearchExt`
    /// detects stale `CatPosition` cursors and returns `kFPCatalogChanged` (`-5037`).
    private var catalogMutationCount: UInt64 = 0
    /// The ID the next new file or folder gets (0 to 2 are reserved, *Inside AppleTalk, 2nd Ed.*
    /// Ch. 13 p. 13-15).
    private var nextNodeID: UInt32 = 3
    /// What each ID stands for on the host. Kept only while there is a store.
    private var identities: [UInt32: AFPHostIdentity] = [:]
    /// Where the IDs, attributes, dates, ProDOS info and Desktop database are saved; nil
    /// keeps them in memory only.
    private var stateStore: AFPVolumeStateStore?
    /// Set when the store directory lies inside this folder.
    private var storeGuard: AFPStoreGuard?
    /// Files and folders of this computer that clients never see, as far as they are in this folder.
    private let privatePaths: AFPPrivatePaths
    /// A save is scheduled (``stateChanged()``).
    private var savePending = false
    /// The pause between a change and saving it, so a burst of changes is written once. Grows
    /// with the time a save takes, up to half a minute, so that saving a large share takes little
    /// of a busy server's time.
    private var saveDelay = LocalFilesystemVolume.minimumSaveDelay
    private static let minimumSaveDelay: Duration = .seconds(2)
    private nonisolated let desktop = InMemoryDesktopDatabase()
    /// This volume's Desktop database (*Inside AppleTalk, 2nd Ed.* Ch. 13 p. 13-37).
    public nonisolated var desktopDatabase: (any AFPDesktopDatabase)? { desktop }

    public init(
        name: String,
        volumeID: UInt16,
        rootPath: URL,
        readOnly: Bool = false,
        synthesizeDiskImageFinderInfo: Bool = false,
        isTimeMachineTarget: Bool = false,
        quotaMegabytes: UInt64? = nil,
        legacyVolumeSizeCap: AFPLegacyVolumeSizeCap = .none,
        macEncoding: MacScriptEncoding = .macRoman,
        unicodeNormalization: AFPUnicodeNormalization = .nfc,
        autoRestoreTypeCreator: Bool = false,
        privatePaths: [String] = []
    ) {
        self.privatePaths = AFPPrivatePaths(privatePaths, root: rootPath)
        self.metadata = LocalVolumeMetadataBox(
            name: name,
            isReadOnly: readOnly,
            isTimeMachineTarget: isTimeMachineTarget,
            quotaMegabytes: quotaMegabytes,
            legacyVolumeSizeCap: legacyVolumeSizeCap,
            autoRestoreTypeCreator: autoRestoreTypeCreator
        )
        self.quotaTracker = VolumeQuotaTracker(rootPath: rootPath, quotaMegabytes: quotaMegabytes)
        self.volumeID = volumeID
        self.rootPath = rootPath
        self.macEncoding = macEncoding
        self.unicodeNormalization = unicodeNormalization
        self.synthesizeDiskImageFinderInfo = synthesizeDiskImageFinderInfo

        // Root directory is always nodeID 2
        pathToNodeID[Self.pathKey("")] = 2
        nodeIDToPath[2] = ""
    }

    /// Update live volume metadata (`name` and/or `isReadOnly`) while the server is running.
    ///
    /// Updating `isReadOnly` here in addition to ``AFPServerSharedState`` ensures that
    /// toggling from read-only (`true`) to read-write (`false`) takes effect inside
    /// `LocalFilesystemVolume`'s write guards and `getVolumeInfo()` `ReadOnly` attribute bit
    /// (*Inside AppleTalk, 2nd Ed.* Ch. 13 p. 13-102, bit 0 `0x0001`).
    public nonisolated func updateMetadata(name: String? = nil, isReadOnly: Bool? = nil) {
        if let name { metadata.name = name }
        if let isReadOnly { metadata.isReadOnly = isReadOnly }
    }

    public nonisolated func updateVolumeMetadata(name: String?, isReadOnly: Bool?) {
        updateMetadata(name: name, isReadOnly: isReadOnly)
    }

    public nonisolated func updateTimeMachineMetadata(
        isTimeMachineTarget: Bool?,
        quotaMegabytes: UInt64??
    ) {
        if let isTimeMachineTarget {
            metadata.isTimeMachineTarget = isTimeMachineTarget
        }
        if let quotaMegabytes {
            metadata.quotaMegabytes = quotaMegabytes
            quotaTracker.setQuotaMegabytes(quotaMegabytes)
        }
    }

    public nonisolated func updateQuirkGuardMetadata(
        legacyVolumeSizeCap: AFPLegacyVolumeSizeCap?,
        autoRestoreTypeCreator: Bool?
    ) {
        if let legacyVolumeSizeCap {
            metadata.legacyVolumeSizeCap = legacyVolumeSizeCap
        }
        if let autoRestoreTypeCreator {
            metadata.autoRestoreTypeCreator = autoRestoreTypeCreator
        }
    }

    public func catalogModificationStamp() async -> UInt64 {
        catalogMutationCount
    }

    // MARK: - Saved State

    /// Loads the folder's store and keeps it up to date from now on (``AFPVolumeStateStore``).
    ///
    /// An entry whose file is gone is dropped. An entry whose file is another one than before
    /// (``AFPHostIdentity``) keeps its settings but gets a new ID, because a client may still use
    /// the old ID for the old file. If the store cannot be used, the folder is served from memory,
    /// numbered from a random place for the same reason.
    public func openStateStore(in directory: URL) async {
        guard stateStore == nil else { return }
        // Also when this folder's own store cannot be used: those of other folders are there too.
        defer { storeGuard = AFPStoreGuard(root: rootPath, directory: directory) }
        let store: AFPVolumeStateStore, contents: AFPVolumeStateStore.Contents
        do {
            (store, contents) = try AFPVolumeStateStore.open(root: rootPath, directory: directory)
        } catch {
            logger.warning("Volume '\(name)': file IDs, comments and attributes will be lost when the server stops: \(error)")
            nextNodeID = AFPVolumeStateStore.freshStart()
            return
        }
        for problem in contents.problems { logger.warning("Volume '\(name)': \(problem)") }

        stateStore = store
        nextNodeID = contents.nextID
        pathToNodeID = [pathKey(""): 2]
        nodeIDToPath = [2: ""]
        siblingIDs = [:]
        identities = [:]
        (attributesCache, backupDateCache, creationDateCache, proDOSInfoCache) = ([:], [:], [:], [:])
        var desktopContents = contents.desktop
        var renumbered: [UInt32: UInt32] = [:]
        for node in contents.nodes {
            let key = pathKey(node.path)
            var nodeID = node.nodeID
            if nodeID != 2 {
                guard pathToNodeID[key] == nil, let found = AFPHostIdentity(path: hostPath(node.path)),
                      found.kind == node.identity.kind else { continue }
                // Without a creation time an inode number may have been given to another file, so
                // it is trusted only when the store was up to date at the last stop.
                if found != node.identity || (found.created == 0 && !contents.stoppedCleanly) {
                    guard let fresh = try? issueNodeID() else { continue }
                    renumbered[nodeID] = fresh
                    nodeID = fresh
                }
                identities[nodeID] = found
                pathToNodeID[key] = nodeID
                nodeIDToPath[nodeID] = node.path
                siblingIDs[siblingKey(node.path)] = nodeID
            }
            attributesCache[key] = node.attributes
            backupDateCache[key] = node.backupDate
            creationDateCache[key] = node.creationDate
            proDOSInfoCache[key] = node.proDOSInfo.flatMap { AFPProDOSInfo(wireData: $0) }
        }
        desktopContents.comments = [:]
        for (nodeID, comment) in contents.desktop.comments {
            let current = renumbered[nodeID] ?? nodeID
            if nodeIDToPath[current] != nil { desktopContents.comments[current] = comment }
        }
        desktopContents.appls = contents.desktop.appls.compactMap { creator, mapping in
            var mapping = mapping
            mapping.directoryID = renumbered[mapping.directoryID] ?? mapping.directoryID
            return nodeIDToPath[mapping.directoryID] == nil ? nil : (creator, mapping)
        }
        if !renumbered.isEmpty || nodeIDToPath.count < contents.nodes.count { stateChanged() }
        logger.debug("Volume '\(name)': \(nodeIDToPath.count - 1) of \(contents.nodes.count) saved items restored, \(renumbered.count) with a new ID")
        await desktop.restore(desktopContents) { [weak self] in
            Task { [weak self] in await self?.stateChanged() }
        }
    }

    /// Saves what is unsaved and lets another server have the store.
    public func closeStateStore() async {
        let desktopContents = await desktop.contents()
        guard let store = stateStore else { return }
        // Taken before the write ends: a request that is still running must not get an ID the
        // next server will issue.
        stateStore = nil
        let next = nextNodeID
        nextNodeID = AFPVolumeStateStore.freshStart()
        do {
            try await store.finish(savedState(desktopContents), next: next)
        } catch {
            logger.error("Volume '\(name)': file IDs, comments and attributes could not be saved: \(error)")
        }
    }

    /// Schedules a save of changed state.
    private func stateChanged() {
        guard stateStore != nil, !savePending else { return }
        savePending = true
        let delay = saveDelay
        Task { [weak self] in
            try? await Task.sleep(for: delay)
            await self?.saveState()
        }
    }

    /// Writes the state now. Called after a pause (``stateChanged()``).
    func saveState() async {
        // Cleared first: a change made from here on needs a save of its own.
        savePending = false
        let desktopContents = await desktop.contents()
        guard let store = stateStore else { return }
        do {
            let elapsed = try await store.write(savedState(desktopContents))
            saveDelay = min(max(Self.minimumSaveDelay, elapsed * 20), .seconds(30))
        } catch {
            logger.error("Volume '\(name)': file IDs, comments and attributes could not be saved, trying again in a minute: \(error)")
            saveDelay = .seconds(60)
            stateChanged()
        }
    }

    private func savedState(_ desktop: AFPDesktopContents) -> AFPVolumeState {
        AFPVolumeState(
            nodeIDs: pathToNodeID, paths: nodeIDToPath, identities: identities, attributes: attributesCache,
            backupDates: backupDateCache, creationDates: creationDateCache, proDOSInfo: proDOSInfoCache, desktop: desktop
        )
    }

    /// The host path behind a volume-relative one, without resolving links (``AFPHostIdentity``
    /// describes the entry itself). Only for looking, never for opening: see ``contained(_:)``.
    private func hostPath(_ relativePath: String) -> String {
        (stateStore?.rootPath ?? rootPath.path) + "/" + relativePath
    }

    /// An ID that was never issued before, on disk first when the block runs out.
    ///
    /// *Inside AppleTalk, 2nd Ed.* Ch. 13 p. 13-15: a Directory ID is unique within the volume.
    private func issueNodeID() throws -> UInt32 {
        if let store = stateStore, nextNodeID >= store.reservedEnd {
            do {
                try store.reserve(upTo: nextNodeID + AFPVolumeStateStore.reservationBlock)
            } catch {
                // IDs that are not on record would be issued again after a restart. A random
                // place will not be.
                logger.error("Volume '\(name)': file IDs, comments and attributes are no longer saved: \(error)")
                stateStore = nil
                nextNodeID = AFPVolumeStateStore.freshStart()
            }
        }
        while nodeIDToPath[nextNodeID] != nil { nextNodeID += 1 }
        guard nextNodeID < AFPVolumeStateStore.maxNodeID else { throw AFPVolumeError(.miscErr, "out of file IDs") }
        defer { nextNodeID += 1 }
        return nextNodeID
    }

    /// Drops everything known about the object at `relativePath` and all below it, which is gone
    /// or about to be replaced. Its IDs are never issued again. Returns them.
    @discardableResult
    private func forgetSubtree(_ relativePath: String) -> Set<UInt32> {
        let key = pathKey(relativePath)
        guard !key.isEmpty else { return [] }
        // Keys separate path components with 0x00, so a prefix match is a subtree match.
        let below = key + [0]
        func drop<Value>(_ cache: inout [[UInt8]: Value]) {
            guard !cache.isEmpty else { return }
            cache[key] = nil
            for child in cache.keys.filter({ $0.starts(with: below) }) { cache[child] = nil }
        }
        let gone = Set(pathToNodeID.lazy.filter { $0.key == key || $0.key.starts(with: below) }.map(\.value))
        forgetSibling(relativePath)
        for child in siblingIDs.keys.filter({ $0.starts(with: below) }) { siblingIDs[child] = nil }
        for nodeID in gone {
            nodeIDToPath[nodeID] = nil
            identities[nodeID] = nil
        }
        drop(&pathToNodeID)
        drop(&finderInfoCache)
        drop(&fixAForkCache)
        drop(&proDOSInfoCache)
        drop(&attributesCache)
        drop(&backupDateCache)
        drop(&creationDateCache)
        stateChanged()
        return gone
    }

    /// Drops the ``siblingIDs`` entry of an object, unless it belongs to one with another case.
    private func forgetSibling(_ relativePath: String) {
        let sibling = siblingKey(relativePath)
        if siblingIDs[sibling] == pathToNodeID[pathKey(relativePath)] { siblingIDs[sibling] = nil }
    }

    public func getVolumeInfo() async throws -> VolumeInfo {
        var info = VolumeInfo()

        do {
            let resourceValues = try rootPath.resourceValues(forKeys: [
                .volumeTotalCapacityKey,
                .volumeAvailableCapacityKey,
                .volumeCreationDateKey
            ])

            let hostTotal = UInt64(max(0, resourceValues.volumeTotalCapacity ?? 0))
            let hostFree = UInt64(max(0, resourceValues.volumeAvailableCapacity ?? 0))

            if let quotaMB = metadata.quotaMegabytes {
                let used = quotaTracker.usedBytes()
                let capped = VolumeQuotaTracker.applyQuota(
                    hostTotal: hostTotal,
                    hostFree: hostFree,
                    usedBytes: used,
                    quotaMegabytes: quotaMB
                )
                info.totalBytes = capped.totalBytes
                info.freeBytes = capped.freeBytes
            } else {
                info.totalBytes = hostTotal
                info.freeBytes = hostFree
                info.isWholeHostDisk = true
            }

            if let created = resourceValues.volumeCreationDate {
                info.creationDate = afpTimestamp(from: created)
            }

            info.modificationDate = afpTimestamp(from: Date())

            if isReadOnly {
                info.attributes |= AFPVolumeAttributes.readOnly
            }
        } catch {
            logger.error("Failed to get volume info: \(error)")
            throw AFPVolumeError(.miscErr, "volume info: \(error)")
        }

        return info
    }

    /// Durably flush the volume root directory (`FPFlush`, *Inside AppleTalk* Ch. 13 p. 13-77).
    public func flush() async throws {
        try await syncDirectory(directoryID: 2)
    }

    /// Durably commit directory entries and metadata for `directoryID` to stable storage
    /// (`FPSyncDir` `0x4E`, *Apple Filing Protocol Reference* AFP 3.2+).
    public func syncDirectory(directoryID: UInt32) async throws {
        guard let relativePath = nodeIDToPath[directoryID] else {
            throw AFPVolumeError.dirNotFound
        }
        let fullPath = try contained(relativePath)
        var isDir: ObjCBool = false
        guard unsafe FileManager.default.fileExists(atPath: fullPath.path, isDirectory: &isDir),
              isDir.boolValue else {
            throw AFPVolumeError.dirNotFound
        }
        try await AFPVolumeDurableSync.syncDirectory(at: fullPath.path)
    }

    public func enumerate(directoryID: UInt32, path: String) async throws -> [ServerFileInfo] {
        // Inside AppleTalk p. 13-74: for FPEnumerate a missing directory is DirNotFound.
        guard nodeIDToPath[directoryID] != nil else { throw AFPVolumeError.dirNotFound }
        let dirPath = try resolveExistingPath(directoryID: directoryID, path: path)
        let fullPath = try contained(dirPath)

        // Inside AppleTalk, 2nd Ed., Ch. 13, FPEnumerate, pp. 13-73–13-74:
        // Return kFPDirNotFound (-5007) if the path does not exist, and
        // kFPObjectTypeErr (-5025) if it points to a file rather than a directory.
        var isDir: ObjCBool = false
        guard unsafe FileManager.default.fileExists(atPath: fullPath.path, isDirectory: &isDir) else {
            throw AFPVolumeError.dirNotFound
        }
        guard isDir.boolValue else {
            throw AFPVolumeError(.objectTypeErr, "Cannot enumerate a file")
        }

        let contents: [URL]
        do {
            // On Linux, a directory reached through a link lists as empty unless it is resolved
            // first. `contained` has checked that the target is inside the share.
            contents = try FileManager.default.contentsOfDirectory(
                at: fullPath.resolvingSymlinksInPath(),
                includingPropertiesForKeys: [
                    .isDirectoryKey, .fileSizeKey, .creationDateKey,
                    .contentModificationDateKey
                ]
            )
        } catch {
            throw AFPVolumeError(hostError: error, "Failed to enumerate")
        }

        // Get parent nodeID
        let parentNodeID = try getOrCreateNodeID(for: dirPath)
        let isShadowed = shadowCheck(contents.lazy.map(\.lastPathComponent))

        return contents.compactMap { url -> ServerFileInfo? in
            // Skip hidden files starting with .
            let fileName = url.lastPathComponent
            if AFPHostName.isHidden(fileName) { return nil }
            if isShadowed(fileName) { return nil }
            // A link leading out of the share is not listed.
            guard (try? contained(join(dirPath, fileName))) != nil else { return nil }

            // An entry removed on the host since the directory was read is left out, rather than
            // failing the whole listing.
            do {
                return try buildFileInfo(for: url, parentID: parentNodeID, basePath: dirPath)
            } catch {
                logger.debug("enumerate: skipping '\(fileName)': \(error)")
                return nil
            }
        }
    }

    public func getFileDirParams(directoryID: UInt32, path: String) async throws -> ServerFileInfo {
        let relativePath = try resolveExistingPath(directoryID: directoryID, path: path)
        logger.debug("Volume.getFileDirParams: dirID=\(directoryID) path='\(path)' -> relativePath='\(relativePath)'")

        // Root directory check: empty path, or path equals volume name under active Mac script folding
        // (Mac OS 7 sometimes passes the volume name as the path to query root; ASIP 6.2.0 s1[0x2904c])
        // Only under directory ID 2, and only when no real child has that name.
        let isRoot = try relativePath.isEmpty
            || (directoryID == 2 && macEncoding.equal(path, name)
                && !FileManager.default.fileExists(atPath: contained(relativePath).path))

        if isRoot {
            // Root directory
            var info = ServerFileInfo()
            info.nodeID = 2
            info.parentDirectoryID = 1  // Parent of root is 1 (volume)
            info.isDirectory = true
            info.name = name
            let rootKey = pathKey("")
            info.attributes = attributesCache[rootKey] ?? 0
            info.backupDate = backupDateCache[rootKey] ?? 0x8000_0000
            info.proDOSInfo = (proDOSInfoCache[rootKey] ?? AFPProDOSInfo.defaultDirectory).wireData
            let resolvedRoot = rootPath.resolvingSymlinksInPath()
            let dates = try? resolvedRoot.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
            let created = dates?.creationDate, modified = dates?.contentModificationDate
            info.creationDate = creationDateCache[rootKey]
                ?? afpTimestamp(from: Self.creationDate(of: resolvedRoot) ?? created ?? Date())
            info.modificationDate = afpTimestamp(from: modified ?? Date())
            info.unixMode = Self.unixMode(of: resolvedRoot)
            if let finderInfo = finderInfo(at: rootKey, resolvedURL: resolvedRoot, relativePath: "") {
                info.finderInfo = finderInfo
            }
            // The System 7.5 Finder trusts this count when a whole volume is dragged to another
            // disk: with 0 it makes an empty folder and never asks for the contents.
            info.offspringCount = offspringCount(ofDirectoryAt: rootPath, relativePath: "")
            logger.debug("getFileDirParams: returning root directory info")
            return info
        }

        let fullPath = try contained(relativePath)
        logger.debug("getFileDirParams: checking path \(fullPath.path)")

        guard FileManager.default.fileExists(atPath: fullPath.path) else {
            logger.error("getFileDirParams: path not found: \(fullPath.path)")
            throw AFPVolumeError.objectNotFound
        }

        let parentPath = Self.parentPath(relativePath)
        let parentNodeID = try getOrCreateNodeID(for: parentPath)

        return try buildFileInfo(for: fullPath, parentID: parentNodeID, basePath: parentPath)
    }

    public func createFile(directoryID: UInt32, name: String) async throws {
        if isReadOnly { throw AFPVolumeError.volLocked }

        let hostLeaf = try hostElement(name)
        guard let dirPath = nodeIDToPath[directoryID] else { throw AFPVolumeError.objectNotFound }
        let fullPath = try contained(join(dirPath, hostLeaf))

        if try FileManager.default.fileExists(atPath: fullPath.path) || findMatchingChild(in: dirPath, macName: name) != nil {
            throw AFPVolumeError.objectExists
        }

        try removeOrphanSidecar(join(dirPath, hostLeaf))
        // `FileManager.createFile` does not say why it failed.
        let descriptor = unsafe open(fullPath.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o666)
        guard descriptor >= 0 else { throw AFPVolumeError(hostErrno: errno, "Failed to create file") }
        close(descriptor)
        await forgetReplaced(join(dirPath, hostLeaf))

        catalogMutationCount &+= 1
        logger.debug("Created file: \(fullPath.path)")
    }

    public func createDirectory(directoryID: UInt32, name: String) async throws -> UInt32 {
        if isReadOnly { throw AFPVolumeError.volLocked }

        let hostLeaf = try hostElement(name)
        guard let dirPath = nodeIDToPath[directoryID] else { throw AFPVolumeError.objectNotFound }
        let fullPath = try contained(join(dirPath, hostLeaf))

        if try FileManager.default.fileExists(atPath: fullPath.path) || findMatchingChild(in: dirPath, macName: name) != nil {
            throw AFPVolumeError.objectExists
        }

        try removeOrphanSidecar(join(dirPath, hostLeaf))
        do {
            try FileManager.default.createDirectory(at: fullPath, withIntermediateDirectories: false)
        } catch {
            throw AFPVolumeError(hostError: error, "Failed to create directory")
        }
        await forgetReplaced(join(dirPath, hostLeaf))

        let relativePath = dirPath.isEmpty ? hostLeaf : dirPath + "/" + hostLeaf
        let nodeID = try getOrCreateNodeID(for: relativePath)

        catalogMutationCount &+= 1
        logger.debug("Created directory: \(fullPath.path) nodeID=\(nodeID)")
        return nodeID
    }

    public func delete(directoryID: UInt32, path: String) async throws {
        if isReadOnly { throw AFPVolumeError.volLocked }

        let relativePath = try resolveExistingPath(directoryID: directoryID, path: path)
        guard !relativePath.isEmpty else { throw AFPVolumeError.accessDenied }
        let fullPath = try contained(relativePath)
        try refuseMovingStore(fullPath)

        // Check if path exists and whether it is a non-empty directory
        var isDir: ObjCBool = false
        guard unsafe FileManager.default.fileExists(atPath: fullPath.path, isDirectory: &isDir) else {
            throw AFPVolumeError.objectNotFound
        }
        // A link is removed itself, never its target.
        let isLink = (try? FileManager.default.destinationOfSymbolicLink(atPath: fullPath.path)) != nil
        let isDirectory = isDir.boolValue && !isLink
        // Host housekeeping a Mac user cannot see: AppleDouble files whose file is gone, and the
        // macOS Finder's view settings. Anything else hidden still makes the folder not empty.
        var leftovers: [URL] = []
        if isDirectory {
            let contents = Set((try? FileManager.default.contentsOfDirectory(atPath: fullPath.path)) ?? [])
            for entry in contents {
                let url = fullPath.appendingPathComponent(entry)
                var isFolder: ObjCBool = false
                guard entry == ".DS_Store" || (entry.utf8.starts(with: "._".utf8)
                    && !contents.contains(String(Substring(entry.utf8.dropFirst(2))))),
                    // A folder with such a name may hold anything.
                    unsafe !FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) || !isFolder.boolValue
                else { throw AFPVolumeError.dirNotEmpty }
                leftovers.append(url)
            }
        }

        let key = pathKey(relativePath)
        // Inside AppleTalk pp. 13-71: enforce DeleteInhibit (0x0100) with kFPObjectLocked (-5032)
        // (remapped to kFPAccessDenied -5000 by AFPSessionHandler on AFP 1.1 sessions).
        if let attrs = attributesCache[key], (attrs & 0x0100) != 0 {
            throw AFPVolumeError(.objectLocked, "DeleteInhibit set")
        }

        let removedFileSize: UInt64 = (!isDirectory)
            ? UInt64(max(0, (try? FileManager.default.attributesOfItem(atPath: fullPath.path)[.size] as? Int64) ?? 0))
            : 0

        do {
            if isDirectory {
                for leftover in leftovers { try FileManager.default.removeItem(at: leftover) }
                // rmdir(2), not a recursive removal: something the host put in the folder since
                // it was checked must survive.
                guard unsafe rmdir(fullPath.path) == 0 else {
                    if errno == ENOTEMPTY || errno == EEXIST { throw AFPVolumeError.dirNotEmpty }
                    throw AFPVolumeError(hostErrno: errno, "rmdir")
                }
            } else {
                try FileManager.default.removeItem(at: fullPath)
            }
        } catch let error as AFPVolumeError {
            throw error
        } catch {
            throw AFPVolumeError(hostError: error, "Failed to delete")
        }

        if isDirectory {
            quotaTracker.markDirty()
        } else if removedFileSize > 0 {
            quotaTracker.recordShrink(removedFileSize)
        }

        // Remove the AppleDouble sidecar alongside a deleted file or folder.
        if let sidecarURL = try? sidecar(relativePath),
           FileManager.default.fileExists(atPath: sidecarURL.path) {
            let sidecarSize = UInt64(max(0, (try? FileManager.default.attributesOfItem(atPath: sidecarURL.path)[.size] as? Int64) ?? 0))
            try? FileManager.default.removeItem(at: sidecarURL)
            if sidecarSize > 0 {
                quotaTracker.recordShrink(sidecarSize)
            }
        }

        // The IDs, attributes and comments go with the object.
        let gone = isDirectory ? forgetSubtree(relativePath) : forgetFile(relativePath)
        await desktop.forget(nodeIDs: gone)
        catalogMutationCount &+= 1

        logger.debug("Deleted: \(fullPath.path)")
    }

    public func rename(directoryID: UInt32, oldPath: String, newName: String) async throws {
        if isReadOnly { throw AFPVolumeError.volLocked }

        let newHostLeaf = try hostElement(newName)
        let relativePath = try resolveExistingPath(directoryID: directoryID, path: oldPath)
        guard !relativePath.isEmpty else { throw AFPVolumeError(.cantRename) }
        let parentRelativePath = Self.parentPath(relativePath)
        let srcPath = try contained(relativePath)
        try refuseMovingStore(srcPath)
        let dstPath = try contained(join(parentRelativePath, newHostLeaf))

        guard FileManager.default.fileExists(atPath: srcPath.path) else {
            throw AFPVolumeError.objectNotFound
        }

        // Allow case-only rename of the same item, but reject colliding with a different entry
        let isSameEntry = macEncoding.equal(
            AFPHostName.macName(Self.leaf(relativePath)),
            newName
        )
        if !isSameEntry {
            if try FileManager.default.fileExists(atPath: dstPath.path)
                || findMatchingChild(in: parentRelativePath, macName: newName) != nil {
                throw AFPVolumeError.objectExists
            }
        } else if srcPath.path.utf8.elementsEqual(dstPath.path.utf8)
            || areSeparateEntries(relativePath, join(parentRelativePath, newHostLeaf)) {
            throw AFPVolumeError.objectExists
        }

        // Inside AppleTalk pp. 13-130: enforce RenameInhibit (0x0080) with kFPObjectLocked (-5032)
        // (remapped to kFPAccessDenied -5000 by AFPSessionHandler on AFP 1.1 sessions).
        let oldKey = pathKey(relativePath)
        if let attrs = attributesCache[oldKey], (attrs & 0x0080) != 0 {
            throw AFPVolumeError(.objectLocked, "RenameInhibit set")
        }

        let newRelative = join(parentRelativePath, newHostLeaf)
        try moveWithSidecar(from: relativePath, to: newRelative)
        let replaced = remapSubtree(from: relativePath, to: newRelative)
        catalogMutationCount &+= 1
        await desktop.forget(nodeIDs: replaced)

        logger.debug("Renamed: \(srcPath.path) -> \(dstPath.path)")
    }

    public func move(directoryID: UInt32, path: String, to destinationID: UInt32, newName: String?) async throws {
        if isReadOnly { throw AFPVolumeError.volLocked }
        let relativePath = try resolveExistingPath(directoryID: directoryID, path: path)
        guard !relativePath.isEmpty, FileManager.default.fileExists(atPath: try contained(relativePath).path) else {
            throw AFPVolumeError.objectNotFound
        }
        guard let destinationDir = nodeIDToPath[destinationID] else { throw AFPVolumeError.objectNotFound }
        try refuseMovingStore(contained(relativePath))

        // Netatalk #3574: On AFP 2.x drag-moves of a >31-char host file or folder, Classic Finder
        // sends `FPMoveAndRename` with `newName` equal to the CNID-mangled `foo#CNID.ext` name
        // it originally saw. Detect a move-without-rename and preserve the full host filename!
        let sourceNodeID = try getOrCreateNodeID(for: relativePath)
        let sourceHostLeaf = Self.leaf(relativePath)
        let sourceHostMacName = AFPHostName.macName(sourceHostLeaf)
        let preserveOriginalName = AFPLongNameMangler.isMangledMoveWithoutRename(
            sourceHostMacName: sourceHostMacName,
            sourceNodeID: sourceNodeID,
            clientSourceName: path,
            clientNewName: newName,
            encoding: macEncoding
        )

        let name: String
        let targetMacName: String
        if preserveOriginalName {
            name = sourceHostLeaf
            targetMacName = sourceHostMacName
        } else {
            guard let explicitNewName = newName else { throw AFPVolumeError(.paramErr) }
            name = try hostElement(explicitNewName)
            targetMacName = explicitNewName
        }

        let newPath = destinationDir.isEmpty ? name : destinationDir + "/" + name
        // A directory cannot move into itself or one of its descendants.
        if Self.isInside(destinationDir, relativePath) {
            throw AFPVolumeError(.cantMove)
        }
        if newPath.utf8.elementsEqual(relativePath.utf8) { return }
        let destination = try contained(newPath)
        // A change of case in the same folder finds the item itself.
        let isSameEntry = destinationDir.utf8.elementsEqual(Self.parentPath(relativePath).utf8)
            && macEncoding.equal(targetMacName, sourceHostMacName)
            && !areSeparateEntries(relativePath, newPath)
        if try !isSameEntry && (FileManager.default.fileExists(atPath: destination.path)
            || findMatchingChild(in: destinationDir, macName: targetMacName) != nil) {
            throw AFPVolumeError.objectExists
        }
        // RenameInhibit (0x0080) protects a file's name and also a directory's place
        // (*Inside AppleTalk, 2nd Ed.*, Ch. 13, FPMoveAndRename).
        var isDirectory: ObjCBool = false
        _ = unsafe FileManager.default.fileExists(atPath: try contained(relativePath).path, isDirectory: &isDirectory)
        if let attributes = attributesCache[pathKey(relativePath)], attributes & 0x0080 != 0,
           isDirectory.boolValue || name != sourceHostLeaf {
            throw AFPVolumeError(.objectLocked, "RenameInhibit set")
        }
        try moveWithSidecar(from: relativePath, to: newPath)
        let replaced = remapSubtree(from: relativePath, to: newPath)
        catalogMutationCount &+= 1
        await desktop.forget(nodeIDs: replaced)
    }

    /// Remove the AppleDouble file of an object that a host program deleted. A new object of that name
    /// must not get the old one's resource fork, Type and Creator. A host folder that happens to have
    /// that name is none of ours, and of a symbolic link only the link itself goes.
    private func removeOrphanSidecar(_ relativePath: String) throws {
        let url = try sidecar(relativePath)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let type = attributes[.type] as? FileAttributeType, type != .typeDirectory else { return }
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            throw AFPVolumeError(hostError: error, "Failed to remove an old resource fork")
        }
        guard type == .typeRegular else { return }
        quotaTracker.recordShrink(UInt64(max(0, attributes[.size] as? Int64 ?? 0)))
    }

    /// Rename a file or folder on the host together with its AppleDouble sidecar. If the sidecar
    /// cannot follow, the item is put back and the call fails: a file must not silently lose its
    /// resource fork and FinderInfo.
    private func moveWithSidecar(from relativePath: String, to newRelative: String) throws {
        let manager = FileManager.default
        let source = try contained(relativePath), destination = try contained(newRelative)
        let sourceFork = try sidecar(relativePath), destinationFork = try sidecar(newRelative)
        do {
            try manager.moveItem(at: source, to: destination)
        } catch {
            throw AFPVolumeError(hostError: error, "Failed to move")
        }
        guard manager.fileExists(atPath: sourceFork.path) else { return }
        do {
            // A sidecar already at the new name belongs to no file (the name was free).
            // With only the case changed, it can be the source itself.
            if let there = AFPHostIdentity(path: destinationFork.path),
               there != AFPHostIdentity(path: sourceFork.path) {
                try manager.removeItem(at: destinationFork)
            }
            try manager.moveItem(at: sourceFork, to: destinationFork)
        } catch {
            try? manager.moveItem(at: destination, to: source)
            throw AFPVolumeError(hostError: error, "Failed to move the resource fork")
        }
    }

    /// Node IDs and cached metadata follow a renamed or moved object and everything under it, so
    /// the directory IDs clients hold stay valid (*Inside AppleTalk, 2nd Ed.* Ch. 13 p. 13-16: a
    /// Directory ID identifies the directory, not its path).
    ///
    /// Returns the IDs of something the host removed from the new place earlier: those must not
    /// come to mean the object that is there now.
    private func remapSubtree(from relativePath: String, to newRelative: String) -> Set<UInt32> {
        let oldKey = pathKey(relativePath), newKey = pathKey(newRelative)
        var replaced = oldKey != newKey && pathToNodeID[newKey] != nil ? forgetSubtree(newRelative) : []
        let nodeID = pathToNodeID[oldKey]
        if let other = siblingIDs[siblingKey(newRelative)], other != nodeID, let otherPath = nodeIDToPath[other],
           AFPHostIdentity(path: hostPath(otherPath)) == nil {
            replaced.formUnion(forgetSubtree(otherPath))
        }
        forgetSibling(relativePath)
        for (nodeID, oldPath) in nodeIDToPath
        where Self.isInside(oldPath, relativePath) {
            nodeIDToPath[nodeID] = newRelative + String(Substring(oldPath.utf8.dropFirst(relativePath.utf8.count)))
        }
        // Keys separate path components with 0x00, so a prefix match is a subtree match.
        for (key, child) in siblingIDs.filter({ $0.key.starts(with: oldKey + [0]) }) {
            siblingIDs[key] = nil
            siblingIDs[newKey + key.dropFirst(oldKey.count)] = child
        }
        siblingIDs[siblingKey(newRelative)] = nodeID
        func remap<Value>(_ cache: inout [[UInt8]: Value]) {
            let moved = cache.filter { $0.key == oldKey || $0.key.starts(with: oldKey + [0]) }
            for key in moved.keys { cache.removeValue(forKey: key) }
            for (key, value) in moved { cache[newKey + key.dropFirst(oldKey.count)] = value }
        }
        remap(&pathToNodeID)
        remap(&finderInfoCache)
        remap(&fixAForkCache)
        remap(&proDOSInfoCache)
        remap(&attributesCache)
        remap(&backupDateCache)
        remap(&creationDateCache)
        stateChanged()
        return replaced
    }

    /// ``forgetSubtree(_:)`` for a file, which has nothing below it.
    private func forgetFile(_ relativePath: String) -> Set<UInt32> {
        let key = pathKey(relativePath)
        forgetSibling(relativePath)
        let nodeID = pathToNodeID.removeValue(forKey: key)
        if let nodeID {
            nodeIDToPath[nodeID] = nil
            identities[nodeID] = nil
        }
        finderInfoCache[key] = nil
        fixAForkCache[key] = nil
        proDOSInfoCache[key] = nil
        attributesCache[key] = nil
        backupDateCache[key] = nil
        creationDateCache[key] = nil
        stateChanged()
        return nodeID.map { [$0] } ?? []
    }

    /// After creating an object: whatever had this name before was removed by a host program, and
    /// its ID must not mean the new object.
    private func forgetReplaced(_ relativePath: String) async {
        var gone = forgetSubtree(relativePath)
        // The name was free in every spelling.
        if let nodeID = siblingIDs[siblingKey(relativePath)], let other = nodeIDToPath[nodeID] {
            gone.formUnion(forgetSubtree(other))
        }
        if !gone.isEmpty { await desktop.forget(nodeIDs: gone) }
    }

    /// Persists settable AFP file/directory parameters (`FPSetFileDirParms` `0x23`,
    /// `FPSetFileParms` `0x1E`, `FPSetDirParms` `0x1D`; *Inside AppleTalk, 2nd Ed.*, Ch. 13,
    /// pp. 13-112 to 13-117).
    ///
    /// Preserves 32-byte HFS `FinderInfo` (Type/Creator, Finder flags, icon coordinates) in
    /// `finderInfoCache` (and on macOS in the `com.apple.FinderInfo` extended attribute via
    /// ``MetadataPreserver/setFinderInfo(_:at:)``) so Classic Mac Finder copies to and from
    /// AfterTalk shares retain their document Type/Creator and icons across round-trips.
    public func setFileDirParams(directoryID: UInt32, path: String, params: SettableFileDirParams) async throws {
        if isReadOnly { throw AFPVolumeError.volLocked }

        let relativePath = try resolveExistingPath(directoryID: directoryID, path: path)
        let fullPath = try contained(relativePath)
        var isDir: ObjCBool = false
        guard unsafe FileManager.default.fileExists(atPath: fullPath.path, isDirectory: &isDir) else {
            throw AFPVolumeError.objectNotFound
        }
        let resolvedURL = fullPath.resolvingSymlinksInPath()
        let key = pathKey(relativePath)

        // Validate directory ProDOS File Type ($0F required per Inside AppleTalk p. 13-18)
        // before mutating any state so a failed call leaves the object unchanged.
        let settingFinderInfo = (params.bitmap & SettableFileDirParams.finderInfoBit != 0) && params.finderInfo.count == 32
        let settingProDOSInfo = (params.bitmap & SettableFileDirParams.proDOSInfoBit != 0) && params.proDOSInfo.count == AFPProDOSInfo.wireLength
        var parsedProDOS: AFPProDOSInfo?
        if settingProDOSInfo {
            guard let decoded = AFPProDOSInfo(wireData: params.proDOSInfo) else {
                throw AFPVolumeError(.paramErr, "invalid ProDOS info")
            }
            if isDir.boolValue && (decoded.fileType != AFPProDOSInfo.directoryFileType || decoded.fileTypeHigh != 0) {
                // Inside AppleTalk p. 13-18: attempting to set a directory's ProDOS File Type
                // to anything other than $0F returns kFPAccessDenied (-5000).
                throw AFPVolumeError.accessDenied
            }
            parsedProDOS = decoded
        }

        // Bit 15 (0x8000): AFP 3.0+ UNIX privileges, of which the permission bits are kept. The server always acts as
        // the user who runs it, so the owner and group stay. This is the one change that the host can refuse, so it
        // comes first: a request that fails has changed nothing.
        if params.bitmap & SettableFileDirParams.unixPrivsBit != 0 {
            try setUnixMode(params.unixPermissions, isDirectory: isDir.boolValue, resolvedURL: resolvedURL)
        }

        // Bit 0 (0x0001): File/Directory Attributes (bit 15 = Set/Clear flag; Inside AppleTalk pp. 13-17, 13-20–13-21).
        if params.bitmap & SettableFileDirParams.attributesBit != 0 {
            let mask = params.attributes & 0x7FFF
            var current = attributesCache[key] ?? 0
            if (params.attributes & 0x8000) != 0 {
                current |= mask
            } else {
                current &= ~mask
            }
            attributesCache[key] = current
        }

        // Capture existing FinderInfo before overwriting so we can apply Inside AppleTalk p. 13-19's
        // bidirectional FinderInfo <-> ProDOSInfo derivation only when fdType/fdCreator actually change.
        let previousFinderInfo = finderInfo(at: key, resolvedURL: resolvedURL, relativePath: relativePath) ?? Data(count: 32)

        // Bit 5 (0x0020): 32-byte FinderInfo (FInfo + FXInfo for files, DInfo + DXInfo for folders).
        if settingFinderInfo {
            keepFinderInfo(
                params.finderInfo, at: key, isDirectory: isDir.boolValue, resolvedURL: resolvedURL, relativePath: relativePath)
            // Inside AppleTalk pp. 13-19–13-20: if FinderInfo is set without ProDOSInfo on a file,
            // derive ProDOSInfo only when fdType or fdCreator actually changed.
            if !settingProDOSInfo && !isDir.boolValue {
                let oldTypeCreator = previousFinderInfo.prefix(8)
                let newTypeCreator = params.finderInfo.prefix(8)
                if oldTypeCreator != newTypeCreator {
                    let existingAux = (proDOSInfoCache[key] ?? AFPProDOSInfo.derived(
                        fromFinderInfo: previousFinderInfo, fileName: resolvedURL.lastPathComponent
                    )).auxType
                    proDOSInfoCache[key] = AFPProDOSInfo.derivedFromFinderInfo(
                        params.finderInfo,
                        existingAuxType: existingAux
                    )
                }
            }
        }

        // Bit 13 (0x2000): 6-byte ProDOS Info (AFP 2.0+ Apple IIgs GS/OS; Inside AppleTalk pp. 13-18–13-20).
        if let pd = parsedProDOS {
            proDOSInfoCache[key] = pd
            if !settingFinderInfo && !isDir.boolValue {
                // Inside AppleTalk p. 13-19: if ProDOSInfo is set without FinderInfo on a file,
                // derive FinderInfo (fdCreator='pdos', mapped fdType) preserving bytes 8..<32.
                let derivedFinderInfo = pd.applyingToFinderInfo(previousFinderInfo)
                keepFinderInfo(derivedFinderInfo, at: key, isDirectory: false, resolvedURL: resolvedURL, relativePath: relativePath)
            }
        }

        // Bit 4 (0x0010): Backup Date (4B signed seconds since Jan 1, 2000 UTC; Inside AppleTalk p. 13-22).
        if params.bitmap & SettableFileDirParams.backupDateBit != 0 {
            backupDateCache[key] = params.backupDate
        }

        // Bits 2 & 3 (0x0004 / 0x0008): Creation and Modification dates (seconds since Jan 1, 2000 UTC).
        var fsAttrs: [FileAttributeKey: Any] = [:]
        if params.bitmap & SettableFileDirParams.creationDateBit != 0 {
            #if canImport(Darwin)
            fsAttrs[.creationDate] = dateFromAFPTimestamp(params.creationDate)
            #else
            creationDateCache[key] = params.creationDate
            #endif
        }
        if params.bitmap & SettableFileDirParams.modificationDateBit != 0 {
            fsAttrs[.modificationDate] = dateFromAFPTimestamp(params.modificationDate)
        }
        if !fsAttrs.isEmpty {
            try? FileManager.default.setAttributes(fsAttrs, ofItemAtPath: resolvedURL.path)
        }
        catalogMutationCount &+= 1
        // Attributes, dates and ProDOS info are saved with the object's ID, so it needs one.
        // Setting dates can change the creation time, which is part of its identity.
        if stateStore != nil {
            _ = try getOrCreateNodeID(for: relativePath, refresh: true)
            stateChanged()
        }
    }

    public func openFork(directoryID: UInt32, path: String, resourceFork: Bool, accessMode: UInt16) async throws -> any ForkHandle {
        let relativePath = try resolveExistingPath(directoryID: directoryID, path: path)
        let fullPath = try contained(relativePath)

        guard FileManager.default.fileExists(atPath: fullPath.path) else {
            throw AFPVolumeError.objectNotFound
        }

        // Inside AppleTalk p. 13-118: ObjectTypeErr, "Input parameters point to a directory."
        var isDirectory: ObjCBool = false
        if unsafe FileManager.default.fileExists(atPath: fullPath.path, isDirectory: &isDirectory), isDirectory.boolValue {
            throw AFPVolumeError(.objectTypeErr, "Cannot open a fork of a directory")
        }

        // Only regular files have forks. A FIFO, device node, or socket placed in a share would
        // otherwise block the opening thread indefinitely in `open(2)` (a FIFO blocks until a writer
        // appears), which would stall this session. `stat` follows symlinks, matching the path that
        // will be opened, and reads inode metadata without opening the object.
        var statBuf = stat()
        guard unsafe stat(fullPath.path, &statBuf) == 0 else {
            throw AFPVolumeError.objectNotFound
        }
        guard (statBuf.st_mode & S_IFMT) == S_IFREG else {
            throw AFPVolumeError(.objectTypeErr, "Not a regular file")
        }

        let readOnly = isReadOnly || (accessMode & 0x0002) == 0  // No write access
        // Inside AppleTalk p. 13-118: enforce WriteInhibit (0x0020) when opening for write
        // with kFPObjectLocked (-5032) (remapped to kFPAccessDenied -5000 on AFP 1.1).
        if !readOnly, let attrs = attributesCache[pathKey(relativePath)], (attrs & 0x0020) != 0 {
            throw AFPVolumeError(.objectLocked, "WriteInhibit set")
        }
        logger.debug("openFork: isReadOnly=\(isReadOnly) accessMode=0x\(accessMode.hex(4)) calculated readOnly=\(readOnly)")

        if resourceFork {
            let location = try resourceForkLocation(relativePath)
            let fork = LocalForkHandle(
                url: location.url, readOnly: readOnly, isResourceFork: true,
                isSidecar: location.isSidecar, quotaTracker: quotaTracker
            )
            // Opened now, on the URL just checked, not on first use.
            try await fork.openNow()
            return fork
        }

        let fork = LocalForkHandle(url: fullPath, readOnly: readOnly, isResourceFork: false, quotaTracker: quotaTracker)
        try await fork.openNow()
        return fork
    }

    // MARK: - Containment

    /// The host name for a name from a client, in the share's Unicode form (see ``AFPHostName``).
    private func hostElement(_ macName: String) throws -> String {
        try AFPHostName.element(macName, normalize: unicodeNormalization.normalize)
    }

    private func join(_ directory: String, _ name: String) -> String {
        directory.isEmpty ? name : directory + "/" + name
    }

    /// The URL of a volume-relative path, checked to stay inside the volume
    /// root after resolving symbolic links: a symlink is followed only when
    /// its target is inside the share; one that leads out (or dangles) is
    /// refused. Checked immediately before each file system call; what
    /// remains is the window between this check and the call itself (a
    /// link swapped in by another process on the server in that instant).
    private func contained(_ relativePath: String) throws -> URL {
        let root = rootPath.standardizedFileURL.resolvingSymlinksInPath()
        var url = root
        for part in Self.components(relativePath) where !part.isEmpty {
            guard part != ".", part != ".." else { throw AFPVolumeError(.paramErr, "bad name") }
            url.appendPathComponent(part)
        }
        let manager = FileManager.default
        let resolved: URL
        if manager.fileExists(atPath: url.path) {
            resolved = url.resolvingSymlinksInPath()
        } else if (try? manager.destinationOfSymbolicLink(atPath: url.path)) != nil {
            throw AFPVolumeError(.accessDenied, "dangling link")
        } else {
            resolved = url.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(url.lastPathComponent)
        }
        guard resolved.standardizedFileURL.pathComponents.starts(with: root.pathComponents) else {
            throw AFPVolumeError(.accessDenied, "outside the volume")
        }
        if let storeGuard, storeGuard.hides(resolved, below: root) {
            throw AFPVolumeError(.accessDenied, "AfterTalk's own data")
        }
        if privatePaths.hides(resolved) { throw AFPVolumeError(.accessDenied, "AfterTalk's own files") }
        return url
    }

    /// The folders around the store directory (``AFPStoreGuard``) and around private files
    /// (``AFPPrivatePaths``) stay where they are.
    private func refuseMovingStore(_ url: URL) throws {
        if storeGuard?.needs(url) == true || privatePaths.needs(url) {
            throw AFPVolumeError(.accessDenied, "holds AfterTalk's own data")
        }
    }

    /// The AppleDouble resource fork beside a file, contained like the file.
    private func sidecar(_ relativePath: String) throws -> URL {
        let parent = Self.parentPath(relativePath)
        return try contained(join(parent, "._" + Self.leaf(relativePath)))
    }

    /// Where a file's resource fork is. A `._name` sidecar, if there is one, or anywhere but
    /// macOS; else the file's native resource fork (`name/..namedfork/rsrc`).
    private func resourceForkLocation(_ relativePath: String) throws -> (url: URL, isSidecar: Bool) {
        let sidecarURL = try sidecar(relativePath)
        #if os(macOS)
        if !FileManager.default.fileExists(atPath: sidecarURL.path) {
            let file = try contained(relativePath).resolvingSymlinksInPath()
            return (URL(fileURLWithPath: file.path + "/..namedfork/rsrc"), false)
        }
        #endif
        return (sidecarURL, true)
    }

    /// FinderInfo kept on disk: the `com.apple.FinderInfo` extended attribute on macOS, else the
    /// AppleDouble sidecar.
    private func storedFinderInfo(resolvedURL: URL, relativePath: String) -> Data? {
        #if os(macOS)
        if let stored = MetadataPreserver.getFinderInfo(at: resolvedURL.path) { return stored.data }
        #endif
        guard let url = try? finderInfoSidecar(relativePath) else { return nil }
        return AppleDoubleSidecar.finderInfo(at: url)
    }

    /// The sidecar that holds an object's FinderInfo. The root's would lie outside the share, so it is
    /// `._.` inside it, as macOS does for the root of a disk without extended attributes.
    private func finderInfoSidecar(_ relativePath: String) throws -> URL {
        try relativePath.isEmpty ? contained("._.") : sidecar(relativePath)
    }

    /// An object's FinderInfo. It is read from the disk, where programs on this computer can change it too, unless
    /// what a client set could not be saved there.
    private func finderInfo(at key: [UInt8], resolvedURL: URL, relativePath: String) -> Data? {
        finderInfoCache[key] ?? storedFinderInfo(resolvedURL: resolvedURL, relativePath: relativePath)
    }

    /// Keep FinderInfo on disk so Type, Creator and icon positions survive a server restart. On
    /// failure it is served from memory while the server runs.
    private func keepFinderInfo(
        _ finderInfo: Data, at key: [UInt8], isDirectory: Bool, resolvedURL: URL, relativePath: String
    ) {
        finderInfoCache[key] = nil
        #if os(macOS)
        if !MetadataPreserver.setFinderInfo(FinderInfo(data: finderInfo, isDirectory: isDirectory), at: resolvedURL.path) {
            logger.warning("FinderInfo could not be saved")
            finderInfoCache[key] = finderInfo
        }
        #else
        do {
            try AppleDoubleSidecar.writeFinderInfo(finderInfo, at: finderInfoSidecar(relativePath))
        } catch {
            logger.warning("FinderInfo could not be saved: \(error)")
            finderInfoCache[key] = finderInfo
        }
        #endif
    }

    /// The permission bits of a file or folder, without the special ones (setuid, setgid, sticky).
    private static func unixMode(of url: URL) -> UInt16? {
        allModeBits(of: url).map { $0 & 0o777 }
    }

    /// The permission bits of a file or folder with the special ones.
    private static func allModeBits(of url: URL) -> UInt16? {
        var info = stat()
        guard unsafe stat(url.path, &info) == 0 else { return nil }
        return UInt16(truncatingIfNeeded: info.st_mode) & 0o7777
    }

    /// Changes the permission bits of a file or folder as `chmod` on a client asks for.
    ///
    /// The server's own user keeps the access it needs to go on serving the object, and write permission for the group
    /// or others is never added: it would let other users of this computer change what is shared. The special bits stay as
    /// they are, because clients don't see them: without its sticky bit, a folder would let its group delete the files
    /// of others.
    private func setUnixMode(_ permissions: UInt32, isDirectory: Bool, resolvedURL: URL) throws {
        guard let current = Self.allModeBits(of: resolvedURL) else { throw AFPVolumeError.accessDenied }
        let wanted = UInt16(truncatingIfNeeded: permissions) & 0o777
        let mode = wanted & ~(0o022 & ~current) | (isDirectory ? 0o700 : 0o600) | (current & 0o7000)
        guard mode != current else { return }
        do {
            try FileManager.default.setAttributes([.posixPermissions: Int(mode)], ofItemAtPath: resolvedURL.path)
        } catch {
            throw AFPVolumeError(.accessDenied, "permissions could not be changed: \(error.localizedDescription)")
        }
    }

    // MARK: - Private Helpers

    // Paths are taken apart by bytes, as the file system does it. Swift compares whole characters,
    // and in "a/\u{301}x", where a name starts with a combining accent, no character equals "/".

    private static func components(_ relativePath: String) -> [String] {
        relativePath.utf8.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false)
            .map { String(Substring($0)) }
    }

    /// The volume-relative path of the directory holding `relativePath` ("" for the root).
    /// (`NSString.deletingLastPathComponent` traps on a one-character string in
    /// swift-corelibs-foundation, so a file named `a` in the root would end the server.)
    static func parentPath(_ relativePath: String) -> String {
        relativePath.utf8.lastIndex(of: UInt8(ascii: "/")).map { String(Substring(relativePath.utf8[..<$0])) } ?? ""
    }

    /// The last name in `relativePath`.
    static func leaf(_ relativePath: String) -> String {
        components(relativePath).last ?? ""
    }

    /// Whether `path` is `directory` or something in it.
    static func isInside(_ path: String, _ directory: String) -> Bool {
        path.utf8.elementsEqual(directory.utf8) || path.utf8.starts(with: (directory + "/").utf8)
    }

    /// Cache key of a volume-relative host path: its exact bytes, with 0x00 between the components
    /// (never valid in a name). Names are not folded: a case-sensitive disk may hold both `Docs` and
    /// `docs`, and each needs an ID, attributes and dates of its own (*Inside AppleTalk, 2nd Ed.*
    /// Ch. 13 p. 13-15: "the Directory ID uniquely identifies a directory within a volume").
    private static func pathKey(_ relativePath: String) -> [UInt8] {
        relativePath.utf8.map { $0 == UInt8(ascii: "/") ? 0 : $0 }
    }

    private func pathKey(_ relativePath: String) -> [UInt8] {
        Self.pathKey(relativePath)
    }

    /// Key of a path in ``siblingIDs``: the exact folder, and the name folded as the Mac compares
    /// names (`encoding.foldKey`: Shift-JIS trail bytes stay, MacRoman as in `FastRelString`).
    private func siblingKey(_ relativePath: String) -> [UInt8] {
        pathKey(Self.parentPath(relativePath)) + [0] + macEncoding.foldKey(AFPHostName.macName(Self.leaf(relativePath)))
    }

    /// The names in a folder of the volume, byte for byte (`String` treats "é" in one or two
    /// characters as equal, a Linux disk does not).
    private func hostNames(in directory: String) -> Set<[UInt8]> {
        guard let url = try? contained(directory),
              let names = try? FileManager.default.contentsOfDirectory(atPath: url.resolvingSymlinksInPath().path) else { return [] }
        return Set(names.map { Array($0.utf8) })
    }

    /// Whether `path` and `other`, two spellings in one folder, are separate entries of it. On a
    /// case-insensitive disk both can lead to the same one.
    private func areSeparateEntries(_ path: String, _ other: String) -> Bool {
        guard let first = AFPHostIdentity(path: hostPath(path)), let second = AFPHostIdentity(path: hostPath(other)) else { return false }
        if first != second { return true }
        // Two names of one inode: hard links, unless the folder lists only one of them.
        let names = hostNames(in: Self.parentPath(path))
        return names.contains(Array(Self.leaf(path).utf8)) && names.contains(Array(Self.leaf(other).utf8))
    }

    /// The path under which the entry at `path` is known.
    ///
    /// Usually `path` itself. If the host changed only the case of a name, the ID and settings of the
    /// old spelling move to the new one. If a case-insensitive disk accepted a spelling other than
    /// the one it stores, the stored one is returned.
    private func settled(_ path: String) -> String {
        guard !path.isEmpty, pathToNodeID[pathKey(path)] == nil,
              let nodeID = siblingIDs[siblingKey(path)], let known = nodeIDToPath[nodeID],
              !known.utf8.elementsEqual(path.utf8),
              let current = AFPHostIdentity(path: hostPath(path)) else { return path }
        if let old = AFPHostIdentity(path: hostPath(known)) {
            guard old == current else { return path }
            let names = hostNames(in: Self.parentPath(path))
            if names.contains(Array(Self.leaf(known).utf8)) {
                // Either a second hard link or just another spelling of the entry.
                return names.contains(Array(Self.leaf(path).utf8)) ? path : known
            }
        } else if let saved = identities[nodeID], saved != current {
            // Another object: the old one was deleted.
            return path
        }
        _ = remapSubtree(from: known, to: path)
        return path
    }

    /// Finds the names in a folder that a client cannot reach, because the Mac name it would send leads
    /// to another entry: a Linux disk can hold "é" as one character and as two side by side. Such an
    /// entry is not listed, or opening or deleting it would hit the other one.
    private func shadowCheck(_ names: some Sequence<String>) -> (String) -> Bool {
        var all: Set<[UInt8]>?
        return { [self] name in
            // Other names have one form only.
            guard name.utf8.contains(where: { $0 >= 0x80 }) || AFPHostName.escapeCode(name) != nil, let sent = try? hostElement(AFPHostName.macName(name)),
                  !sent.utf8.elementsEqual(name.utf8) else { return false }
            if all == nil { all = Set(names.map { Array($0.utf8) }) }
            return all?.contains(Array(sent.utf8)) == true
        }
    }

    /// Scan `dirPath` for an existing child whose Mac name matches `macName` under the volume's
    /// configured Mac script folding (`MacRoman` `FastRelString` or Shift-JIS ASCII-only folding)
    /// with NFC canonical equivalence so NFC/NFD host filenames match seamlessly.
    private func findMatchingChild(in dirPath: String, macName: String) throws -> String? {
        let dirURL = try contained(dirPath)
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: dirURL.resolvingSymlinksInPath().path) else {
            return nil
        }
        let canonicalTarget = UnicodeCanonicalNormalizer.toNFC(macName)
        let matches = entries.filter { entry in
            guard !AFPHostName.isHidden(entry) else { return false }
            let entryMacName = AFPHostName.macName(entry)
            return macEncoding.equal(entryMacName, macName)
                || macEncoding.equal(UnicodeCanonicalNormalizer.toNFC(entryMacName), canonicalTarget)
        }
        // Several entries can match on a case-sensitive disk. The one with the same case is meant (`==`
        // takes "é" in one or two characters as equal); without one, always the same of them.
        return matches.filter { AFPHostName.macName($0) == macName }.min { $0.utf8.lexicographicallyPrecedes($1.utf8) }
            ?? matches.min { $0.utf8.lexicographicallyPrecedes($1.utf8) }
    }

    /// Resolve `(directoryID, path)` to an existing host-relative path, falling back to a
    /// script-aware directory scan and AFP 2.x CNID-mangled `#<HEX>` demangling (`Netatalk #3574`)
    /// when direct lookup misses.
    private func resolveExistingPath(directoryID: UInt32, path: String) throws -> String {
        // Inside AppleTalk p. 13-71 and others: ObjectNotFound, "Input parameters do not point to
        // an existing file or directory." An unknown or stale ID must never mean the root.
        guard let basePath = nodeIDToPath[directoryID] else { throw AFPVolumeError.objectNotFound }
        if path.isEmpty {
            return basePath
        }
        let hostLeaf = try hostElement(path)
        let direct = join(basePath, hostLeaf)
        if let directURL = try? contained(direct),
           FileManager.default.fileExists(atPath: directURL.path) {
            // Confirm exact script match against on-disk entry so non-folding System 6/7
            // accented characters (e.g. á 0x87 vs Á 0xE7) don't falsely alias on case-insensitive APFS.
            #if os(Linux)
            // Usually case-sensitive: the direct hit is the entry itself, no need to scan the folder.
            return settled(direct)
            #else
            // The usual case, which must not read the whole folder for each of its files: the entry is
            // stored under exactly this name. For a symbolic link the path would be its target's.
            let values = try? directURL.resourceValues(forKeys: [.canonicalPathKey, .isSymbolicLinkKey])
            if values?.isSymbolicLink == false, let stored = values?.canonicalPath,
               Self.leaf(stored).utf8.elementsEqual(hostLeaf.utf8) { return settled(direct) }
            if let matched = try findMatchingChild(in: basePath, macName: path) {
                return settled(join(basePath, matched))
            }
            // Direct path existed on a case-insensitive filesystem only via non-FastRelString Unicode folding
            return settled(direct)
            #endif
        }
        if let matched = try findMatchingChild(in: basePath, macName: path) {
            return settled(join(basePath, matched))
        }
        // Netatalk #3574: Demangle AFP 2.x `prefix#CNID[.ext]` back to the host file it stands for,
        // if the CNID belongs to a direct child of `basePath` and its mangled name matches `path`.
        let mangled = AFPLongNameMangler.nodeID(forMangledName: path, encoding: macEncoding) { cnid in
            guard let candidate = nodeIDToPath[cnid], !candidate.isEmpty, Self.parentPath(candidate) == basePath,
                  let url = try? contained(candidate), FileManager.default.fileExists(atPath: url.path) else { return nil }
            return AFPHostName.macName(Self.leaf(candidate))
        }
        if let mangled, let candidate = nodeIDToPath[mangled] { return candidate }
        return direct
    }

    /// The ID of the object at `path`, a new one if it has none.
    ///
    /// `refresh` looks at the host again for an object already known, so its saved identity
    /// follows a host program that replaces the file when saving.
    private func getOrCreateNodeID(for path: String, refresh: Bool = false) throws -> UInt32 {
        let path = settled(path)
        let key = pathKey(path)
        if let existing = pathToNodeID[key] {
            if refresh, stateStore != nil, existing != 2, let found = AFPHostIdentity(path: hostPath(path)),
               identities[existing] != found {
                identities[existing] = found
                stateChanged()
            }
            return existing
        }

        let id = try issueNodeID()
        pathToNodeID[key] = id
        nodeIDToPath[id] = path
        siblingIDs[siblingKey(path)] = id
        if stateStore != nil {
            identities[id] = AFPHostIdentity(path: hostPath(path))
            stateChanged()
        }
        return id
    }

    private func buildFileInfo(for url: URL, parentID: UInt32, basePath: String) throws -> ServerFileInfo {
        let relativePath = basePath.isEmpty ? url.lastPathComponent : basePath + "/" + url.lastPathComponent
        let nodeID = try getOrCreateNodeID(for: relativePath, refresh: true)

        // A contained link reports its target.
        let resolvedURL = url.resolvingSymlinksInPath()
        let resourceValues = try resolvedURL.resourceValues(forKeys: [
            .isDirectoryKey, .fileSizeKey, .creationDateKey,
            .contentModificationDateKey
        ])

        var info = ServerFileInfo()
        info.nodeID = nodeID
        info.parentDirectoryID = parentID
        info.name = AFPHostName.macName(url.lastPathComponent)
        info.isDirectory = resourceValues.isDirectory ?? false
        info.isLink = (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink ?? false

        if let created = creationDateCache[pathKey(relativePath)] {
            info.creationDate = created
        } else if let created = Self.creationDate(of: resolvedURL) ?? resourceValues.creationDate {
            info.creationDate = afpTimestamp(from: created)
        }
        if let modified = resourceValues.contentModificationDate {
            info.modificationDate = afpTimestamp(from: modified)
        }

        info.unixMode = Self.unixMode(of: resolvedURL)

        if !info.isDirectory {
            info.dataForkLength = Int64(resourceValues.fileSize ?? 0)
            logger.debug("buildFileInfo: \(url.lastPathComponent) dataForkLength=\(info.dataForkLength)")

            let key = pathKey(relativePath)
            info.attributes = attributesCache[key] ?? 0
            info.backupDate = backupDateCache[key] ?? 0x8000_0000
            if let stored = finderInfo(at: key, resolvedURL: resolvedURL, relativePath: relativePath) {
                info.finderInfo = stored
            }

            // Optional Fix-a-Fork automatic HFS Type/Creator restoration: when enabled on this
            // volume and the file has no existing Type/Creator (bytes 0..<8 all zero), sniff its
            // magic bytes / extension via FileTypeDetector and populate fdType/fdCreator without
            // ever overwriting persisted FinderInfo.
            if autoRestoreTypeCreator {
                let hasTypeCreator = info.finderInfo.count >= 8
                    && info.finderInfo.prefix(8).contains(where: { $0 != 0 })
                if !hasTypeCreator {
                    let restored: (type: Utilities.FourCharCode, creator: Utilities.FourCharCode)?
                    if let cached = fixAForkCache[key],
                       cached.modDate == info.modificationDate,
                       cached.size == info.dataForkLength {
                        restored = cached.restored
                    } else {
                        let detected = FileTypeDetector.detect(path: resolvedURL.path).map { tc in
                            (type: Utilities.FourCharCode(tc.type), creator: Utilities.FourCharCode(tc.creator))
                        }
                        fixAForkCache[key] = (
                            modDate: info.modificationDate,
                            size: info.dataForkLength,
                            restored: detected
                        )
                        restored = detected
                    }
                    if let restored {
                        var fixedFinderInfo = FinderInfo(data: info.finderInfo, isDirectory: false)
                        fixedFinderInfo.fileType = restored.type
                        fixedFinderInfo.creator = restored.creator
                        info.finderInfo = fixedFinderInfo.data
                    }
                }
            }

            // Load cached 6-byte ProDOS Info or derive from FinderInfo per Inside AppleTalk p. 13-19.
            if let cachedProDOS = proDOSInfoCache[key] {
                info.proDOSInfo = cachedProDOS.wireData
            } else {
                info.proDOSInfo = AFPProDOSInfo.derived(fromFinderInfo: info.finderInfo, fileName: info.name).wireData
            }

            // Classic Mac OS 9 `.LANDisk` (`LANDisk_922.pef` `.OpenImageFile @ 0x10001f08`,
            // `.afp_get_filetype @ 0x1000318c`) calls `FPGetForkParms(0x0020)` and aborts boot
            // unless BOTH the shared `.img` and per-client shadow `.img` report HFS File Type `'dimg'`
            // (`0x64696D67`). Synthesize `'dimg'`/`'ddsk'` when disk images lack on-disk FinderInfo.
            if synthesizeDiskImageFinderInfo {
                let ext = url.pathExtension.lowercased()
                let isDiskImageExt = (ext == "img" || ext == "dmg" || ext == "dsk" || ext == "smi")
                let hasFileType = info.finderInfo.count >= 4 && info.finderInfo.prefix(4).contains(where: { $0 != 0 })
                if isDiskImageExt && !hasFileType {
                    var diskFinderInfo = FinderInfo(data: info.finderInfo, isDirectory: false)
                    diskFinderInfo.fileType = FourCharCode("dimg")
                    diskFinderInfo.creator = FourCharCode("ddsk")
                    info.finderInfo = diskFinderInfo.data
                }
            }

            // Check for resource fork
            if let fork = try? resourceForkLocation(relativePath) {
                info.resourceForkLength = fork.isSidecar
                    ? AppleDoubleSidecar.forkLength(at: fork.url)
                    : (try? FileManager.default.attributesOfItem(atPath: fork.url.path)[.size] as? Int64) ?? 0
            }
        } else {
            // Load cached/persisted folder FinderInfo (DInfo + DXInfo) when set via FPSetDirParms.
            let key = pathKey(relativePath)
            info.attributes = attributesCache[key] ?? 0
            info.backupDate = backupDateCache[key] ?? 0x8000_0000
            info.proDOSInfo = (proDOSInfoCache[key] ?? AFPProDOSInfo.defaultDirectory).wireData
            if let stored = finderInfo(at: key, resolvedURL: resolvedURL, relativePath: relativePath) {
                info.finderInfo = stored
            }
            info.offspringCount = offspringCount(ofDirectoryAt: url, relativePath: relativePath)
        }

        return info
    }

    /// When the file was created, on Linux, where Foundation gives the time of the last change
    /// instead. A creation date must not move with every write (*Inside AppleTalk, 2nd Ed.* Ch. 13
    /// p. 13-22). Nil elsewhere, and when the file system does not record it.
    private static func creationDate(of url: URL) -> Date? {
        #if os(Linux)
        guard let created = AFPHostIdentity(path: url.path)?.created, created > 0 else { return nil }
        return Date(timeIntervalSince1970: Double(created) / 1_000_000_000)
        #else
        return nil
        #endif
    }

    /// Offspring Count (directory bitmap bit 9): the files and directories directly inside a
    /// directory, leaving out what ``enumerate(directoryID:path:)`` leaves out: dot files, and
    /// links that dangle or lead out of the share
    /// (*Inside AppleTalk*, 2nd Ed., Ch. 13, directory parameters, pp. 13-15–13-16).
    ///
    /// The field is two bytes, so larger directories report 65,535.
    private func offspringCount(ofDirectoryAt url: URL, relativePath: String) -> UInt16 {
        // On Linux, a directory reached through a link lists as empty unless it is resolved first.
        let contents = (try? FileManager.default.contentsOfDirectory(
            at: url.resolvingSymlinksInPath(), includingPropertiesForKeys: [.isSymbolicLinkKey])) ?? []
        let isShadowed = shadowCheck(contents.lazy.map(\.lastPathComponent))
        return UInt16(clamping: contents.count { item in
            let name = item.lastPathComponent
            if AFPHostName.isHidden(name) || isShadowed(name) { return false }
            // Only a link can lead out, only a few names are hidden, and checking every file would slow down large folders.
            let isLink = (try? item.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink ?? true
            return !(isLink || name == storeGuard?.name || privatePaths.names.contains(name)) || (try? contained(join(relativePath, name))) != nil
        })
    }

    private func afpTimestamp(from date: Date) -> UInt32 {
        AFPDateConverter.toAFPTimestamp(date)
    }

    private func dateFromAFPTimestamp(_ timestamp: UInt32) -> Date {
        let afpEpoch: TimeInterval = 946_684_800  // Jan 1, 2000 UTC
        return Date(timeIntervalSince1970: afpEpoch + TimeInterval(Int32(bitPattern: timestamp)))
    }
}

// MARK: - Local Fork Handle

/// An open data or resource fork of a file in a shared folder.
actor LocalForkHandle: ForkHandle {
    /// File system calls block, so they run on the fork's own queue.
    private nonisolated let ioExecutor = BlockingIOExecutor(label: "com.codebutler.aftertalk.fork.io")
    nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe ioExecutor.asUnownedSerialExecutor() }

    private let logger = Logger(label: "com.codebutler.aftertalk.fork")
    private let url: URL
    private let readOnly: Bool
    private let isResourceFork: Bool
    /// `url` is an AppleDouble file containing the fork, not the fork itself.
    private let isSidecar: Bool
    private let quotaTracker: VolumeQuotaTracker?
    private var fileHandle: FileHandle?

    init(
        url: URL,
        readOnly: Bool,
        isResourceFork: Bool,
        isSidecar: Bool = false,
        quotaTracker: VolumeQuotaTracker? = nil
    ) {
        self.url = url
        self.readOnly = readOnly
        self.isResourceFork = isResourceFork
        self.isSidecar = isSidecar
        self.quotaTracker = quotaTracker
    }

    /// Open the file now (creating a writable resource fork's sidecar).
    func openNow() throws {
        do {
            if readOnly { _ = try readingHandle() } else { _ = try writingHandle() }
        } catch {
            throw AFPVolumeError(hostError: error, "Failed to open \(url.lastPathComponent)")
        }
    }

    func read(offset: Int64, length: Int32) async throws -> Data {
        // Inside AppleTalk Ch. 13 p. 13-124 (`FPRead`): negative offset or length is invalid.
        guard offset >= 0, length >= 0 else {
            throw AFPVolumeError(.paramErr, "Negative read offset or length")
        }
        guard let handle = try readingHandle() else { return Data() }
        // The throwing calls: `readData(ofLength:)` ends the process on any I/O error.
        var count = Int(length)
        var base: UInt64 = 0
        if isSidecar {
            let layout = try AppleDoubleSidecar(reading: handle)
            guard UInt64(offset) < layout.forkLength else { return Data() }
            count = min(count, Int(clamping: layout.forkLength - UInt64(offset)))
            base = layout.forkOffset
        }
        do {
            try handle.seek(toOffset: base + UInt64(offset))
        } catch {
            // Linux refuses offsets past the largest file of the file system (ext4: 16 TB) with EINVAL. For
            // the client that is a read past the end of the fork: kFPEOFErr, Inside AppleTalk p. 13-124.
            guard try handle.seekToEnd() <= base + UInt64(offset) else { throw error }
            return Data()
        }
        return try handle.read(upToCount: count) ?? Data()
    }

    func write(offset: Int64, data: Data) async throws -> Int64 {
        if readOnly {
            logger.warning("LocalForkHandle.write: readOnly=\(readOnly) isResourceFork=\(isResourceFork) url=\(url.path)")
            throw AFPVolumeError.accessDenied
        }
        // Guard against negative offsets and signed Int64 end-of-write overflow (e.g., crafted
        // AFP 3.0+ FPWriteExt offset = Int64.max - 5 with >= 6 bytes).
        guard offset >= 0 else {
            throw AFPVolumeError(.paramErr, "Negative write offset")
        }
        let (newEnd, overflow) = offset.addingReportingOverflow(Int64(data.count))
        guard !overflow else {
            throw AFPVolumeError(.paramErr, "Write offset + length overflows Int64")
        }
        // Checked before anything is written or counted: the fork's place in the AppleDouble file is added
        // to the offset, and bytes past the limit would stay on the disk without belonging to the fork.
        if isSidecar { _ = try AppleDoubleSidecar.lengthField(UInt64(newEnd)) }

        let handle = try writingHandle()
        let currentLength = try currentFileLength(handle)
        let growthBytes: UInt64 = newEnd > currentLength ? UInt64(newEnd - currentLength) : 0

        if growthBytes > 0 {
            try quotaTracker?.reserveGrowth(growthBytes)
        }

        do {
            if isSidecar {
                let layout = try AppleDoubleSidecar(reading: handle)
                try handle.seek(toOffset: layout.forkOffset + UInt64(offset))
                try handle.write(contentsOf: data)
                if UInt64(newEnd) > layout.forkLength {
                    try layout.setForkLength(UInt64(newEnd), in: handle)
                }
            } else {
                try handle.seek(toOffset: UInt64(offset))
                try handle.write(contentsOf: data)
            }
            return newEnd
        } catch {
            if growthBytes > 0 {
                quotaTracker?.recordShrink(growthBytes)
            }
            if Self.isNoSpaceError(error) {
                throw AFPVolumeError.diskFull
            }
            throw error
        }
    }

    func getLength() async throws -> Int64 {
        guard let handle = try readingHandle() else { return 0 }
        return try currentFileLength(handle)
    }

    func setLength(_ length: Int64) async throws {
        if readOnly {
            throw AFPVolumeError.accessDenied
        }

        let handle = try writingHandle()
        let currentLength = try currentFileLength(handle)
        let growthBytes: UInt64 = length > currentLength ? UInt64(length - currentLength) : 0
        let shrinkBytes: UInt64 = length < currentLength ? UInt64(currentLength - length) : 0

        if growthBytes > 0 {
            try quotaTracker?.reserveGrowth(growthBytes)
        }

        do {
            if isSidecar {
                let layout = try AppleDoubleSidecar(reading: handle)
                try layout.setForkLength(UInt64(length), in: handle)
                try handle.truncate(atOffset: layout.forkOffset + UInt64(length))
            } else {
                try handle.truncate(atOffset: UInt64(length))
            }
            if shrinkBytes > 0 {
                quotaTracker?.recordShrink(shrinkBytes)
            }
        } catch {
            if growthBytes > 0 {
                quotaTracker?.recordShrink(growthBytes)
            }
            if Self.isNoSpaceError(error) {
                throw AFPVolumeError.diskFull
            }
            throw error
        }
    }

    private var activeSyncCount = 0
    private var isClosing = false
    private var closeWaiters: [CheckedContinuation<Void, Never>] = []

    /// Flush buffered writes for `FPFlushFork` (`0x0B`; *Inside AppleTalk* Ch. 13 p. 13-78).
    func flush() async throws {
        guard !readOnly, !isClosing, let handle = fileHandle else { return }
        activeSyncCount += 1
        defer {
            activeSyncCount -= 1
            if activeSyncCount == 0 && !closeWaiters.isEmpty {
                let waiters = closeWaiters
                closeWaiters.removeAll()
                waiters.forEach { $0.resume() }
            }
        }
        try await AFPVolumeDurableSync.syncFileDescriptor(handle.fileDescriptor, fullSync: false)
    }

    /// Durably commit fork data and metadata to stable storage for `FPSyncFork` (`0x4F`;
    /// *Apple Filing Protocol Reference*, AFP 3.2+).
    ///
    /// Uses `fcntl(fd, F_FULLFSYNC)` (with `fsync` fallback) on macOS and `fsync(fd)` on Linux,
    /// dispatched off Swift's cooperative thread pool.
    func sync() async throws {
        guard !isClosing, let handle = fileHandle else { return }
        activeSyncCount += 1
        defer {
            activeSyncCount -= 1
            if activeSyncCount == 0 && !closeWaiters.isEmpty {
                let waiters = closeWaiters
                closeWaiters.removeAll()
                waiters.forEach { $0.resume() }
            }
        }
        try await AFPVolumeDurableSync.syncFileDescriptor(handle.fileDescriptor, fullSync: true)
    }

    func close() async throws {
        isClosing = true
        while activeSyncCount > 0 {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                if activeSyncCount == 0 {
                    cont.resume()
                } else {
                    closeWaiters.append(cont)
                }
            }
        }
        try fileHandle?.close()
        fileHandle = nil
    }

    private func currentFileLength(_ handle: FileHandle) throws -> Int64 {
        if isSidecar { return Int64(clamping: try AppleDoubleSidecar(reading: handle).forkLength) }
        return Int64(clamping: try handle.seekToEnd())
    }

    private static func isNoSpaceError(_ error: any Error) -> Bool {
        if let posix = error as? POSIXError, posix.code == .ENOSPC {
            return true
        }
        let nsErr = error as NSError
        if nsErr.domain == NSPOSIXErrorDomain && nsErr.code == Int(ENOSPC) {
            return true
        }
        if let underlying = nsErr.userInfo[NSUnderlyingErrorKey] as? NSError,
           underlying.domain == NSPOSIXErrorDomain && underlying.code == Int(ENOSPC) {
            return true
        }
        return false
    }

    /// The open file, or nil for a resource fork that does not exist, which reads as empty
    /// (*Inside AppleTalk* Ch. 13 p. 13-22, "File forks": either fork of a file can be empty).
    ///
    /// Opening can fail on any call: the process may be out of file descriptors.
    private func readingHandle() throws -> FileHandle? {
        if let fileHandle { return fileHandle }
        if isResourceFork && !FileManager.default.fileExists(atPath: url.path) { return nil }
        let handle = try FileHandle(forReadingFrom: url)
        fileHandle = handle
        return handle
    }

    /// The open file, created if needed. Callers refuse read-only forks first.
    private func writingHandle() throws -> FileHandle {
        if let fileHandle { return fileHandle }
        if isSidecar { try AppleDoubleSidecar.makeWritable(at: url) }
        // On macOS a file without a resource fork has no `..namedfork/rsrc`, and only `O_CREAT`
        // makes one: `FileManager.createFile` fails there. The descriptor is kept because an
        // empty fork need not outlive it.
        let descriptor = unsafe open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o666)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        fileHandle = handle
        return handle
    }
}
#endif // !os(WASI)
