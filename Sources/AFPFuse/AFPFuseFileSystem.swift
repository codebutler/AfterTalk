// AFPFuseFileSystem.swift
// AFPFuse
//
// Actor-isolated FUSE 3 request dispatcher backed by an open AFPClient volume.
// Handles the complete Linux FUSE 7.31 filesystem ABI including file/dir CRUD,
// rename/move, truncate, statfs, and Classic Mac resource-fork & FinderInfo xattrs.

public import Foundation
import Logging
public import AFPProtocol
import Utilities

/// Classic Mac extended attribute names exposed under the Linux `user.` xattr namespace.
public enum AFPFuseXattrName {
    public static let resourceFork = "user.com.apple.ResourceFork"
    public static let finderInfo   = "user.com.apple.FinderInfo"
}

/// Configuration for a mounted AFP FUSE volume.
///
/// Carries the initial `FPOpenVol` volume identifier (*Inside AppleTalk, 2nd Ed.*
/// Ch. 13, p. 13-65), Linux FUSE attribute/entry cache TTLs (`include/uapi/linux/fuse.h`
/// `fuse_entry_out.entry_valid` / `attr_valid`), and optional auto-reconnect
/// credentials + bounded backoff policy.
public struct AFPFuseConfiguration: Sendable {
    /// Initial AFP `volumeID` returned by `FPOpenVol` when mounting.
    public let volumeID: UInt16
    /// AFP volume name used both for the FUSE root entry and for reopening via `FPOpenVol` after reconnect.
    public let volumeName: String
    /// When `true`, all mutating FUSE opcodes immediately fail with `-EROFS` (Linux errno 30).
    public let readOnly: Bool
    /// POSIX owner UID reported in `fuse_attr.uid`.
    public let uid: UInt32
    /// POSIX group GID reported in `fuse_attr.gid`.
    public let gid: UInt32
    /// Kernel dentry cache timeout in seconds (`fuse_entry_out.entry_valid`).
    public let entryTimeoutSeconds: UInt64
    /// Kernel inode attribute cache timeout in seconds (`fuse_attr_out.attr_valid`).
    public let attrTimeoutSeconds: UInt64
    /// Optional reconnect credentials; when non-nil, transport/session loss triggers automatic recovery.
    public let credentials: AFPFuseReconnectCredentials?
    /// Bounded retry and exponential backoff policy used when `credentials != nil`.
    public let reconnectPolicy: AFPFuseReconnectPolicy

    /// How many items are remembered, besides those that the kernel still refers to.
    public let maxCachedItems: Int

    /// Creates a FUSE mount configuration for an open AFP volume.
    public init(
        volumeID: UInt16,
        volumeName: String,
        readOnly: Bool = false,
        uid: UInt32 = 0,
        gid: UInt32 = 0,
        entryTimeoutSeconds: UInt64 = 1,
        attrTimeoutSeconds: UInt64 = 1,
        credentials: AFPFuseReconnectCredentials? = nil,
        reconnectPolicy: AFPFuseReconnectPolicy = .default,
        maxCachedItems: Int = AFPFuseItemCache.defaultMaxEntries
    ) {
        self.maxCachedItems = maxCachedItems
        self.volumeID = volumeID
        self.volumeName = volumeName
        self.readOnly = readOnly
        self.uid = uid
        self.gid = gid
        self.entryTimeoutSeconds = entryTimeoutSeconds
        self.attrTimeoutSeconds = attrTimeoutSeconds
        self.credentials = credentials
        self.reconnectPolicy = reconnectPolicy
    }
}

/// Complete FUSE 3 filesystem dispatcher backed by an `AFPClient` and open AFP volume.
///
/// Implements the Linux FUSE 7.31 kernel wire ABI (`include/uapi/linux/fuse.h`) over
/// AFP 2.x/3.x (*Inside AppleTalk, 2nd Ed.* Ch. 13; *AFP 2.1*). When initialized with
/// `AFPFuseReconnectCredentials`, transport or session drops automatically trigger
/// single-flight reconnection via `AFPFuseReconnectController`, updating `currentVolumeID`,
/// invalidating session-scoped AFP `OForkRefNum` bindings (*Inside AppleTalk*, p. 13-63),
/// and transparently reopening forks on subsequent I/O while keeping kernel FUSE file
/// handles (`fh`) and inode mappings (`AFPFuseItemCache`) intact.
public actor AFPFuseFileSystem {
    private let client: AFPClient
    /// Immutable mount configuration supplied at initialization.
    public let config: AFPFuseConfiguration
    private let logger = Logger(label: "com.codebutler.aftertalk.fuse")

    private var cache: AFPFuseItemCache
    private var currentVolumeID: UInt16
    private var reconnectGeneration: UInt64 = 0
    private var needsReconnect: Bool = false
    private let reconnectController: AFPFuseReconnectController<UInt16>
    private let reconnectHandler: (@Sendable () async throws -> UInt16)?

    /// Kernel-visible FUSE open file handle descriptor persisted from `FUSE_OPEN`/`FUSE_CREATE`
    /// until `FUSE_RELEASE` so an open handle can transparently reopen its AFP fork after reconnect.
    private struct OpenFileDescriptor {
        let fh: UInt64
        let fuseNodeID: UInt64
        let parentDirectoryID: UInt32
        let name: String
        let writable: Bool
        /// Identifies the file when its fork is reopened on a new session.
        let creationDate: Date?
        /// The reconnect generation of the oldest write that no flush has confirmed.
        var unflushedGeneration: UInt64?
    }

    /// Ephemeral server-side AFP fork reference (`OForkRefNum`, *Inside AppleTalk* Ch. 13, p. 13-63)
    /// tagged with the reconnect `generation` on which it was opened; cleared on any session loss.
    private struct OpenForkBinding {
        let forkRefNum: UInt16
        let generation: UInt64
    }

    /// Snapshot of directory entries enumerated during `FUSE_OPENDIR` and served across `FUSE_READDIR(PLUS)` calls.
    private struct OpenDirHandle {
        let fh: UInt64
        let fuseNodeID: UInt64
        let entries: [DirSnapshotEntry]
    }

    /// Single cached directory entry inside an `OpenDirHandle`.
    private struct DirSnapshotEntry {
        let ino: UInt64
        let type: UInt32
        let name: String
        let item: AFPFuseItem?
    }

    /// Internal error wrapper carrying an explicit Linux `FuseErrno` to bypass generic `EIO` mapping.
    private struct FuseErrnoError: Error {
        let errno: FuseErrno
    }

    private var nextHandleID: UInt64 = 1
    private var openFileDescriptors: [UInt64: OpenFileDescriptor] = [:]
    private var openForks: [UInt64: OpenForkBinding] = [:]
    private var openDirs: [UInt64: OpenDirHandle] = [:]
    /// Dates set on files while they were open for writing, by FUSE node (``restoreDate(of:)``).
    private var datesToRestore: [UInt64: Date] = [:]
    /// How many changes of its length each open file has had that the server's catalog may not show yet, by FUSE node
    /// (``withOwnLength(_:)``).
    private var resizedWhileOpen: [UInt64: Int] = [:]

    /// Creates a FUSE dispatcher bound to an already-connected `AFPClient` and open AFP volume.
    ///
    /// - Parameters:
    ///   - client: Connected and authenticated `AFPClient`.
    ///   - config: Volume ID, mount permissions, cache TTLs, and optional reconnect credentials/policy.
    ///   - reconnectSleep: Injectable backoff sleep function (defaults to `Task.sleep(for:)`).
    public init(
        client: AFPClient,
        config: AFPFuseConfiguration,
        reconnectSleep: AFPFuseReconnectController<UInt16>.SleepFunction? = nil
    ) {
        self.client = client
        self.config = config
        self.currentVolumeID = config.volumeID
        self.cache = AFPFuseItemCache(maxEntries: config.maxCachedItems)
        self.reconnectController = AFPFuseReconnectController<UInt16>(
            policy: config.reconnectPolicy,
            sleep: reconnectSleep
        )
        if let creds = config.credentials {
            let volumeName = config.volumeName
            let readOnly = config.readOnly
            self.reconnectHandler = {
                // Re-apply read-only guard before opening a fresh session and reopening the AFP volume
                // via FPOpenVol (Inside AppleTalk Ch. 13, p. 13-65), which may return a new volumeID.
                await client.setReadOnly(readOnly)
                try await client.reconnect(
                    username: creds.username,
                    password: creds.password,
                    isGuest: creds.isGuest
                )
                return try await client.openVolume(
                    name: volumeName,
                    password: creds.volumePassword
                )
            }
        } else {
            self.reconnectHandler = nil
        }
        self.cache.upsert(AFPFuseItem.root(name: config.volumeName))
    }

    /// Current AFP volume ID (may change after an automatic reconnect via `FPOpenVol`).
    public var activeVolumeID: UInt16 { currentVolumeID }

    /// Current reconnect generation counter (increments on every successful reconnect).
    public var currentReconnectGeneration: UInt64 { reconnectGeneration }

    /// Number of currently bound server-side AFP forks (`OForkRefNum`s; cleared on reconnect).
    public var activeOpenForkCount: Int { openForks.count }

    /// Total number of successful automatic reconnects completed by this filesystem.
    public func reconnectCount() async -> Int {
        await reconnectController.reconnectCount
    }

    /// Total reconnect attempts executed by this filesystem's reconnect controller.
    public func reconnectAttemptCount() async -> Int {
        await reconnectController.attemptCount
    }

    // MARK: - Top-Level Wire Request Dispatch

    /// Processes a single raw FUSE request frame (starting with `fuse_in_header`)
    /// and returns the raw FUSE response frame (starting with `fuse_out_header`),
    /// or `nil` for fire-and-forget opcodes (`FORGET`, `BATCH_FORGET`).
    public func handleRequest(_ frame: Data) async -> Data? {
        guard let header = FuseInHeader.decode(from: frame) else {
            return nil
        }

        let payloadStart = frame.startIndex + FuseInHeader.size
        let payloadEnd = frame.startIndex + Int(header.len)
        let payload = payloadStart < payloadEnd ? Data(frame[payloadStart..<payloadEnd]) : Data()

        guard let opcode = FuseOpcode(rawValue: header.opcode) else {
            logger.debug("Unsupported FUSE opcode: \(header.opcode)")
            return FuseOutHeader.encodeError(unique: header.unique, errno: .enosys)
        }

        switch opcode {
        case .forget:
            // struct fuse_forget_in { uint64_t nlookup; }. The kernel expects no reply.
            if payload.count >= 8 {
                cache.forgetKernelLookups(header.nodeid, count: payload.readLE64(at: 0))
            }
            return nil

        case .batchForget:
            // struct fuse_batch_forget_in { uint32_t count; uint32_t dummy; }, then `count`
            // times struct fuse_forget_one { uint64_t nodeid; uint64_t nlookup; }. No reply.
            if payload.count >= 8 {
                let count = min(Int(payload.readLE32(at: 0)), (payload.count - 8) / 16)
                for index in 0..<count {
                    let offset = 8 + index * 16
                    cache.forgetKernelLookups(
                        payload.readLE64(at: offset), count: payload.readLE64(at: offset + 8)
                    )
                }
            }
            return nil

        case .`init`:
            return handleInit(header: header, payload: payload)

        case .destroy:
            await closeAllOpenForks()
            return FuseOutHeader.encodeSuccess(unique: header.unique)

        case .lookup:
            return await handleLookup(header: header, payload: payload)

        case .getattr:
            return await handleGetattr(header: header)

        case .setattr:
            return await handleSetattr(header: header, payload: payload)

        case .opendir:
            return await handleOpendir(header: header)

        case .readdir:
            return handleReaddir(header: header, payload: payload, plus: false)

        case .readdirplus:
            return handleReaddir(header: header, payload: payload, plus: true)

        case .releasedir:
            return handleReleasedir(header: header, payload: payload)

        case .open:
            return await handleOpen(header: header, payload: payload)

        case .create:
            return await handleCreate(header: header, payload: payload)

        case .read:
            return await handleRead(header: header, payload: payload)

        case .write:
            return await handleWrite(header: header, payload: payload)

        case .flush:
            return await handleFlush(header: header, fh: FuseFlushIn.decode(from: payload)?.fh)

        case .fsync:
            return await handleFlush(header: header, fh: FuseFsyncIn.decode(from: payload)?.fh)

        case .fsyncdir:
            return FuseOutHeader.encodeSuccess(unique: header.unique)

        case .release:
            return await handleRelease(header: header, payload: payload)

        case .mkdir:
            return await handleMkdir(header: header, payload: payload)

        case .unlink:
            return await handleDelete(header: header, payload: payload, expectDirectory: false)

        case .rmdir:
            return await handleDelete(header: header, payload: payload, expectDirectory: true)

        case .rename:
            return await handleRename(header: header, payload: payload, isRename2: false)

        case .rename2:
            return await handleRename(header: header, payload: payload, isRename2: true)

        case .statfs:
            return await handleStatfs(header: header)

        case .access:
            return handleAccess(header: header, payload: payload)

        case .getxattr:
            return await handleGetxattr(header: header, payload: payload)

        case .listxattr:
            return await handleListxattr(header: header, payload: payload)

        case .setxattr:
            return await handleSetxattr(header: header, payload: payload)

        case .removexattr:
            return await handleRemovexattr(header: header, payload: payload)

        case .readlink, .symlink, .link, .mknod:
            return FuseOutHeader.encodeError(unique: header.unique, errno: .enosys)
        }
    }

    /// Closes all currently open AFP forks cleanly (e.g. on unmount or shutdown).
    public func closeAllOpenForks() async {
        let bindings = Array(openForks.values)
        let currentGen = reconnectGeneration
        openForks.removeAll()
        openFileDescriptors.removeAll()
        datesToRestore.removeAll()
        resizedWhileOpen.removeAll()
        openDirs.removeAll()
        for b in bindings where b.generation == currentGen {
            try? await client.closeFork(b.forkRefNum)
        }
    }

    // MARK: - Auto-Reconnect Helpers

    /// True when reconnect credentials were provided in `AFPFuseConfiguration`.
    private var isReconnectEnabled: Bool {
        reconnectHandler != nil
    }

    /// Runs a serialized single-flight reconnect via `reconnectController` and applies the new volume state.
    private func performSingleFlightReconnect(seenGeneration: UInt64) async throws {
        guard let handler = reconnectHandler else {
            throw AFPFuseReconnectError.reconnectDisabled
        }
        let outcome = try await reconnectController.reconnect(seenGeneration: seenGeneration) {
            try await handler()
        }
        applyReconnectOutcome(outcome)
    }

    /// Applies a completed reconnect outcome idempotently on the actor.
    ///
    /// Per *Inside AppleTalk, 2nd Ed.* Ch. 13 (`FPOpenVol` / `FPOpenFork`, pp. 13-63–13-65),
    /// server-assigned `OForkRefNum` values are scoped to a single AFP session and become
    /// invalid on disconnect, so `openForks` is cleared immediately while `cache` (FUSE inode
    /// to AFP `(parentDirectoryID, name)` bindings) and `openFileDescriptors` remain intact
    /// so kernel-held inodes and `fh` descriptors continue working without spurious `-ENOENT`/`-EBADF`.
    private func applyReconnectOutcome(_ outcome: AFPFuseReconnectOutcome<UInt16>) {
        guard outcome.generation > reconnectGeneration else { return }
        let clearedForks = openForks.count
        currentVolumeID = outcome.value
        reconnectGeneration = outcome.generation
        // The old session's forks are closed, so the server's catalog has their lengths.
        resizedWhileOpen.removeAll()
        needsReconnect = false
        // Invalidate all session-scoped AFP OForkRefNums from the previous session;
        // ensureValidFork() will lazily reopen them via FPOpenFork on the next I/O.
        openForks.removeAll()
        logger.info("AFPFuse auto-reconnected volume '\(config.volumeName)' (volumeID=\(outcome.value), generation=\(outcome.generation), clearedForks=\(clearedForks))")
    }

    /// Executes an AFP operation with automatic single-flight reconnection on transport/session loss.
    ///
    /// - Parameters:
    ///   - policy: `.safeToRepeat` for idempotent reads/metadata queries (retried once after recovery),
    ///     or `.mustNotRepeat` for mutations (heals the session and throws `.connectionLostDuringMutation`
    ///     so the FUSE reply returns `-EIO` without risking duplicate server-side mutations).
    ///   - operation: Closure executing one or more AFP client calls on the active volume.
    private func performWithReconnect<T>(
        _ policy: AFPFuseRetryPolicy,
        _ operation: () async throws -> T
    ) async throws -> T {
        // If a previous reconnect flight failed after AFPClient.disconnect() cleared its local
        // openVolumes map, calling AFPClient directly would throw kFPParamErr (-5019 / -EINVAL)
        // instead of a transport error. Proactively heal before dispatching the operation.
        if needsReconnect && isReconnectEnabled {
            try await performSingleFlightReconnect(seenGeneration: reconnectGeneration)
        }
        let genBefore = reconnectGeneration
        do {
            return try await operation()
        } catch {
            guard isReconnectEnabled, AFPConnectionLoss.isLoss(error) else {
                throw error
            }
            // Mark dirty and clear stale server fork bindings immediately before awaiting reconnect
            // so concurrent tasks never reuse dead OForkRefNums from the broken session.
            needsReconnect = true
            openForks.removeAll()
            logger.warning("AFPFuse detected connection loss (\(error)); triggering single-flight reconnect")
            try await performSingleFlightReconnect(seenGeneration: genBefore)

            switch policy {
            case .safeToRepeat:
                return try await operation()
            case .mustNotRepeat:
                throw AFPFuseReconnectError.connectionLostDuringMutation
            }
        }
    }

    /// Returns a valid server-side AFP fork reference (`OForkRefNum`) for FUSE handle `fh`,
    /// transparently reopening the data fork via `FPOpenFork` (*Inside AppleTalk*, p. 13-63)
    /// on `currentVolumeID` if a previous reconnect invalidated stale fork handles.
    private func ensureValidFork(for fh: UInt64, requireWrite: Bool) async throws -> UInt16 {
        guard let descriptor = openFileDescriptors[fh] else {
            throw FuseErrnoError(errno: .ebadf)
        }
        if requireWrite && !descriptor.writable {
            throw FuseErrnoError(errno: .ebadf)
        }
        if let binding = openForks[fh], binding.generation == reconnectGeneration {
            return binding.forkRefNum
        }

        // Prefer the latest cached (parentDirectoryID, name) in case the file was renamed
        // while open, falling back to the original descriptor captured at FUSE_OPEN/CREATE.
        let parentID: UInt32
        let afpName: String
        if let cached = cache.get(fuseNodeID: descriptor.fuseNodeID) {
            parentID = cached.parentDirectoryID
            afpName = cached.name
        } else {
            parentID = descriptor.parentDirectoryID
            afpName = descriptor.name
        }

        let openGen = reconnectGeneration
        // While the session was away, another file may have taken this name. Servers may number
        // files anew after a restart, so only a different ID and creation date mean another file.
        let current = try await client.getFileDirParams(
            volumeID: currentVolumeID, directoryID: parentID, path: afpName
        )
        guard UInt64(current.nodeID) == descriptor.fuseNodeID
                || current.creationDate == descriptor.creationDate else {
            throw FuseErrnoError(errno: .estale)
        }
        let forkRef = try await client.openFork(
            volumeID: currentVolumeID,
            directoryID: parentID,
            path: afpName,
            resourceFork: false,
            accessMode: Self.accessMode(writable: descriptor.writable)
        )
        // Guard against actor reentrancy: only cache the new fork binding if `FUSE_RELEASE`
        // did not close `fh` and no newer reconnect generation superseded `openGen` while suspended.
        if openFileDescriptors[fh] != nil && reconnectGeneration == openGen {
            openForks[fh] = OpenForkBinding(forkRefNum: forkRef, generation: openGen)
        }
        return forkRef
    }

    /// How a file is opened on the server. POSIX programs don't lock each other out by opening a
    /// file, so no deny modes are asked for (*Inside AppleTalk, 2nd Ed.*, Ch. 13, FPOpenFork).
    private static func accessMode(writable: Bool) -> ForkAccessMode {
        writable ? .readWrite : .read
    }

    // MARK: - INIT

    private func handleInit(header: FuseInHeader, payload: Data) -> Data {
        guard let initIn = FuseInitIn.decode(from: payload) else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .einval)
        }
        guard initIn.major == FuseProtocolConstants.kernelVersion else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .eio)
        }

        var out = FuseInitOut()
        out.major = FuseProtocolConstants.kernelVersion
        out.minor = min(initIn.minor, FuseProtocolConstants.kernelMinorVersion)
        out.maxReadahead = min(initIn.maxReadahead, FuseProtocolConstants.defaultMaxReadahead)
        out.maxWrite = FuseProtocolConstants.defaultMaxWrite

        let wantedFlags = FuseProtocolConstants.initAsyncRead
            | FuseProtocolConstants.initAtomicOTrunc
            | FuseProtocolConstants.initBigWrites
            | FuseProtocolConstants.initDoReaddirplus
            | FuseProtocolConstants.initReaddirplusAuto
        out.flags = initIn.flags & wantedFlags

        logger.info("FUSE INIT negotiated ABI \(out.major).\(out.minor) maxWrite=\(out.maxWrite)")
        return FuseOutHeader.encodeSuccess(unique: header.unique, payload: out.encode())
    }

    // MARK: - LOOKUP & GETATTR

    private func handleLookup(header: FuseInHeader, payload: Data) async -> Data {
        guard let rawName = payload.readCString(at: 0), !rawName.isEmpty else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .einval)
        }
        let parentAFPDirID = AFPFuseItemCache.afpDirectoryID(forFuseNodeID: header.nodeid)
        let afpName = posixNameToAFP(rawName)

        do {
            var info = try await performWithReconnect(.safeToRepeat) {
                try await client.getFileDirParams(
                    volumeID: currentVolumeID,
                    directoryID: parentAFPDirID,
                    path: afpName
                )
            }
            if info.parentDirectoryID == 0 {
                info.parentDirectoryID = parentAFPDirID
            }
            if info.name.isEmpty {
                info.name = afpName
            }
            let item = withOwnLength(AFPFuseItem(from: info, parentDirectoryID: parentAFPDirID))
            cache.upsert(item, lookedUpAs: afpName)
            let entry = makeEntryOut(for: item)
            return FuseOutHeader.encodeSuccess(unique: header.unique, payload: entry.encode())
        } catch {
            if !AFPConnectionLoss.isLoss(error) && !(error is AFPFuseReconnectError) {
                cache.remove(parentAFPDirID: parentAFPDirID, name: afpName)
            }
            return encodeAFPError(error, unique: header.unique, name: afpName)
        }
    }

    private func handleGetattr(header: FuseInHeader) async -> Data {
        if header.nodeid == FuseProtocolConstants.rootNodeID {
            if let root = try? await refreshRootItem() {
                let out = FuseAttrOut(attrValid: config.attrTimeoutSeconds, attr: makeAttr(for: root))
                return FuseOutHeader.encodeSuccess(unique: header.unique, payload: out.encode())
            }
            let fallback = cache.get(fuseNodeID: FuseProtocolConstants.rootNodeID)
                ?? AFPFuseItem.root(name: config.volumeName)
            let out = FuseAttrOut(attrValid: config.attrTimeoutSeconds, attr: makeAttr(for: fallback))
            return FuseOutHeader.encodeSuccess(unique: header.unique, payload: out.encode())
        }

        guard let cached = cache.get(fuseNodeID: header.nodeid) else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .enoent)
        }

        do {
            var info = try await performWithReconnect(.safeToRepeat) {
                try await client.getFileDirParams(
                    volumeID: currentVolumeID,
                    directoryID: cached.parentDirectoryID,
                    path: cached.name
                )
            }
            if info.parentDirectoryID == 0 { info.parentDirectoryID = cached.parentDirectoryID }
            if info.name.isEmpty { info.name = cached.name }
            let refreshed = withOwnLength(AFPFuseItem(from: info, parentDirectoryID: cached.parentDirectoryID))
            cache.upsert(refreshed)
            let out = FuseAttrOut(attrValid: config.attrTimeoutSeconds, attr: makeAttr(for: refreshed))
            return FuseOutHeader.encodeSuccess(unique: header.unique, payload: out.encode())
        } catch {
            return encodeAFPError(error, unique: header.unique)
        }
    }

    /// An item as the server describes it, but with our own record of its length while we write to it.
    ///
    /// The server answers from its catalog, and a Mac brings the entry of an open file up to date only when the file is
    /// flushed or closed (*Inside Macintosh: Files*, PBFlushFile). The kernel takes the length as the end of the file,
    /// so with the older one a program that appends would overwrite what it has just written.
    private func withOwnLength(_ item: AFPFuseItem) -> AFPFuseItem {
        guard resizedWhileOpen[item.fuseNodeID] != nil, let own = cache.get(fuseNodeID: item.fuseNodeID) else { return item }
        var item = item
        item.dataForkLength = own.dataForkLength
        return item
    }

    private func refreshRootItem() async throws -> AFPFuseItem {
        let info = try await performWithReconnect(.safeToRepeat) {
            try await client.getFileDirParams(
                volumeID: currentVolumeID,
                directoryID: 2,
                path: ""
            )
        }
        let root = AFPFuseItem(from: info, parentDirectoryID: 1)
        cache.upsert(root)
        return root
    }

    // MARK: - SETATTR

    /// AFP 3.0 has FPWriteExt and FPSetForkParms with 64-bit lengths. Older servers have no forks past 2^31 - 1 bytes.
    private func maximumForkLength() async -> Int64 {
        await client.afpVersion >= .afp30 ? .max : Int64(Int32.max)
    }

    private func handleSetattr(header: FuseInHeader, payload: Data) async -> Data {
        guard !config.readOnly else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .erofs)
        }
        guard let req = FuseSetattrIn.decode(from: payload) else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .einval)
        }
        guard var item = cache.get(fuseNodeID: header.nodeid) else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .enoent)
        }

        do {
            // Truncate / resize data fork
            if (req.valid & FuseProtocolConstants.fattrSize) != 0 {
                datesToRestore[header.nodeid] = nil
                guard !item.isDirectory else {
                    return FuseOutHeader.encodeError(unique: header.unique, errno: .eisdir)
                }
                guard let newSize = Int64(exactly: req.size), newSize <= (await maximumForkLength()) else {
                    return FuseOutHeader.encodeError(unique: header.unique, errno: .efbig)
                }
                if (req.valid & FuseProtocolConstants.fattrFH) != 0,
                   let openDesc = openFileDescriptors[req.fh],
                   openDesc.writable {
                    try await performWithReconnect(.mustNotRepeat) {
                        let forkRef = try await ensureValidFork(for: req.fh, requireWrite: true)
                        try await client.setForkParams(forkRef, length: newSize, resourceFork: false)
                    }
                    resizedWhileOpen[header.nodeid, default: 0] += 1
                } else {
                    try await performWithReconnect(.mustNotRepeat) {
                        let ref = try await client.openFork(
                            volumeID: currentVolumeID,
                            directoryID: item.parentDirectoryID,
                            path: item.name,
                            resourceFork: false,
                            accessMode: .readWrite
                        )
                        do {
                            try await client.setForkParams(ref, length: newSize, resourceFork: false)
                            try await client.closeFork(ref)
                        } catch {
                            try? await client.closeFork(ref)
                            throw error
                        }
                    }
                }
                if var fresh = cache.get(fuseNodeID: header.nodeid) {
                    fresh.dataForkLength = newSize
                    cache.upsert(fresh)
                    item = fresh
                } else {
                    item.dataForkLength = newSize
                }
            }

            // Modification timestamp
            if (req.valid & (FuseProtocolConstants.fattrMtime | FuseProtocolConstants.fattrMtimeNow)) != 0 {
                let newMtime = (req.valid & FuseProtocolConstants.fattrMtimeNow) != 0
                    ? Date()
                    : Date(timeIntervalSince1970: TimeInterval(req.mtime))
                try await sendModificationDate(newMtime, of: item)
                // Also when the file is being closed at this moment, or the older date would win.
                if datesToRestore[header.nodeid] != nil
                    || openFileDescriptors.values.contains(where: { $0.writable && $0.fuseNodeID == header.nodeid }) {
                    datesToRestore[header.nodeid] = newMtime
                }
                if var fresh = cache.get(fuseNodeID: header.nodeid) {
                    fresh.modificationDate = newMtime
                    cache.upsert(fresh)
                    item = fresh
                } else {
                    item.modificationDate = newMtime
                }
            }

            // Mode write-bit maps to AFP writeInhibit (Classic Mac Locked bit) on files
            if (req.valid & FuseProtocolConstants.fattrMode) != 0, !item.isDirectory {
                let wantWritable = (req.mode & 0o200) != 0
                let currentlyLocked = item.attributes.contains(.writeInhibit)
                if wantWritable == currentlyLocked {
                    try await performWithReconnect(.mustNotRepeat) {
                        try await client.setAttributes(
                            volumeID: currentVolumeID,
                            directoryID: item.parentDirectoryID,
                            path: item.name,
                            isDirectory: false,
                            attributes: .writeInhibit,
                            set: !wantWritable
                        )
                    }
                    if var fresh = cache.get(fuseNodeID: header.nodeid) {
                        if wantWritable {
                            fresh.attributes.remove(.writeInhibit)
                        } else {
                            fresh.attributes.insert(.writeInhibit)
                        }
                        cache.upsert(fresh)
                        item = fresh
                    } else {
                        if wantWritable {
                            item.attributes.remove(.writeInhibit)
                        } else {
                            item.attributes.insert(.writeInhibit)
                        }
                    }
                }
            }

            // Re-fetch or return updated attributes
            let out = FuseAttrOut(attrValid: config.attrTimeoutSeconds, attr: makeAttr(for: item))
            return FuseOutHeader.encodeSuccess(unique: header.unique, payload: out.encode())
        } catch {
            return encodeAFPError(error, unique: header.unique)
        }
    }

    /// Sets a modification date with FPSetFileDirParms.
    private func sendModificationDate(_ date: Date, of item: AFPFuseItem) async throws {
        try await performWithReconnect(.mustNotRepeat) {
            try await client.setFileDirParams(
                volumeID: currentVolumeID,
                directoryID: item.afpNodeID == 2 ? 2 : item.parentDirectoryID,
                path: item.afpNodeID == 2 ? "" : item.name,
                modificationDate: date
            )
        }
    }

    /// Sets a date again that was set while the file was open for writing.
    ///
    /// `cp -p`, `tar x` and file managers set the date before they close the file. *Inside AppleTalk,
    /// 2nd Ed.*, Ch. 13, FPCloseFork: "If the fork had been written to, the file's modification date will
    /// be set to the server's clock at this time"; the same holds for FPFlushFork.
    private func restoreDate(of fuseNodeID: UInt64) async {
        guard let date = datesToRestore[fuseNodeID], let item = cache.get(fuseNodeID: fuseNodeID) else { return }
        do {
            try await sendModificationDate(date, of: item)
        } catch {
            logger.warning("The date of '\(item.name)' was not kept: \(error)")
        }
    }

    // MARK: - Directory Enumeration

    private func handleOpendir(header: FuseInHeader) async -> Data {
        let afpDirID = AFPFuseItemCache.afpDirectoryID(forFuseNodeID: header.nodeid)
        let parentFuseID: UInt64 = {
            if header.nodeid == FuseProtocolConstants.rootNodeID {
                return FuseProtocolConstants.rootNodeID
            }
            if let dirItem = cache.get(fuseNodeID: header.nodeid) {
                return dirItem.parentDirectoryID == 2
                    ? FuseProtocolConstants.rootNodeID
                    : UInt64(dirItem.parentDirectoryID)
            }
            return FuseProtocolConstants.rootNodeID
        }()

        do {
            let children = try await performWithReconnect(.safeToRepeat) {
                try await client.enumerate(volumeID: currentVolumeID, directoryID: afpDirID)
            }
            var entries: [DirSnapshotEntry] = [
                DirSnapshotEntry(ino: header.nodeid, type: FuseProtocolConstants.dtDir, name: ".", item: nil),
                DirSnapshotEntry(ino: parentFuseID, type: FuseProtocolConstants.dtDir, name: "..", item: nil),
            ]

            for child in children {
                let item = withOwnLength(AFPFuseItem(from: child, parentDirectoryID: afpDirID))
                cache.upsert(item)
                let posixName = afpNameToPosix(item.name)
                let dtype = item.isDirectory ? FuseProtocolConstants.dtDir : FuseProtocolConstants.dtReg
                entries.append(DirSnapshotEntry(ino: item.fuseNodeID, type: dtype, name: posixName, item: item))
            }

            let fh = allocateHandleID()
            openDirs[fh] = OpenDirHandle(fh: fh, fuseNodeID: header.nodeid, entries: entries)
            let out = FuseOpenOut(fh: fh)
            return FuseOutHeader.encodeSuccess(unique: header.unique, payload: out.encode())
        } catch {
            return encodeAFPError(error, unique: header.unique)
        }
    }

    private func handleReaddir(header: FuseInHeader, payload: Data, plus: Bool) -> Data {
        guard let req = FuseReadIn.decode(from: payload) else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .einval)
        }
        guard let dirHandle = openDirs[req.fh] else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .ebadf)
        }

        let maxBytes = Int(req.size)
        var out = Data()
        // `lseek` lets a program choose any offset. Past the end there is nothing to list.
        guard req.offset < UInt64(dirHandle.entries.count) else {
            return FuseOutHeader.encodeSuccess(unique: header.unique, payload: out)
        }

        for idx in Int(req.offset)..<dirHandle.entries.count {
            let entry = dirHandle.entries[idx]
            let nextOffset = UInt64(idx + 1)
            let nameByteCount = entry.name.utf8.count
            if plus {
                let needed = FuseDirentEncoder.encodedPlusSize(nameByteCount: nameByteCount)
                if out.count + needed > maxBytes { break }
                let entryOut: FuseEntryOut
                if let item = entry.item {
                    // The file may have been written to since the folder was read, and the cache then knows more.
                    entryOut = makeEntryOut(for: cache.get(fuseNodeID: item.fuseNodeID) ?? item)
                } else {
                    // "." and ".." in READDIRPLUS carry nodeid = 0 so kernel skips refcount bump
                    let dirAttr = FuseAttr(
                        ino: entry.ino,
                        size: 0,
                        blocks: 0,
                        atime: 0,
                        mtime: 0,
                        ctime: 0,
                        mode: FuseProtocolConstants.sIfDir | (config.readOnly ? 0o555 : 0o755),
                        nlink: 2,
                        uid: config.uid,
                        gid: config.gid
                    )
                    entryOut = FuseEntryOut(nodeid: 0, generation: 0, entryValid: 0, attrValid: 0, attr: dirAttr)
                }
                FuseDirentEncoder.appendDirentPlus(
                    to: &out,
                    entry: entryOut,
                    ino: entry.ino,
                    off: nextOffset,
                    type: entry.type,
                    name: entry.name
                )
            } else {
                let needed = FuseDirentEncoder.encodedSize(nameByteCount: nameByteCount)
                if out.count + needed > maxBytes { break }
                FuseDirentEncoder.appendDirent(
                    to: &out,
                    ino: entry.ino,
                    off: nextOffset,
                    type: entry.type,
                    name: entry.name
                )
            }
        }

        return FuseOutHeader.encodeSuccess(unique: header.unique, payload: out)
    }

    private func handleReleasedir(header: FuseInHeader, payload: Data) -> Data {
        if let req = FuseReleaseIn.decode(from: payload) {
            openDirs.removeValue(forKey: req.fh)
        }
        return FuseOutHeader.encodeSuccess(unique: header.unique)
    }

    // MARK: - File Open / Create / Read / Write / Flush / Release

    private func handleOpen(header: FuseInHeader, payload: Data) async -> Data {
        guard let req = FuseOpenIn.decode(from: payload) else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .einval)
        }
        guard var item = cache.get(fuseNodeID: header.nodeid) else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .enoent)
        }
        guard !item.isDirectory else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .eisdir)
        }

        let accMode = req.flags & FuseProtocolConstants.oAccMode
        let wantsWrite = (accMode == FuseProtocolConstants.oWrOnly || accMode == FuseProtocolConstants.oRdWr)
            || (req.flags & FuseProtocolConstants.oTrunc) != 0
        if wantsWrite && config.readOnly {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .erofs)
        }

        let afpMode = Self.accessMode(writable: wantsWrite)
        let wantsTrunc = wantsWrite && (req.flags & FuseProtocolConstants.oTrunc) != 0
        do {
            let (forkRef, openGen): (UInt16, UInt64) = try await performWithReconnect(.safeToRepeat) {
                let gen = reconnectGeneration
                let ref = try await client.openFork(
                    volumeID: currentVolumeID,
                    directoryID: item.parentDirectoryID,
                    path: item.name,
                    resourceFork: false,
                    accessMode: afpMode
                )
                if wantsTrunc {
                    do {
                        try await client.setForkParams(ref, length: 0, resourceFork: false)
                    } catch {
                        try? await client.closeFork(ref)
                        throw error
                    }
                }
                return (ref, gen)
            }

            if wantsTrunc {
                resizedWhileOpen[header.nodeid, default: 0] += 1
                if var fresh = cache.get(fuseNodeID: header.nodeid) {
                    fresh.dataForkLength = 0
                    cache.upsert(fresh)
                    item = fresh
                }
            }

            let fh = allocateHandleID()
            openFileDescriptors[fh] = OpenFileDescriptor(
                fh: fh,
                fuseNodeID: header.nodeid,
                parentDirectoryID: item.parentDirectoryID,
                name: item.name,
                writable: wantsWrite,
                creationDate: item.creationDate
            )
            if reconnectGeneration == openGen {
                openForks[fh] = OpenForkBinding(forkRefNum: forkRef, generation: openGen)
            }
            let out = FuseOpenOut(fh: fh)
            return FuseOutHeader.encodeSuccess(unique: header.unique, payload: out.encode())
        } catch {
            return encodeAFPError(error, unique: header.unique)
        }
    }

    private func handleCreate(header: FuseInHeader, payload: Data) async -> Data {
        guard !config.readOnly else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .erofs)
        }
        guard let req = FuseCreateIn.decode(from: payload), !req.name.isEmpty else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .einval)
        }

        let parentAFPDirID = AFPFuseItemCache.afpDirectoryID(forFuseNodeID: header.nodeid)
        let afpName = posixNameToAFP(req.name)

        do {
            let (infoRaw, forkRef, openGen): (AFPFileInfo, UInt16, UInt64) = try await performWithReconnect(.mustNotRepeat) {
                let gen = reconnectGeneration
                try await client.createFile(volumeID: currentVolumeID, directoryID: parentAFPDirID, name: afpName)
                let info = try await client.getFileDirParams(volumeID: currentVolumeID, directoryID: parentAFPDirID, path: afpName)
                let ref = try await client.openFork(
                    volumeID: currentVolumeID,
                    directoryID: parentAFPDirID,
                    path: afpName,
                    resourceFork: false,
                    accessMode: .readWrite
                )
                return (info, ref, gen)
            }
            var info = infoRaw
            if info.parentDirectoryID == 0 { info.parentDirectoryID = parentAFPDirID }
            if info.name.isEmpty { info.name = afpName }
            let item = AFPFuseItem(from: info, parentDirectoryID: parentAFPDirID)
            cache.upsert(item, lookedUpAs: afpName)

            let fh = allocateHandleID()
            openFileDescriptors[fh] = OpenFileDescriptor(
                fh: fh,
                fuseNodeID: item.fuseNodeID,
                parentDirectoryID: item.parentDirectoryID,
                name: item.name,
                writable: true,
                creationDate: item.creationDate
            )
            if reconnectGeneration == openGen {
                openForks[fh] = OpenForkBinding(forkRefNum: forkRef, generation: openGen)
            }

            var body = makeEntryOut(for: item).encode()
            body.append(FuseOpenOut(fh: fh).encode())
            return FuseOutHeader.encodeSuccess(unique: header.unique, payload: body)
        } catch {
            return encodeAFPError(error, unique: header.unique, name: afpName)
        }
    }

    private func handleRead(header: FuseInHeader, payload: Data) async -> Data {
        guard let req = FuseReadIn.decode(from: payload) else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .einval)
        }
        guard openFileDescriptors[req.fh] != nil else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .ebadf)
        }
        guard let offset = Int64(exactly: req.offset), let readLen = Int32(exactly: req.size) else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .einval)
        }
        guard readLen > 0 else {
            return FuseOutHeader.encodeSuccess(unique: header.unique, payload: Data())
        }

        do {
            let data = try await performWithReconnect(.safeToRepeat) {
                let forkRef = try await ensureValidFork(for: req.fh, requireWrite: false)
                // FPReadExt on AFP 3.0 and later. Older servers have no forks past 2^31 - 1 bytes,
                // and refuse an offset past it instead of reporting the end of the file.
                return try await client.readExt(forkRefNum: forkRef, offset: offset, length: readLen)
            }
            return FuseOutHeader.encodeSuccess(unique: header.unique, payload: data)
        } catch {
            return encodeAFPError(error, unique: header.unique)
        }
    }

    private func handleWrite(header: FuseInHeader, payload: Data) async -> Data {
        guard !config.readOnly else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .erofs)
        }
        guard let req = FuseWriteIn.decode(from: payload) else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .einval)
        }
        guard let descriptor = openFileDescriptors[req.fh] else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .ebadf)
        }
        guard descriptor.writable else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .ebadf)
        }
        let limit = await maximumForkLength()
        guard let offset = Int64(exactly: req.offset), offset <= limit - Int64(req.data.count) else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .efbig)
        }

        do {
            let written: Int = try await performWithReconnect(.mustNotRepeat) {
                let forkRef = try await ensureValidFork(for: req.fh, requireWrite: true)
                let generation = reconnectGeneration
                try await writeAll(req.data, forkRefNum: forkRef, offset: offset)
                if openFileDescriptors[req.fh]?.unflushedGeneration == nil {
                    openFileDescriptors[req.fh]?.unflushedGeneration = generation
                }
                return req.data.count
            }
            // A write after a date was set makes the file new again.
            datesToRestore[descriptor.fuseNodeID] = nil

            // Keep cached data fork length fresh for immediate getattr
            if var item = cache.get(fuseNodeID: descriptor.fuseNodeID) {
                let newEnd = offset + Int64(written)
                if newEnd > item.dataForkLength {
                    item.dataForkLength = newEnd
                    item.modificationDate = Date()
                    cache.upsert(item)
                }
                resizedWhileOpen[descriptor.fuseNodeID, default: 0] += 1
            }

            let out = FuseWriteOut(size: UInt32(written))
            return FuseOutHeader.encodeSuccess(unique: header.unique, payload: out.encode())
        } catch {
            return encodeAFPError(error, unique: header.unique)
        }
    }

    /// Handles FLUSH, sent for every `close(2)`, and FSYNC. `fh` is `nil` if the request was too short.
    private func handleFlush(header: FuseInHeader, fh: UInt64?) async -> Data {
        guard let fh else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .einval)
        }
        guard let descriptor = openFileDescriptors[fh], descriptor.writable else {
            return FuseOutHeader.encodeSuccess(unique: header.unique)
        }
        // Like fsync(2) on Linux, a loss is reported once, to the first flush or close after it.
        openFileDescriptors[fh]?.unflushedGeneration = nil
        // FPWrite only promises that the server has the bytes, FPFlushFork that they are on disk
        // (Inside AppleTalk, 2nd Ed., Ch. 13). The session that took these bytes ended before a
        // flush, perhaps because the server went down, so nobody knows whether they were kept.
        if let written = descriptor.unflushedGeneration, written != reconnectGeneration || needsReconnect {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .eio)
        }
        guard let binding = openForks[fh],
              binding.generation == reconnectGeneration else {
            return FuseOutHeader.encodeSuccess(unique: header.unique)
        }
        let resizes = resizedWhileOpen[descriptor.fuseNodeID]
        do {
            try await performWithReconnect(.mustNotRepeat) {
                try await client.flushFork(binding.forkRefNum)
            }
        } catch {
            return encodeAFPError(error, unique: header.unique)
        }
        // The server's catalog is right again, and it also has what others added to the file. Only a write that came
        // in during the flush still needs our own length.
        if resizedWhileOpen[descriptor.fuseNodeID] == resizes { resizedWhileOpen[descriptor.fuseNodeID] = nil }
        await restoreDate(of: descriptor.fuseNodeID)
        return FuseOutHeader.encodeSuccess(unique: header.unique)
    }

    private func handleRelease(header: FuseInHeader, payload: Data) async -> Data {
        guard let req = FuseReleaseIn.decode(from: payload) else {
            return FuseOutHeader.encodeSuccess(unique: header.unique)
        }
        let descriptor = openFileDescriptors.removeValue(forKey: req.fh)
        if let binding = openForks.removeValue(forKey: req.fh),
           binding.generation == reconnectGeneration {
            try? await client.closeFork(binding.forkRefNum)
            if let descriptor, descriptor.writable { await restoreDate(of: descriptor.fuseNodeID) }
        }
        if let nodeID = descriptor?.fuseNodeID, !openFileDescriptors.values.contains(where: { $0.writable && $0.fuseNodeID == nodeID }) {
            datesToRestore[nodeID] = nil
            resizedWhileOpen[nodeID] = nil
        }
        return FuseOutHeader.encodeSuccess(unique: header.unique)
    }

    // MARK: - MKDIR / UNLINK / RMDIR / RENAME

    private func handleMkdir(header: FuseInHeader, payload: Data) async -> Data {
        guard !config.readOnly else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .erofs)
        }
        guard let req = FuseMkdirIn.decode(from: payload), !req.name.isEmpty else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .einval)
        }

        let parentAFPDirID = AFPFuseItemCache.afpDirectoryID(forFuseNodeID: header.nodeid)
        let afpName = posixNameToAFP(req.name)

        do {
            let newDirID = try await performWithReconnect(.mustNotRepeat) {
                try await client.createDirectory(
                    volumeID: currentVolumeID,
                    directoryID: parentAFPDirID,
                    name: afpName
                )
            }
            let item: AFPFuseItem
            if var info = try? await performWithReconnect(.safeToRepeat, {
                try await client.getFileDirParams(volumeID: currentVolumeID, directoryID: parentAFPDirID, path: afpName)
            }) {
                if info.parentDirectoryID == 0 { info.parentDirectoryID = parentAFPDirID }
                if info.name.isEmpty { info.name = afpName }
                item = AFPFuseItem(from: info, parentDirectoryID: parentAFPDirID)
            } else {
                var fallback = AFPFileInfo(nodeID: newDirID, parentDirectoryID: parentAFPDirID, isDirectory: true, name: afpName)
                fallback.creationDate = Date()
                fallback.modificationDate = Date()
                item = AFPFuseItem(from: fallback, parentDirectoryID: parentAFPDirID)
            }
            cache.upsert(item, lookedUpAs: afpName)
            return FuseOutHeader.encodeSuccess(unique: header.unique, payload: makeEntryOut(for: item).encode())
        } catch {
            return encodeAFPError(error, unique: header.unique, name: afpName)
        }
    }

    private func handleDelete(header: FuseInHeader, payload: Data, expectDirectory: Bool) async -> Data {
        guard !config.readOnly else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .erofs)
        }
        guard let rawName = payload.readCString(at: 0), !rawName.isEmpty else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .einval)
        }

        let parentAFPDirID = AFPFuseItemCache.afpDirectoryID(forFuseNodeID: header.nodeid)
        let afpName = posixNameToAFP(rawName)

        if let existing = cache.get(parentAFPDirID: parentAFPDirID, name: afpName) {
            if expectDirectory && !existing.isDirectory {
                return FuseOutHeader.encodeError(unique: header.unique, errno: .enotdir)
            }
            if !expectDirectory && existing.isDirectory {
                return FuseOutHeader.encodeError(unique: header.unique, errno: .eisdir)
            }
        }

        do {
            try await performWithReconnect(.mustNotRepeat) {
                try await client.delete(volumeID: currentVolumeID, directoryID: parentAFPDirID, path: afpName)
            }
            if let existing = cache.get(parentAFPDirID: parentAFPDirID, name: afpName), existing.isDirectory {
                cache.removeChildren(ofParentAFPDirID: existing.afpNodeID)
            }
            cache.remove(parentAFPDirID: parentAFPDirID, name: afpName)
            return FuseOutHeader.encodeSuccess(unique: header.unique)
        } catch {
            return encodeAFPError(error, unique: header.unique)
        }
    }

    private func handleRename(header: FuseInHeader, payload: Data, isRename2: Bool) async -> Data {
        guard !config.readOnly else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .erofs)
        }
        guard let req = isRename2 ? FuseRenameIn.decodeRename2(from: payload) : FuseRenameIn.decodeRename1(from: payload),
              !req.oldName.isEmpty, !req.newName.isEmpty else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .einval)
        }
        if (req.flags & FuseProtocolConstants.renameExchange) != 0 {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .eopnotsupp)
        }

        let srcDirID = AFPFuseItemCache.afpDirectoryID(forFuseNodeID: header.nodeid)
        let dstDirID = AFPFuseItemCache.afpDirectoryID(forFuseNodeID: req.newDir)
        let srcAFPName = posixNameToAFP(req.oldName)
        let dstAFPName = posixNameToAFP(req.newName)

        do {
            try await performWithReconnect(.mustNotRepeat) {
                let source = AFPItemPlace(directoryID: srcDirID, name: srcAFPName)
                let target = AFPItemPlace(directoryID: dstDirID, name: dstAFPName)

                // POSIX rename overwrites existing destination unless RENAME_NOREPLACE is set.
                let existing = (req.flags & FuseProtocolConstants.renameNoReplace) == 0
                    ? try? await client.getFileDirParams(volumeID: currentVolumeID, directoryID: dstDirID, path: dstAFPName)
                    : nil
                guard let existing else {
                    try await mover.move(source, to: target)
                    return
                }
                let sourceInfo = try await client.getFileDirParams(
                    volumeID: currentVolumeID, directoryID: srcDirID, path: srcAFPName
                )
                // AFP names ignore case, so a rename that only changes case finds the source.
                if existing.nodeID == sourceInfo.nodeID && existing.isDirectory == sourceInfo.isDirectory {
                    try await mover.move(source, to: target)
                    return
                }
                try await mover.move(source, to: target, replacing: dstAFPName, isDirectory: existing.isDirectory)
                cache.remove(parentAFPDirID: dstDirID, name: dstAFPName)
            }

            if var moved = cache.get(parentAFPDirID: srcDirID, name: srcAFPName) {
                moved.parentDirectoryID = dstDirID
                moved.name = dstAFPName
                cache.upsert(moved)
            } else {
                cache.remove(parentAFPDirID: srcDirID, name: srcAFPName)
            }

            return FuseOutHeader.encodeSuccess(unique: header.unique)
        } catch {
            return encodeAFPError(error, unique: header.unique, name: dstAFPName)
        }
    }

    // MARK: - STATFS & ACCESS

    private func handleStatfs(header: FuseInHeader) async -> Data {
        do {
            let vol = try await performWithReconnect(.safeToRepeat) {
                try await client.getVolumeParams(currentVolumeID)
            }
            let bsize = max(UInt32(512), vol.blockSize)
            let totalBlocks = vol.totalBytes / UInt64(bsize)
            let freeBlocks = vol.freeBytes / UInt64(bsize)
            let out = FuseStatfsOut(
                blocks: totalBlocks,
                bfree: freeBlocks,
                bavail: freeBlocks,
                bsize: bsize,
                namelen: 31,
                frsize: bsize
            )
            return FuseOutHeader.encodeSuccess(unique: header.unique, payload: out.encode())
        } catch {
            return encodeAFPError(error, unique: header.unique)
        }
    }

    private func handleAccess(header: FuseInHeader, payload: Data) -> Data {
        guard payload.count >= 4 else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .einval)
        }
        let mask = payload.readLE32(at: 0)
        if config.readOnly && (mask & FuseProtocolConstants.wOK) != 0 {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .erofs)
        }
        return FuseOutHeader.encodeSuccess(unique: header.unique)
    }

    // MARK: - Extended Attributes (Classic Mac Resource Fork & FinderInfo)

    private func handleListxattr(header: FuseInHeader, payload: Data) async -> Data {
        guard let req = FuseGetxattrIn.decode(from: payload) else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .einval)
        }
        guard let item = cache.get(fuseNodeID: header.nodeid) else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .enoent)
        }

        var names: [String] = []
        if !item.isDirectory && item.resourceForkLength > 0 {
            names.append(AFPFuseXattrName.resourceFork)
        }
        if let fi = item.finderInfo, !fi.data.isEmpty {
            names.append(AFPFuseXattrName.finderInfo)
        }

        var listData = Data()
        for name in names {
            listData.append(contentsOf: name.utf8)
            listData.append(0)
        }

        if req.size == 0 {
            var out = Data(capacity: 8)
            out.appendLE32(UInt32(listData.count))
            out.appendLE32(0)
            return FuseOutHeader.encodeSuccess(unique: header.unique, payload: out)
        }
        if Int(req.size) < listData.count {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .erange)
        }
        return FuseOutHeader.encodeSuccess(unique: header.unique, payload: listData)
    }

    private func handleGetxattr(header: FuseInHeader, payload: Data) async -> Data {
        guard let req = FuseGetxattrIn.decode(from: payload) else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .einval)
        }
        guard let item = cache.get(fuseNodeID: header.nodeid) else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .enoent)
        }

        let xattrData: Data
        switch req.name {
        case AFPFuseXattrName.finderInfo:
            guard let fi = item.finderInfo, !fi.data.isEmpty else {
                return FuseOutHeader.encodeError(unique: header.unique, errno: .enodata)
            }
            xattrData = fi.data

        case AFPFuseXattrName.resourceFork:
            guard !item.isDirectory, item.resourceForkLength > 0 else {
                return FuseOutHeader.encodeError(unique: header.unique, errno: .enodata)
            }
            if req.size == 0 {
                var out = Data(capacity: 8)
                out.appendLE32(UInt32(clamping: item.resourceForkLength))
                out.appendLE32(0)
                return FuseOutHeader.encodeSuccess(unique: header.unique, payload: out)
            }
            // Linux asks for 64 KB at most, and a fork can have 2 GB: do not read what cannot be given.
            guard item.resourceForkLength <= Int64(req.size) else {
                return FuseOutHeader.encodeError(unique: header.unique, errno: .erange)
            }
            do {
                xattrData = try await performWithReconnect(.safeToRepeat) {
                    let ref = try await client.openFork(
                        volumeID: currentVolumeID,
                        directoryID: item.parentDirectoryID,
                        path: item.name,
                        resourceFork: true,
                        accessMode: .read
                    )
                    do {
                        let length = Int32(clamping: item.resourceForkLength)
                        let data = try await client.read(forkRefNum: ref, offset: 0, length: length)
                        try await client.closeFork(ref)
                        return data
                    } catch {
                        try? await client.closeFork(ref)
                        throw error
                    }
                }
            } catch {
                return encodeAFPError(error, unique: header.unique)
            }

        default:
            return FuseOutHeader.encodeError(unique: header.unique, errno: .enodata)
        }

        if req.size == 0 {
            var out = Data(capacity: 8)
            out.appendLE32(UInt32(xattrData.count))
            out.appendLE32(0)
            return FuseOutHeader.encodeSuccess(unique: header.unique, payload: out)
        }
        if Int(req.size) < xattrData.count {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .erange)
        }
        return FuseOutHeader.encodeSuccess(unique: header.unique, payload: xattrData)
    }

    /// The error when `setxattr(2)` may only create an attribute and it is there, or only replace it and it is missing.
    ///
    /// Asks the server, because another computer may have changed the file. AFP has no call that checks and writes in
    /// one step, so a change between this answer and the write is still lost.
    private func conflict(of request: FuseSetxattrIn, with item: AFPFuseItem) async throws -> FuseErrno? {
        let mustCreate = request.flags & FuseSetxattrIn.create != 0
        let mustReplace = request.flags & FuseSetxattrIn.replace != 0
        guard mustCreate || mustReplace,
              [AFPFuseXattrName.finderInfo, AFPFuseXattrName.resourceFork].contains(request.name) else { return nil }
        guard !(mustCreate && mustReplace) else { return .einval }

        let isRoot = item.afpNodeID == 2
        let info = try await performWithReconnect(.safeToRepeat) {
            try await client.getFileDirParams(
                volumeID: currentVolumeID,
                directoryID: isRoot ? 2 : item.parentDirectoryID,
                path: isRoot ? "" : item.name
            )
        }
        if request.name == AFPFuseXattrName.finderInfo {
            // Every file has Finder info on the server. While it is all zeros nobody has set it, so it can be created.
            let isSet = info.finderInfo?.data.contains { $0 != 0 } ?? false
            return mustCreate && isSet ? .eexist : nil
        }
        let isPresent = info.resourceForkLength > 0
        if mustCreate { return isPresent ? .eexist : nil }
        return isPresent ? nil : .enodata
    }

    private func handleSetxattr(header: FuseInHeader, payload: Data) async -> Data {
        guard !config.readOnly else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .erofs)
        }
        guard let req = FuseSetxattrIn.decode(from: payload) else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .einval)
        }
        guard let item = cache.get(fuseNodeID: header.nodeid) else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .enoent)
        }

        do {
            if let errno = try await conflict(of: req, with: item) {
                return FuseOutHeader.encodeError(unique: header.unique, errno: errno)
            }
            switch req.name {
            case AFPFuseXattrName.finderInfo:
                guard req.value.count == 32 else {
                    return FuseOutHeader.encodeError(unique: header.unique, errno: .einval)
                }
                let fi = FinderInfo(data: req.value)
                let afpDirID = item.afpNodeID == 2 ? UInt32(2) : item.parentDirectoryID
                let afpPath = item.afpNodeID == 2 ? "" : item.name
                try await performWithReconnect(.mustNotRepeat) {
                    try await client.setFileDirParams(
                        volumeID: currentVolumeID,
                        directoryID: afpDirID,
                        path: afpPath,
                        finderInfo: fi
                    )
                }
                if var fresh = cache.get(fuseNodeID: header.nodeid) {
                    fresh.finderInfo = fi
                    cache.upsert(fresh)
                }
                return FuseOutHeader.encodeSuccess(unique: header.unique)

            case AFPFuseXattrName.resourceFork:
                guard !item.isDirectory else {
                    return FuseOutHeader.encodeError(unique: header.unique, errno: .eisdir)
                }
                try await performWithReconnect(.mustNotRepeat) {
                    let ref = try await client.openFork(
                        volumeID: currentVolumeID,
                        directoryID: item.parentDirectoryID,
                        path: item.name,
                        resourceFork: true,
                        accessMode: .readWrite
                    )
                    do {
                        try await client.setForkParams(ref, length: 0, resourceFork: true)
                        try await writeAll(req.value, forkRefNum: ref, offset: 0)
                        try await client.flushFork(ref)
                        try await client.closeFork(ref)
                    } catch {
                        try? await client.closeFork(ref)
                        throw error
                    }
                }
                if var fresh = cache.get(fuseNodeID: header.nodeid) {
                    fresh.resourceForkLength = Int64(req.value.count)
                    cache.upsert(fresh)
                }
                return FuseOutHeader.encodeSuccess(unique: header.unique)

            default:
                return FuseOutHeader.encodeError(unique: header.unique, errno: .eopnotsupp)
            }
        } catch {
            return encodeAFPError(error, unique: header.unique)
        }
    }

    private func handleRemovexattr(header: FuseInHeader, payload: Data) async -> Data {
        guard !config.readOnly else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .erofs)
        }
        guard let name = payload.readCString(at: 0) else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .einval)
        }
        guard let item = cache.get(fuseNodeID: header.nodeid) else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .enoent)
        }

        guard name == AFPFuseXattrName.resourceFork, !item.isDirectory else {
            return FuseOutHeader.encodeError(unique: header.unique, errno: .enodata)
        }

        do {
            try await performWithReconnect(.mustNotRepeat) {
                let ref = try await client.openFork(
                    volumeID: currentVolumeID,
                    directoryID: item.parentDirectoryID,
                    path: item.name,
                    resourceFork: true,
                    accessMode: .readWrite
                )
                do {
                    try await client.setForkParams(ref, length: 0, resourceFork: true)
                    try await client.closeFork(ref)
                } catch {
                    try? await client.closeFork(ref)
                    throw error
                }
            }
            if var fresh = cache.get(fuseNodeID: header.nodeid) {
                fresh.resourceForkLength = 0
                cache.upsert(fresh)
            }
            return FuseOutHeader.encodeSuccess(unique: header.unique)
        } catch {
            return encodeAFPError(error, unique: header.unique)
        }
    }

    // MARK: - Write & Replace Helpers

    /// Writes all of `data` at `offset`.
    ///
    /// FPWrite returns `LastWritten`, the offset just past the last byte that the server took
    /// (*Inside AppleTalk, 2nd Ed.*, Ch. 13, FPWrite). Mac OS 8/9 File Sharing takes 4,608 of
    /// the 4,624 bytes that one ASP write can carry, so the next write starts at that offset.
    /// `writeExt` does that, and uses FPWriteExt on AFP 3.0 and later.
    private func writeAll(_ data: Data, forkRefNum: UInt16, offset: Int64) async throws {
        _ = try await client.writeExt(forkRefNum: forkRefNum, offset: offset, data: data)
    }

    /// Moves items within the volume, also over an existing one.
    private var mover: AFPItemMover {
        AFPItemMover(client: client) { self.currentVolumeID }
    }

    // MARK: - Attribute & Name Helpers

    private func allocateHandleID() -> UInt64 {
        let fh = nextHandleID
        nextHandleID &+= 1
        if nextHandleID == 0 { nextHandleID = 1 }
        return fh
    }

    /// Builds the entry of a reply that gives the kernel a reference to `item`. Call it only for
    /// an entry that is sent.
    private func makeEntryOut(for item: AFPFuseItem) -> FuseEntryOut {
        cache.addKernelLookup(item.fuseNodeID)
        // A long folder listing can push its own first entries out of the cache before they are
        // sent. The kernel uses their node IDs without LOOKUP. If the name now belongs to another
        // item, this one is gone from the server.
        if cache.get(fuseNodeID: item.fuseNodeID) == nil,
           cache.get(parentAFPDirID: item.parentDirectoryID, name: item.name) == nil {
            cache.upsert(item)
        }
        return makeEntry(for: item)
    }

    private func makeEntry(for item: AFPFuseItem) -> FuseEntryOut {
        FuseEntryOut(
            nodeid: item.fuseNodeID,
            generation: 1,
            entryValid: config.entryTimeoutSeconds,
            attrValid: config.attrTimeoutSeconds,
            attr: makeAttr(for: item)
        )
    }

    private func makeAttr(for item: AFPFuseItem) -> FuseAttr {
        let mtime = unixTimestamp(item.modificationDate ?? item.creationDate)
        let ctime = unixTimestamp(item.creationDate ?? item.modificationDate)
        let isWritable = !config.readOnly && !item.attributes.contains(.writeInhibit)
        let mode: UInt32
        let size: UInt64
        let nlink: UInt32
        if item.isDirectory {
            mode = FuseProtocolConstants.sIfDir | (isWritable ? 0o755 : 0o555)
            size = 0
            nlink = 2 + UInt32(item.offspringCount)
        } else {
            mode = FuseProtocolConstants.sIfReg | (isWritable ? 0o644 : 0o444)
            size = UInt64(max(0, item.dataForkLength))
            nlink = 1
        }
        let blocks = (size + 511) / 512
        return FuseAttr(
            ino: item.fuseNodeID,
            size: size,
            blocks: blocks,
            atime: mtime,
            mtime: mtime,
            ctime: ctime,
            mode: mode,
            nlink: nlink,
            uid: config.uid,
            gid: config.gid
        )
    }

    /// Seconds since 1970 as `fuse_attr` carries them: a signed `time64_t` in an unsigned field.
    /// Classic Mac dates start in 1904, AFP dates in 1931.
    private func unixTimestamp(_ date: Date?) -> UInt64 {
        guard let date, let seconds = Int64(exactly: date.timeIntervalSince1970.rounded(.down)) else { return 0 }
        return UInt64(bitPattern: seconds)
    }

    /// Classic Mac AFP names allow `/` (path separator is `:`), whereas POSIX uses `/`.
    /// Map `/` <-> `:` symmetrically at the FUSE boundary just like macOS HFS+/FSKit.
    public func afpNameToPosix(_ name: String) -> String {
        name.replacingScalars { $0 == "/" ? ":" : $0 }
    }

    public func posixNameToAFP(_ name: String) -> String {
        name.replacingScalars { $0 == ":" ? "/" : $0 }
    }

    /// Encodes the failure of a call that names an item `name`.
    ///
    /// AFP 2.x has no error for a name over 31 characters and answers `kFPParamErr` (*Inside
    /// AppleTalk*, "Catalog Node Names", ch. 13), where POSIX programs expect `ENAMETOOLONG`.
    private func encodeAFPError(_ error: any Error, unique: UInt64, name: String) -> Data {
        if case .afpError(let code, _)? = error as? AFPError, AFPResultCode(rawValue: code) == .paramErr,
           name.precomposedStringWithCanonicalMapping.unicodeScalars.count > 31 {
            return FuseOutHeader.encodeError(unique: unique, errno: .enametoolong)
        }
        return encodeAFPError(error, unique: unique)
    }

    private func encodeAFPError(_ error: any Error, unique: UInt64) -> Data {
        if let errnoErr = error as? FuseErrnoError {
            return FuseOutHeader.encodeError(unique: unique, errno: errnoErr.errno)
        }
        if let afpErr = error as? AFPError {
            switch afpErr {
            case .nameNotSupported:
                return FuseOutHeader.encodeError(unique: unique, errno: .eilseq)
            case .readOnlyMode:
                return FuseOutHeader.encodeError(unique: unique, errno: .erofs)
            case .afpError(let code, _):
                return FuseOutHeader.encodeError(unique: unique, errno: mapAFPCodeToLinuxErrno(code))
            default:
                return FuseOutHeader.encodeError(unique: unique, errno: .eio)
            }
        }
        return FuseOutHeader.encodeError(unique: unique, errno: .eio)
    }

    private func mapAFPCodeToLinuxErrno(_ code: Int32) -> FuseErrno {
        switch AFPResultCode(rawValue: code) {
        case .objectNotFound, .idNotFound, .itemNotFound, .dirNotFound:
            return .enoent
        case .objectExists:
            return .eexist
        case .accessDenied, .userNotAuth:
            return .eacces
        case .objectLocked:
            return .eperm
        case .dirNotEmpty:
            return .enotempty
        case .objectTypeErr:
            return .enotdir
        case .volLocked:
            return .erofs
        case .diskFull:
            return .enospc
        case .fileBusy, .denyConflict:
            return .ebusy
        case .paramErr:
            return .einval
        case .callNotSupported:
            return .enosys
        default:
            return .eio
        }
    }
}
