// AFPVolume.swift
// AfterTalkFS
//
// FSKit volume implementation for AFP 2.1/2.2 volumes

import Foundation
@preconcurrency import FSKit
import Logging
import AFPProtocol
import Shared
import Utilities

/// Connection credentials for auto-reconnection
struct AFPConnectionInfo: Sendable {
    enum Transport: Sendable {
        case tcp(host: String, port: UInt16)
        case appleTalk(interface: String, serverNet: UInt16, serverNode: UInt8, serverSocket: UInt8)
    }

    let transport: Transport
    let username: String
    let password: String
    let volumeName: String
    let volumePassword: String?
    let isGuest: Bool
    let isReadOnly: Bool

    init(
        host: String,
        port: UInt16,
        username: String,
        password: String,
        volumeName: String,
        volumePassword: String? = nil,
        isGuest: Bool,
        isReadOnly: Bool = false
    ) {
        self.transport = .tcp(host: host, port: port)
        self.username = username
        self.password = password
        self.volumeName = volumeName
        self.volumePassword = volumePassword
        self.isGuest = isGuest
        self.isReadOnly = isReadOnly
    }

    init(
        interface: String,
        serverNet: UInt16,
        serverNode: UInt8,
        serverSocket: UInt8,
        username: String,
        password: String,
        volumeName: String,
        volumePassword: String? = nil,
        isGuest: Bool,
        isReadOnly: Bool = false
    ) {
        self.transport = .appleTalk(interface: interface, serverNet: serverNet, serverNode: serverNode, serverSocket: serverSocket)
        self.username = username
        self.password = password
        self.volumeName = volumeName
        self.volumePassword = volumePassword
        self.isGuest = isGuest
        self.isReadOnly = isReadOnly
    }
}

/// Atomic actor to serialize reconnection attempts without TOCTOU races.
///
/// Tracks the last completed generation so concurrent callers failing on the same
/// stale generation coalesce into a single reconnect instead of tearing down a
/// freshly healed session.
private actor ReconnectCoordinator {
    private var inFlightTask: Task<Void, any Error>?
    private var completedGeneration: UInt64 = 0

    func reconnect(
        seenGeneration: UInt64,
        _ perform: @escaping @Sendable () async throws -> Void
    ) async throws {
        if completedGeneration > seenGeneration {
            return
        }
        if let existing = inFlightTask {
            try await existing.value
            return
        }

        let task = Task {
            try await perform()
        }
        inFlightTask = task
        do {
            try await task.value
            completedGeneration &+= 1
            inFlightTask = nil
        } catch {
            inFlightTask = nil
            throw error
        }
    }
}

/// Open AFP fork of an item
private struct OpenForkEntry {
    var forkRef: UInt16
    var writable: Bool
    var generation: UInt64
    /// The fork from before the file was also opened for writing. A read may still use it, so it
    /// stays open as long as this one.
    var readOnlyForkRef: UInt16?

    /// Every fork that closing the file must close.
    var forkRefs: [UInt16] { [forkRef] + (readOnlyForkRef.map { [$0] } ?? []) }
}

/// A write that the server acknowledged but has not been asked to put on disk yet.
private struct UnflushedWrite {
    /// The reconnect generation in which it was sent.
    let generation: UInt64
}

/// FSKit volume implementation for an AFP volume
final class AFPVolume: FSVolume, @unchecked Sendable {
    private let logger = Logger(label: "com.codebutler.aftertalk.fs.volume")

    // Synchronization lock for volume mutable state (afpVolumeID, openForks, rootItem, reconnectGeneration)
    private let stateLock = NSLock()

    private let client: AFPClient
    private var _afpVolumeID: UInt16
    private var _reconnectGeneration: UInt64 = 0
    private var _needsReconnect: Bool = false
    private var _rootItem: AFPItem?
    private var _openForks: [UInt32: OpenForkEntry] = [:]
    private var _directoryVerifiers: [UInt32: UInt64] = [:]
    private var _listings = DirectoryListingCache<AFPItem>()
    /// By node ID, the oldest write that no flush has confirmed.
    private var _unflushedWrites: [UInt32: UnflushedWrite] = [:]
    /// By node ID, the open files with writes that may be lost, and whether a sync of the volume has
    /// reported it. Only closing the file removes an entry: a later flush confirms later writes only.
    private var _lostWrites: [UInt32: Bool] = [:]
    private var _totalBytes: UInt64
    private var _freeBytes: UInt64
    /// When the server was last asked for `_freeBytes`.
    private var _spaceCheckedAt = Date()

    let afpVolumeName: String
    private let connectionInfo: AFPConnectionInfo
    private let reconnectCoordinator = ReconnectCoordinator()
    private let itemCache = AFPItemCache()
    private let dsStoreCache = DSStoreCache()
    private let appleDoubleHelper: AppleDoubleHelper

    private static let rootDirectoryID: UInt32 = 2
    private static let itemCacheTTL: TimeInterval = 15.0
    private static let refreshInterval: TimeInterval = 30.0
    /// How long an item's size and dates are served without asking the server again.
    private static let attributeLifetime: TimeInterval = 3.0
    private static let writeChunkSize = 64 * 1024
    /// How long the volume's free space is served without asking the server again.
    private static let spaceLifetime: TimeInterval = 5.0

    // The one place where names change between macOS and the server. An AFP name may hold "/" and never ":", its
    // path separator (*Inside AppleTalk, 2nd Ed.*, Ch. 13); on macOS it is the other way round, so the two swap
    // places, as they do on HFS disks. Everything inside this class, the item cache included, has AFP names.

    /// The server's name for a file that macOS calls `name`. Throws for a name that is not valid UTF-8: no file on the
    /// server has it, and an empty name would mean the folder itself.
    private static func serverName(_ name: FSFileName) throws -> String {
        guard let string = name.string, !string.isEmpty else { throw POSIXError(.EILSEQ) }
        return AFPPath.typed(string)
    }

    /// What macOS calls a file that the server calls `name`.
    private static func localName(_ name: String) -> FSFileName {
        FSFileName(string: AFPPath.typed(name))
    }

    /// Asks the server how much space is free, in the background, unless it was asked a moment ago.
    private func refreshSpaceIfStale() {
        let isStale = withStateLock { () -> Bool in
            guard !_needsReconnect, Date().timeIntervalSince(_spaceCheckedAt) >= Self.spaceLifetime else { return false }
            _spaceCheckedAt = Date()
            return true
        }
        guard isStale else { return }
        Task.detached { [weak self] in
            // The last known numbers stay when the server does not answer.
            guard let self, let space = try? await self.client.getVolumeParams(self.currentVolumeID),
                  space.totalBytes > 0 else { return }
            self.withStateLock {
                self._totalBytes = space.totalBytes
                self._freeBytes = space.freeBytes
            }
        }
    }

    private func withStateLock<T>(_ body: () -> T) -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return body()
    }

    private var currentVolumeID: UInt16 {
        withStateLock { _afpVolumeID }
    }

    private var currentGeneration: UInt64 {
        withStateLock { _reconnectGeneration }
    }

    private func directoryVerifier(for dirNodeID: UInt32) -> FSDirectoryVerifier {
        let value = withStateLock { _directoryVerifiers[dirNodeID] ?? 1 }
        return FSDirectoryVerifier(rawValue: value)
    }

    private func bumpDirectoryVerifier(for dir: AFPItem) {
        withStateLock {
            let next = (_directoryVerifiers[dir.nodeID] ?? 1) &+ 1
            _directoryVerifiers[dir.nodeID] = next == 0 ? 1 : next
        }
        dir.modificationDate = Date()
        itemCache.update(dir)
    }

    init(
        volumeID: FSVolume.Identifier,
        volumeName: FSFileName,
        client: AFPClient,
        afpVolumeID: UInt16,
        connectionInfo: AFPConnectionInfo,
        initialTotalBytes: UInt64? = nil,
        initialFreeBytes: UInt64? = nil
    ) {
        self.client = client
        self._afpVolumeID = afpVolumeID
        self._totalBytes = initialTotalBytes ?? (1_000_000 * 4096)
        self._freeBytes = initialFreeBytes ?? (500_000 * 4096)
        self.afpVolumeName = volumeName.string ?? "AFP Volume"
        self.connectionInfo = connectionInfo
        self.appleDoubleHelper = AppleDoubleHelper(client: client, cacheTTL: 60)

        super.init(volumeID: volumeID, volumeName: volumeName)
    }

    // MARK: - Error Mapping

    private func mapErrorToPOSIX(_ error: any Error) -> any Error {
        if error is POSIXError {
            return error
        }
        if let afpError = error as? AFPError {
            switch afpError {
            case .afpError(let code, _):
                let errnoVal = AFPResultCode.toPOSIXErrno(code)
                if let posixCode = POSIXErrorCode(rawValue: errnoVal) {
                    return POSIXError(posixCode)
                }
                return POSIXError(.EIO)
            case .nameNotSupported:
                return POSIXError(.EILSEQ)
            case .readOnlyMode:
                return POSIXError(.EROFS)
            case .notConnected, .connectionFailed:
                return POSIXError(.EIO)
            case .authenticationFailed, .unsupportedUAM, .cleartextPasswordRequired:
                return POSIXError(.EACCES)
            case .protocolError, .unsupportedVersion:
                return POSIXError(.EIO)
            }
        }
        return POSIXError(.EIO)
    }

    // MARK: - Auto-Reconnection

    /// Determines whether an error indicates transport or AFP/ASP/DSI session loss
    /// that warrants reconnecting the FSKit volume session.
    ///
    /// Covers DSI-over-TCP framing/session drops (AFP over TCP/DSI spec Ch. 1),
    /// AppleTalk ATP transaction timeouts after retry exhaustion (*Inside AppleTalk,
    /// 2nd Ed.*, Ch. 9 pp. 9-12–9-15 & Ch. 11), AARP link verification failures,
    /// AFP session-loss result codes (`kFPSessClsd` -5022, `kFPServerGoingDown` -5027,
    /// `kFPNoServer` -5016; *Inside AppleTalk*, Ch. 13), POSIX socket disconnects,
    /// and XPC helper interruptions.
    private func isConnectionError(_ error: any Error) -> Bool {
        let nsError = error as NSError
        // NSXPCConnectionInterrupted (4097) / NSXPCConnectionInvalid (4099): the helper went away.
        if nsError.domain == NSCocoaErrorDomain && (nsError.code == 4097 || nsError.code == 4099) {
            return true
        }
        if String(describing: error).contains("XPC connection") {
            return true
        }
        // Everything else is the same for the Linux mount.
        return AFPConnectionLoss.isLoss(error)
    }

    // FPWrite only promises that the server has the bytes, FPFlushFork that they are on disk
    // (*Inside AppleTalk, 2nd Ed.*, Ch. 13). If the session ended in between, perhaps because the
    // server went down, nobody knows whether they were kept.

    /// Whether writes went to a session that ended before they were flushed. Each loss is reported
    /// once here, and once more when the file is closed, because macOS also syncs volumes by
    /// itself and then nobody sees the answer.
    private func reportLostWrites() -> Bool {
        withStateLock {
            for nodeID in Array(_unflushedWrites.keys) {
                noteIfLost(nodeID: nodeID)
            }
            let found = _lostWrites.values.contains(false)
            _lostWrites = _lostWrites.mapValues { _ in true }
            return found
        }
    }

    /// Moves the unflushed write of a file to the lost ones if its session has ended. Call with the
    /// state lock held.
    private func noteIfLost(nodeID: UInt32) {
        guard let write = _unflushedWrites[nodeID],
              write.generation != _reconnectGeneration || _needsReconnect else { return }
        _unflushedWrites[nodeID] = nil
        _lostWrites[nodeID] = false
    }

    /// Forgets the unconfirmed writes to a file that is being closed, and returns whether they may
    /// be lost.
    private func takeLostWrites(nodeID: UInt32) -> Bool {
        withStateLock {
            noteIfLost(nodeID: nodeID)
            _unflushedWrites[nodeID] = nil
            return _lostWrites.removeValue(forKey: nodeID) != nil
        }
    }

    private func reconnect(seenGeneration: UInt64) async throws {
        try await reconnectCoordinator.reconnect(seenGeneration: seenGeneration) { [self] in
            logger.info("Reconnecting AFP volume '\(self.afpVolumeName)'...")
            try await Task.sleep(nanoseconds: 500_000_000)

            await self.client.setReadOnly(self.connectionInfo.isReadOnly)
            try await self.client.reconnect(
                username: self.connectionInfo.username,
                password: self.connectionInfo.password,
                isGuest: self.connectionInfo.isGuest
            )

            let newVolID = try await self.client.openVolume(
                name: self.connectionInfo.volumeName,
                password: self.connectionInfo.volumePassword
            )
            let volParams = try? await self.client.getVolumeParams(newVolID)

            self.withStateLock {
                self._afpVolumeID = newVolID
                self._reconnectGeneration &+= 1
                self._needsReconnect = false
                self._openForks.removeAll()
                self._listings.removeAll()
                self._rootItem = nil
                if let volParams, volParams.totalBytes > 0 {
                    self._totalBytes = volParams.totalBytes
                    self._freeBytes = volParams.freeBytes
                }
            }

            self.itemCache.clear()
            await self.appleDoubleHelper.clearCache()
            await self.dsStoreCache.clear()
            self.logger.info("Reconnection complete (volumeID=\(newVolID))")
        }
    }

    /// Whether an operation may be run a second time after a reconnect.
    enum RetryOnReconnect {
        /// Reading something. Running it again returns the same answer, so a
        /// dropped connection can be hidden from the caller.
        case safeToRepeat
        /// Changing something. A request that was in flight when the connection
        /// dropped may already have been carried out by the server, so running
        /// it again would apply it twice. The session reconnects, but the
        /// caller is told the operation's result is unknown.
        case mustNotRepeat
    }

    /// Runs an operation, reconnecting if the connection has gone away.
    /// The policy is required rather than defaulted so a mutation can never
    /// quietly inherit retry semantics.
    func withReconnect<T>(
        _ policy: RetryOnReconnect,
        _ operation: () async throws -> T
    ) async throws -> T {
        // If a prior reconnect failed after AFPClient.disconnect() cleared its local
        // session/volume state, proactively heal before dispatching so we don't fail
        // with kFPParamErr (-5019) instead of reconnecting.
        let (needsHeal, healGen) = withStateLock { (_needsReconnect, _reconnectGeneration) }
        if needsHeal {
            try await reconnect(seenGeneration: healGen)
        }

        let attemptGen = currentGeneration
        do {
            return try await operation()
        } catch {
            guard isConnectionError(error) else {
                throw error
            }
            let shouldMarkNeedsReconnect: Bool = withStateLock {
                if _reconnectGeneration == attemptGen {
                    _needsReconnect = true
                    _openForks.removeAll()
                    return true
                }
                return false
            }
            if shouldMarkNeedsReconnect {
                logger.debug("withReconnect: Connection lost (\(error)), reconnecting...")
            }
            try await reconnect(seenGeneration: attemptGen)
            switch policy {
            case .safeToRepeat:
                logger.debug("withReconnect: Reconnected, repeating the operation")
                return try await operation()
            case .mustNotRepeat:
                logger.error("withReconnect: Connection lost during a change; result unknown")
                throw NSError(
                    domain: NSPOSIXErrorDomain, code: Int(EIO),
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "The connection dropped while the change was in progress, so whether "
                            + "the server applied it is unknown. Check before trying again."
                    ]
                )
            }
        }
    }

    /// How a file is opened on the server. POSIX programs don't lock each other out by opening a
    /// file, so no deny modes are asked for (*Inside AppleTalk, 2nd Ed.*, Ch. 13, FPOpenFork): a
    /// fork that denies writing would also refuse the second fork this volume opens for a writer.
    private static func accessMode(writable: Bool) -> ForkAccessMode {
        writable ? .readWrite : .read
    }

    /// Reopen a fork transparently if the AFP session reconnected, or return existing valid forkRef
    private func ensureValidFork(for afpItem: AFPItem, requireWrite: Bool) async throws -> UInt16 {
        let state = withStateLock { () -> (entry: OpenForkEntry?, gen: UInt64) in
            (_openForks[afpItem.nodeID], _reconnectGeneration)
        }

        if let entry = state.entry, entry.generation == state.gen {
            if requireWrite && !entry.writable {
                throw POSIXError(.EBADF)
            }
            return entry.forkRef
        }

        // Session reconnected while item remained open: reopen fork transparently if item still has openModes
        let modes = afpItem.openModes
        guard !modes.isEmpty else {
            throw POSIXError(.EBADF)
        }
        if requireWrite && !modes.contains(.write) {
            throw POSIXError(.EBADF)
        }

        let accessMode = Self.accessMode(writable: modes.contains(.write))
        do {
            let (newForkRef, openGen): (UInt16, UInt64) = try await withReconnect(.safeToRepeat) {
                let gen = self.currentGeneration
                // While the session was away, another file may have taken this name. Servers may
                // number files anew after a restart, so only a different ID and creation date
                // mean another file.
                let current = try await self.client.getFileDirParams(
                    volumeID: self.currentVolumeID,
                    directoryID: afpItem.parentDirectoryID,
                    path: afpItem.name
                )
                guard current.nodeID == afpItem.nodeID || current.creationDate == afpItem.creationDate else {
                    throw POSIXError(.ESTALE)
                }
                let ref = try await self.client.openFork(
                    volumeID: self.currentVolumeID,
                    directoryID: afpItem.parentDirectoryID,
                    path: afpItem.name,
                    resourceFork: false,
                    accessMode: accessMode
                )
                return (ref, gen)
            }
            let installed: UInt16? = withStateLock {
                guard _reconnectGeneration == openGen else { return nil }
                // Several reads go on at once, and another one may have reopened the fork first. The one that it
                // stored stays, because nobody would close it if it were replaced.
                let earlier = _openForks[afpItem.nodeID].flatMap { $0.generation == openGen ? $0 : nil }
                if let earlier, earlier.writable || !modes.contains(.write) { return earlier.forkRef }
                _openForks[afpItem.nodeID] = OpenForkEntry(
                    forkRef: newForkRef,
                    writable: modes.contains(.write),
                    generation: openGen,
                    readOnlyForkRef: earlier?.forkRef
                )
                return newForkRef
            }
            if installed != newForkRef { try? await self.client.closeFork(newForkRef) }
            guard let installed else { throw POSIXError(.ESTALE) }
            return installed
        } catch {
            throw POSIXError(.ESTALE)
        }
    }

    /// The one item for a node of the server.
    private func item(for info: AFPFileInfo, volumeID: UInt16) -> AFPItem {
        let isWriting = withStateLock { _openForks[info.nodeID]?.writable == true }
        return itemCache.item(for: info, volumeID: volumeID, keepingLength: isWriting)
    }

    /// Refresh item metadata from server if stale (skips synthetic items)
    private func refreshItemIfStale(_ afpItem: AFPItem, maximumAge: TimeInterval = AFPVolume.refreshInterval) async throws {
        guard !afpItem.isSyntheticAppleDouble && !afpItem.isSyntheticDSStore else { return }

        let timeSinceLastRefresh = Date().timeIntervalSince(afpItem.lastRefreshed)
        guard timeSinceLastRefresh >= maximumAge else { return }

        // While this Mac writes the file, its own record of the length is newer than the server's
        // catalog entry.
        let isWriting = withStateLock { _openForks[afpItem.nodeID]?.writable == true }
        guard !isWriting else { return }
        let lengthBefore = afpItem.dataForkLength

        let currentInfo = try await serverInfo(of: afpItem)

        // A write or truncation that finished meanwhile is newer than this answer.
        guard afpItem.dataForkLength == lengthBefore else { return }
        afpItem.lastRefreshed = Date()
        if currentInfo.modificationDate != afpItem.modificationDate ||
           currentInfo.dataForkLength != afpItem.dataForkLength ||
           currentInfo.resourceForkLength != afpItem.resourceForkLength ||
           currentInfo.finderInfo?.data != afpItem.finderInfo?.data {
            afpItem.update(from: currentInfo)
            itemCache.update(afpItem)
        }
    }

    /// What the server says about the item now.
    private func serverInfo(of afpItem: AFPItem) async throws -> AFPFileInfo {
        let place = Self.place(of: afpItem)
        return try await withReconnect(.safeToRepeat) {
            try await self.client.getFileDirParams(
                volumeID: self.currentVolumeID, directoryID: place.directoryID, path: place.path
            )
        }
    }
}

// MARK: - FSVolume.PathConfOperations

extension AFPVolume: FSVolume.PathConfOperations {
    var maximumLinkCount: Int { 1 }
    var maximumNameLength: Int { 31 }
    var maximumFileSizeInBits: Int { 31 }
    var maxFileSize: UInt64 { UInt64(Int32.max) }
    var restrictsOwnershipChanges: Bool { true }
    var truncatesLongNames: Bool { false }
}

// MARK: - FSVolume.Operations

extension AFPVolume: FSVolume.Operations {

    var supportedVolumeCapabilities: FSVolume.SupportedCapabilities {
        let caps = FSVolume.SupportedCapabilities()
        caps.supportsHardLinks = false
        caps.supportsSymbolicLinks = false
        caps.supportsPersistentObjectIDs = true
        caps.supportsHiddenFiles = true
        caps.supports64BitObjectIDs = false
        return caps
    }

    var volumeStatistics: FSStatFSResult {
        refreshSpaceIfStale()
        let blockSize: Int = 4096
        let (totalBytes, freeBytes) = withStateLock { (_totalBytes, _freeBytes) }
        let totalBlocks = max(1, totalBytes / UInt64(blockSize))
        let freeBlocks = min(totalBlocks, freeBytes / UInt64(blockSize))
        let stats = FSStatFSResult(fileSystemTypeName: "aft")
        stats.blockSize = blockSize
        stats.ioSize = blockSize
        stats.totalBlocks = totalBlocks
        stats.usedBlocks = totalBlocks - freeBlocks
        stats.freeBlocks = freeBlocks
        stats.availableBlocks = freeBlocks
        return stats
    }

    func activate(options: FSTaskOptions, replyHandler reply: @escaping (FSItem?, (any Error)?) -> Void) {
        let volID = currentVolumeID
        let root = AFPItem.rootItem(volumeID: volID, volumeName: afpVolumeName)
        itemCache.cache(root)
        withStateLock { _rootItem = root }
        reply(root, nil)
    }

    func deactivate(options: FSDeactivateOptions, replyHandler reply: @escaping ((any Error)?) -> Void) {
        logger.info("Deactivating volume '\(self.afpVolumeName)'")

        let sendableReply = unsafeBitCast(reply, to: (@Sendable ((any Error)?) -> Void).self)
        Task.detached { [weak self] in
            guard let self = self else {
                sendableReply(nil)
                return
            }

            let (forksToClose, volID) = self.withStateLock { () -> ([UInt16], UInt16) in
                let refs = self._openForks.values.flatMap(\.forkRefs)
                self._openForks.removeAll()
                self._rootItem = nil
                return (refs, self._afpVolumeID)
            }

            for forkRef in forksToClose {
                try? await self.client.closeFork(forkRef)
            }
            try? await self.client.closeVolume(volID)
            await self.client.disconnect()

            self.itemCache.clear()
            await self.dsStoreCache.clear()
            await self.appleDoubleHelper.clearCache()

            sendableReply(nil)
        }
    }

    func mount(options: FSTaskOptions, replyHandler reply: @escaping ((any Error)?) -> Void) {
        logger.info("Mounting volume '\(self.afpVolumeName)'")
        reply(nil)
    }

    func unmount(replyHandler reply: @escaping () -> Void) {
        logger.info("Unmounting volume '\(self.afpVolumeName)'")
        reply()
    }

    /// Asks the server to write its buffers to disk: FPFlushFork for each fork that is open for
    /// writing, then FPFlush for the volume (*Inside AppleTalk, 2nd Ed.*, Ch. 13).
    func synchronize(flags: FSSyncFlags, replyHandler reply: @escaping ((any Error)?) -> Void) {
        guard !connectionInfo.isReadOnly else {
            reply(nil)
            return
        }
        let sendableReply = unsafeBitCast(reply, to: (@Sendable ((any Error)?) -> Void).self)
        Task.detached { [weak self] in
            guard let self = self else {
                sendableReply(POSIXError(.EIO))
                return
            }
            guard !self.reportLostWrites() else {
                sendableReply(POSIXError(.EIO))
                return
            }
            do {
                try await self.withReconnect(.mustNotRepeat) {
                    let forks = self.withStateLock {
                        self._openForks.filter {
                            $0.value.writable && $0.value.generation == self._reconnectGeneration
                        }
                    }
                    for (nodeID, fork) in forks {
                        // Taken out first: a write that arrives during the flush needs its own.
                        // One of an earlier session stays, because this flush says nothing about it.
                        let write = self.withStateLock { () -> UnflushedWrite? in
                            guard self._unflushedWrites[nodeID]?.generation == fork.generation else { return nil }
                            return self._unflushedWrites.removeValue(forKey: nodeID)
                        }
                        do {
                            try await self.client.flushFork(fork.forkRef)
                        } catch {
                            if let write {
                                self.withStateLock { self._unflushedWrites[nodeID] = write }
                            }
                            throw error
                        }
                    }
                    try await self.client.flushVolume(self.currentVolumeID)
                }
                sendableReply(nil)
            } catch {
                sendableReply(self.mapErrorToPOSIX(error))
            }
        }
    }

    func getAttributes(_ request: FSItem.GetAttributesRequest, of item: FSItem, replyHandler reply: @escaping (FSItem.Attributes?, (any Error)?) -> Void) {
        guard let afpItem = item as? AFPItem else {
            reply(nil, POSIXError(.EINVAL))
            return
        }
        let sendableReply = unsafeBitCast(reply, to: (@Sendable (FSItem.Attributes?, (any Error)?) -> Void).self)
        Task.detached { [weak self] in
            do {
                try await self?.refreshItemIfStale(afpItem, maximumAge: Self.attributeLifetime)
            } catch let error as AFPError where error.isNotFound {
                sendableReply(nil, POSIXError(.ENOENT))
                return
            } catch {
                // The last known attributes are better than none while the server is away.
            }
            sendableReply(afpItem.buildAttributes(), nil)
        }
    }

    func setAttributes(_ request: FSItem.SetAttributesRequest, on item: FSItem, replyHandler reply: @escaping (FSItem.Attributes?, (any Error)?) -> Void) {
        guard let afpItem = item as? AFPItem else {
            reply(nil, POSIXError(.EINVAL))
            return
        }

        // Check if caller requested a file size change (truncation/extension)
        guard request.isValid(.size) else {
            setDates(request, on: afpItem, replyHandler: reply)
            return
        }
        request.consumedAttributes.insert(.size)

        let requestedSize = request.size

        if afpItem.isSyntheticDSStore {
            let sendableReply = unsafeBitCast(reply, to: (@Sendable (FSItem.Attributes?, (any Error)?) -> Void).self)
            Task.detached { [weak self] in
                guard let self = self else {
                    sendableReply(nil, POSIXError(.EIO))
                    return
                }
                guard requestedSize <= UInt64(DSStoreCache.maxEntryBytes),
                      let newSize = await self.dsStoreCache.truncate(parentNodeID: afpItem.parentDirectoryID, to: Int(requestedSize)) else {
                    sendableReply(nil, POSIXError(.EFBIG))
                    return
                }
                afpItem.updateSizeAndModTime(newLength: Int64(newSize))
                sendableReply(afpItem.buildAttributes(), nil)
            }
            return
        }

        if afpItem.isSyntheticAppleDouble {
            reply(nil, POSIXError(.EACCES))
            return
        }

        guard requestedSize <= UInt64(Int32.max) else {
            reply(nil, POSIXError(.EFBIG))
            return
        }
        let targetLength = Int64(requestedSize)
        let dates = takeDates(from: request)

        let sendableReply = unsafeBitCast(reply, to: (@Sendable (FSItem.Attributes?, (any Error)?) -> Void).self)
        Task.detached { [weak self] in
            guard let self = self else {
                sendableReply(nil, POSIXError(.EIO))
                return
            }
            do {
                let existingEntry = self.withStateLock { self._openForks[afpItem.nodeID] }
                if let entry = existingEntry, entry.writable, entry.generation == self.currentGeneration {
                    try await self.withReconnect(.mustNotRepeat) {
                        try await self.client.setForkParams(entry.forkRef, length: targetLength)
                    }
                } else {
                    // Open temporarily for write, truncate, and await closeFork cleanly
                    try await self.withReconnect(.mustNotRepeat) {
                        let forkRef = try await self.client.openFork(
                            volumeID: self.currentVolumeID,
                            directoryID: afpItem.parentDirectoryID,
                            path: afpItem.name,
                            resourceFork: false,
                            accessMode: .readWrite
                        )
                        do {
                            try await self.client.setForkParams(forkRef, length: targetLength)
                            try? await self.client.closeFork(forkRef)
                        } catch {
                            try? await self.client.closeFork(forkRef)
                            throw error
                        }
                    }
                }

                afpItem.updateSizeAndModTime(newLength: Int64(targetLength))
                self.itemCache.update(afpItem)
                try await self.sendDates(dates, of: afpItem)
                sendableReply(afpItem.buildAttributes(), nil)
            } catch {
                sendableReply(nil, self.mapErrorToPOSIX(error))
            }
        }
    }

    /// The dates in a request, marked as taken care of.
    private func takeDates(from request: FSItem.SetAttributesRequest) -> (created: Date?, modified: Date?) {
        var dates: (created: Date?, modified: Date?) = (nil, nil)
        if request.isValid(.birthTime) {
            dates.created = Date(request.birthTime)
            request.consumedAttributes.insert(.birthTime)
        }
        if request.isValid(.modifyTime) {
            dates.modified = Date(request.modifyTime)
            request.consumedAttributes.insert(.modifyTime)
        }
        return dates
    }

    /// Sets the dates that `cp -p`, `touch`, `rsync` and Finder copies ask for. AFP keeps no owner, group, mode or
    /// access date of this kind, so the rest of the request changes nothing.
    private func setDates(
        _ request: FSItem.SetAttributesRequest,
        on afpItem: AFPItem,
        replyHandler reply: @escaping (FSItem.Attributes?, (any Error)?) -> Void
    ) {
        let dates = takeDates(from: request)
        guard dates.created != nil || dates.modified != nil,
              !afpItem.isSyntheticAppleDouble, !afpItem.isSyntheticDSStore else {
            reply(afpItem.buildAttributes(), nil)
            return
        }
        let sendableReply = unsafeBitCast(reply, to: (@Sendable (FSItem.Attributes?, (any Error)?) -> Void).self)
        Task.detached { [weak self] in
            guard let self else {
                sendableReply(nil, POSIXError(.EIO))
                return
            }
            do {
                try await self.sendDates(dates, of: afpItem)
                sendableReply(afpItem.buildAttributes(), nil)
            } catch {
                sendableReply(nil, self.mapErrorToPOSIX(error))
            }
        }
    }

    /// FPSetFileDirParms with the dates that are not `nil` (*Inside AppleTalk, 2nd Ed.*, Ch. 13).
    private func sendDates(_ dates: (created: Date?, modified: Date?), of afpItem: AFPItem) async throws {
        guard dates.created != nil || dates.modified != nil else { return }
        let place = Self.place(of: afpItem)
        try await withReconnect(.mustNotRepeat) {
            try await self.client.setFileDirParams(
                volumeID: self.currentVolumeID,
                directoryID: place.directoryID,
                path: place.path,
                creationDate: dates.created,
                modificationDate: dates.modified
            )
        }
        if let created = dates.created { afpItem.creationDate = created }
        if let modified = dates.modified {
            afpItem.modificationDate = modified
            let isWriting = withStateLock { _openForks[afpItem.nodeID]?.writable == true }
            afpItem.dateToRestore = isWriting ? modified : nil
        }
        itemCache.update(afpItem)
    }

    /// `cp -p` sets the date while the file is still open, and a server puts the current time in its place when a
    /// fork that was written to is closed.
    private func restoreDates(of afpItem: AFPItem) async {
        guard let date = afpItem.dateToRestore else { return }
        afpItem.dateToRestore = nil
        do {
            try await sendDates((created: nil, modified: date), of: afpItem)
        } catch {
            logger.warning("The date of '\(afpItem.name)' was not kept: \(error)")
        }
    }

    /// How to address an item. The root folder has no name of its own: it is an empty path in folder 2.
    private static func place(of afpItem: AFPItem) -> (directoryID: UInt32, path: String) {
        afpItem.nodeID == rootDirectoryID ? (rootDirectoryID, "") : (afpItem.parentDirectoryID, afpItem.name)
    }

    func lookupItem(named name: FSFileName, inDirectory directory: FSItem, replyHandler reply: @escaping (FSItem?, FSFileName?, (any Error)?) -> Void) {
        guard let nameString = try? Self.serverName(name) else {
            reply(nil, nil, POSIXError(.ENOENT))
            return
        }

        guard let afpDir = directory as? AFPItem, afpDir.isDirectory else {
            reply(nil, nil, POSIXError(.ENOTDIR))
            return
        }

        if nameString == ".DS_Store" {
            lookupDSStoreItem(inDirectory: afpDir, replyHandler: reply)
            return
        }

        if nameString.hasPrefix("._") && nameString.count > 2 {
            lookupAppleDoubleItem(named: nameString, inDirectory: afpDir, replyHandler: reply)
            return
        }

        if let cached = itemCache.get(parentID: afpDir.nodeID, name: nameString),
           !itemCache.isStale(cached.nodeID, maxAge: Self.itemCacheTTL) {
            reply(cached, name, nil)
            return
        }

        let dirNodeID = afpDir.nodeID
        let sendableReply = unsafeBitCast(reply, to: (@Sendable (FSItem?, FSFileName?, (any Error)?) -> Void).self)
        Task.detached { [weak self] in
            guard let self = self else {
                sendableReply(nil, nil, POSIXError(.EIO))
                return
            }
            do {
                sendableReply(try await self.serverItem(named: nameString, inDirectory: dirNodeID), name, nil)
            } catch {
                sendableReply(nil, nil, self.mapErrorToPOSIX(error))
            }
        }
    }

    /// The item that the server has under a name.
    private func serverItem(named name: String, inDirectory directoryID: UInt32) async throws -> AFPItem {
        let info = try await withReconnect(.safeToRepeat) {
            try await self.client.getFileDirParams(
                volumeID: self.currentVolumeID, directoryID: directoryID, path: name
            )
        }
        return item(for: info, volumeID: currentVolumeID)
    }

    private func lookupAppleDoubleItem(named name: String, inDirectory afpDir: AFPItem, replyHandler reply: @escaping (FSItem?, FSFileName?, (any Error)?) -> Void) {
        let baseFilename = String(name.dropFirst(2))

        if let cached = itemCache.get(parentID: afpDir.nodeID, name: name),
           !itemCache.isStale(cached.nodeID, maxAge: Self.itemCacheTTL) {
            reply(cached, Self.localName(name), nil)
            return
        }

        let dirNodeID = afpDir.nodeID
        let sendableReply = unsafeBitCast(reply, to: (@Sendable (FSItem?, FSFileName?, (any Error)?) -> Void).self)
        Task.detached { [weak self] in
            guard let self = self else {
                sendableReply(nil, nil, POSIXError(.EIO))
                return
            }

            do {
                if let sidecar = try await self.appleDoubleItem(forFile: baseFilename, inDirectory: dirNodeID) {
                    self.itemCache.cache(sidecar)
                    sendableReply(sidecar, Self.localName(name), nil)
                    return
                }
                // Some servers list real `._` files, which another Mac left there.
                sendableReply(
                    try await self.serverItem(named: name, inDirectory: dirNodeID), Self.localName(name), nil
                )
            } catch {
                sendableReply(nil, nil, self.mapErrorToPOSIX(error))
            }
        }
    }

    /// The `._` file that this volume makes up for a file with Finder information or a resource fork, `nil` if there
    /// is no such file or it has neither.
    private func appleDoubleItem(forFile name: String, inDirectory directoryID: UInt32) async throws -> AFPItem? {
        let base: AFPItem
        do {
            base = try await serverItem(named: name, inDirectory: directoryID)
        } catch let error as AFPError where error.isNotFound {
            return nil
        }
        let hasMetadata = ClassicMacPath.hasMetadata(
            finderInfo: base.finderInfo?.data, resourceForkLength: base.resourceForkLength
        )
        guard !base.isDirectory, hasMetadata, let file = try await appleDoubleHelper.getAppleDoubleFileInfo(
            volumeID: currentVolumeID, directoryID: directoryID, filename: name
        ) else { return nil }
        return AFPItem.syntheticAppleDouble(from: base, appleDoubleSize: file.size)
    }

    private func lookupDSStoreItem(inDirectory afpDir: AFPItem, replyHandler reply: @escaping (FSItem?, FSFileName?, (any Error)?) -> Void) {
        let dirNodeID = afpDir.nodeID

        if let cached = itemCache.get(parentID: dirNodeID, name: ".DS_Store"),
           cached.isSyntheticDSStore || !itemCache.isStale(cached.nodeID, maxAge: Self.itemCacheTTL) {
            reply(cached, FSFileName(string: ".DS_Store"), nil)
            return
        }

        let dirVolumeID = afpDir.volumeID
        let sendableReply = unsafeBitCast(reply, to: (@Sendable (FSItem?, FSFileName?, (any Error)?) -> Void).self)
        Task.detached { [weak self] in
            guard let self = self else {
                sendableReply(nil, nil, POSIXError(.EIO))
                return
            }

            let exists = await self.dsStoreCache.exists(parentNodeID: dirNodeID)
            if exists {
                let cachedSize = await self.dsStoreCache.size(parentNodeID: dirNodeID)
                let syntheticItem = AFPItem.syntheticDSStore(parentNodeID: dirNodeID, volumeID: dirVolumeID, size: cachedSize)
                self.itemCache.cache(syntheticItem)
                sendableReply(syntheticItem, FSFileName(string: ".DS_Store"), nil)
                return
            }
            // Some servers list a real one, which another Mac left there.
            do {
                sendableReply(
                    try await self.serverItem(named: ".DS_Store", inDirectory: dirNodeID),
                    FSFileName(string: ".DS_Store"), nil
                )
            } catch {
                sendableReply(nil, nil, self.mapErrorToPOSIX(error))
            }
        }
    }

    func reclaimItem(_ item: FSItem, replyHandler reply: @escaping ((any Error)?) -> Void) {
        guard let afpItem = item as? AFPItem else {
            reply(nil)
            return
        }

        // An item from before a reconnect does not own the fork open for its node ID now.
        guard itemCache.isCurrent(afpItem) else {
            reply(nil)
            return
        }

        let forksToClose = withStateLock {
            _unflushedWrites[afpItem.nodeID] = nil
            _lostWrites[afpItem.nodeID] = nil
            return _openForks.removeValue(forKey: afpItem.nodeID)?.forkRefs ?? []
        }
        itemCache.remove(nodeID: afpItem.nodeID)

        if !forksToClose.isEmpty {
            let sendableReply = unsafeBitCast(reply, to: (@Sendable ((any Error)?) -> Void).self)
            Task.detached { [weak self] in
                for forkRef in forksToClose { try? await self?.client.closeFork(forkRef) }
                sendableReply(nil)
            }
        } else {
            reply(nil)
        }
    }

    func readSymbolicLink(_ item: FSItem, replyHandler reply: @escaping (FSFileName?, (any Error)?) -> Void) {
        reply(nil, POSIXError(.ENOTSUP))
    }

    func createItem(named name: FSFileName, type: FSItem.ItemType, inDirectory directory: FSItem, attributes: FSItem.SetAttributesRequest, replyHandler reply: @escaping (FSItem?, FSFileName?, (any Error)?) -> Void) {
        guard let afpDir = directory as? AFPItem, afpDir.isDirectory else {
            reply(nil, nil, POSIXError(.ENOTDIR))
            return
        }

        guard let nameString = try? Self.serverName(name) else {
            reply(nil, nil, POSIXError(.EILSEQ))
            return
        }

        if nameString == ".DS_Store" {
            let dirNodeID = afpDir.nodeID
            let dirVolumeID = afpDir.volumeID
            let sendableReply = unsafeBitCast(reply, to: (@Sendable (FSItem?, FSFileName?, (any Error)?) -> Void).self)
            Task.detached { [weak self] in
                guard let self = self else {
                    sendableReply(nil, nil, POSIXError(.EIO))
                    return
                }
                await self.dsStoreCache.set(parentNodeID: dirNodeID, data: Data())
                let syntheticItem = AFPItem.syntheticDSStore(parentNodeID: dirNodeID, volumeID: dirVolumeID, size: 0)
                self.itemCache.cache(syntheticItem)
                sendableReply(syntheticItem, name, nil)
            }
            return
        }

        if nameString.hasPrefix("._") {
            reply(nil, nil, POSIXError(.EACCES))
            return
        }

        let isDir = (type == .directory)
        let dirNodeID = afpDir.nodeID
        let sendableReply = unsafeBitCast(reply, to: (@Sendable (FSItem?, FSFileName?, (any Error)?) -> Void).self)
        Task.detached { [weak self] in
            guard let self = self else {
                sendableReply(nil, nil, POSIXError(.EIO))
                return
            }
            do {
                let info: AFPFileInfo = try await self.withReconnect(.mustNotRepeat) {
                    let volID = self.currentVolumeID
                    if isDir {
                        _ = try await self.client.createDirectory(volumeID: volID, directoryID: dirNodeID, name: nameString)
                    } else {
                        try await self.client.createFile(volumeID: volID, directoryID: dirNodeID, name: nameString)
                    }
                    return try await self.client.getFileDirParams(volumeID: volID, directoryID: dirNodeID, path: nameString)
                }
                // Another Mac can have deleted a file of this name.
                await self.forgetSidecar(of: nameString, in: dirNodeID)
                let item = self.item(for: info, volumeID: self.currentVolumeID)
                self.bumpDirectoryVerifier(for: afpDir)
                sendableReply(item, name, nil)
            } catch {
                sendableReply(nil, nil, self.mapErrorToPOSIX(error))
            }
        }
    }

    func createSymbolicLink(named name: FSFileName, inDirectory directory: FSItem, attributes: FSItem.SetAttributesRequest, linkContents: FSFileName, replyHandler reply: @escaping (FSItem?, FSFileName?, (any Error)?) -> Void) {
        reply(nil, nil, POSIXError(.ENOTSUP))
    }

    func createLink(to item: FSItem, named name: FSFileName, inDirectory directory: FSItem, replyHandler reply: @escaping (FSFileName?, (any Error)?) -> Void) {
        reply(nil, POSIXError(.ENOTSUP))
    }

    func removeItem(_ item: FSItem, named name: FSFileName, fromDirectory directory: FSItem, replyHandler reply: @escaping ((any Error)?) -> Void) {
        guard let afpItem = item as? AFPItem,
              let afpDir = directory as? AFPItem else {
            reply(POSIXError(.EINVAL))
            return
        }

        if afpItem.isSyntheticDSStore {
            let dirNodeID = afpDir.nodeID
            let itemNodeID = afpItem.nodeID
            let sendableReply = unsafeBitCast(reply, to: (@Sendable ((any Error)?) -> Void).self)
            Task.detached { [weak self] in
                guard let self = self else {
                    sendableReply(POSIXError(.EIO))
                    return
                }
                await self.dsStoreCache.remove(parentNodeID: dirNodeID)
                self.itemCache.remove(nodeID: itemNodeID)
                // Another Mac can have left a real one meanwhile, which would keep the folder from being deleted.
                guard !self.connectionInfo.isReadOnly else {
                    sendableReply(nil)
                    return
                }
                do {
                    try await self.withReconnect(.mustNotRepeat) {
                        try await self.client.delete(
                            volumeID: self.currentVolumeID, directoryID: dirNodeID, path: ".DS_Store"
                        )
                    }
                    self.bumpDirectoryVerifier(for: afpDir)
                    sendableReply(nil)
                } catch let error as AFPError where error.isNotFound {
                    sendableReply(nil)
                } catch {
                    sendableReply(self.mapErrorToPOSIX(error))
                }
            }
            return
        }

        let dirNodeID = afpDir.nodeID
        let itemName = afpItem.name
        let itemNodeID = afpItem.nodeID
        let sendableReply = unsafeBitCast(reply, to: (@Sendable ((any Error)?) -> Void).self)
        Task.detached { [weak self] in
            guard let self = self else {
                sendableReply(POSIXError(.EIO))
                return
            }
            do {
                try await self.withReconnect(.mustNotRepeat) {
                    try await self.client.delete(volumeID: self.currentVolumeID, directoryID: dirNodeID, path: itemName)
                }
                self.itemCache.remove(nodeID: itemNodeID)
                await self.forgetSidecar(of: itemName, in: dirNodeID)
                self.bumpDirectoryVerifier(for: afpDir)
                self.refreshSpaceIfStale()
                sendableReply(nil)
            } catch {
                sendableReply(self.mapErrorToPOSIX(error))
            }
        }
    }

    /// Moves items within the volume, also over an existing one.
    private var mover: AFPItemMover {
        AFPItemMover(client: client) { self.currentVolumeID }
    }

    func renameItem(_ item: FSItem, inDirectory sourceDirectory: FSItem, named sourceName: FSFileName, to destinationName: FSFileName, inDirectory destinationDirectory: FSItem, overItem: FSItem?, replyHandler reply: @escaping (FSFileName?, (any Error)?) -> Void) {
        guard let afpItem = item as? AFPItem,
              let srcDir = sourceDirectory as? AFPItem,
              let dstDir = destinationDirectory as? AFPItem else {
            reply(nil, POSIXError(.EINVAL))
            return
        }

        guard let newName = try? Self.serverName(destinationName) else {
            reply(nil, POSIXError(.EILSEQ))
            return
        }

        let srcDirID = srcDir.nodeID
        let dstDirID = dstDir.nodeID
        let itemName = afpItem.name
        let itemNodeID = afpItem.nodeID

        // CRITICAL: Never delete `overItem` if it refers to the SAME item (case-only rename on HFS/AFP!)
        let overItemInfo: (name: String, nodeID: UInt32, isDirectory: Bool)? = (overItem as? AFPItem).flatMap { over in
            // A server that tells case apart can have another file whose name differs only in case. It has its own ID.
            if over.nodeID == itemNodeID { return nil }
            return (over.name, over.nodeID, over.isDirectory)
        }

        let sendableReply = unsafeBitCast(reply, to: (@Sendable (FSFileName?, (any Error)?) -> Void).self)
        Task.detached { [weak self] in
            guard let self = self else {
                sendableReply(nil, POSIXError(.EIO))
                return
            }
            do {
                try await self.withReconnect(.mustNotRepeat) {
                    let source = AFPItemPlace(directoryID: srcDirID, name: itemName)
                    let target = AFPItemPlace(directoryID: dstDirID, name: newName)
                    guard let over = overItemInfo else {
                        try await self.mover.move(source, to: target)
                        return
                    }
                    try await self.mover.move(
                        source, to: target, replacing: over.name, isDirectory: over.isDirectory
                    )
                    self.itemCache.remove(nodeID: over.nodeID)
                }

                await self.forgetSidecar(of: itemName, in: srcDirID)
                await self.forgetSidecar(of: newName, in: dstDirID)
                if let over = overItemInfo { await self.forgetSidecar(of: over.name, in: dstDirID) }

                // Update live AFPItem state and re-index in cache under new parent/name
                afpItem.rename(to: newName, parentDirectoryID: dstDirID)
                self.itemCache.update(afpItem)
                self.bumpDirectoryVerifier(for: srcDir)
                if dstDirID != srcDirID {
                    self.bumpDirectoryVerifier(for: dstDir)
                }

                sendableReply(Self.localName(newName), nil)
            } catch {
                sendableReply(nil, self.mapErrorToPOSIX(error))
            }
        }
    }

    func enumerateDirectory(_ directory: FSItem, startingAt cookie: FSDirectoryCookie, verifier: FSDirectoryVerifier, attributes: FSItem.GetAttributesRequest?, packer: FSDirectoryEntryPacker, replyHandler reply: @escaping (FSDirectoryVerifier, (any Error)?) -> Void) {
        guard let afpDir = directory as? AFPItem, afpDir.isDirectory else {
            reply(verifier, POSIXError(.ENOTDIR))
            return
        }

        let dirNodeID = afpDir.nodeID
        let parentDirID = afpDir.parentDirectoryID
        let cookieValue = cookie.rawValue
        let verifierValue = verifier.rawValue
        let wantsAttributes = (attributes != nil)

        // Cookie layout:
        // 0 (.initial): emit "." (next=1), ".." (next=2), then items starting at AFP index 1 (next=3, 4, ...)
        // 1: emit ".." (next=2), then items starting at AFP index 1
        // >= 2: emit items starting at AFP index (cookieValue - 1)
        let startAFPIndex64: UInt64 = cookieValue >= 2 ? (cookieValue - 1) : 1
        guard startAFPIndex64 <= UInt64(UInt16.max) else {
            // Reached end of AFP 16-bit enumeration range
            reply(directoryVerifier(for: dirNodeID), nil)
            return
        }
        let startIndex = UInt16(startAFPIndex64)

        nonisolated(unsafe) let unsafePacker = packer
        let sendableReply = unsafeBitCast(reply, to: (@Sendable (FSDirectoryVerifier, (any Error)?) -> Void).self)

        Task.detached { [weak self] in
            guard let self = self else {
                sendableReply(FSDirectoryVerifier(rawValue: verifierValue), POSIXError(.EIO))
                return
            }
            let currentVerifier = self.directoryVerifier(for: dirNodeID)
            do {
                // A program that starts reading gets the folder as it is now, and the rest of that on later pages.
                let isStart = cookieValue == 0
                let items: [AFPItem]
                if !isStart, let kept = self.withStateLock({ self._listings.items(from: Int(startIndex), of: dirNodeID) }) {
                    items = kept
                } else {
                    let infos = try await self.withReconnect(.safeToRepeat) {
                        try await self.client.enumerate(
                            volumeID: self.currentVolumeID,
                            directoryID: dirNodeID,
                            startIndex: startIndex
                        )
                    }
                    // Made into items now, so that a later page can't bring back a size or date that has changed since.
                    let volumeID = self.currentVolumeID
                    items = infos.map { self.item(for: $0, volumeID: volumeID) }
                    self.withStateLock { self._listings.store(items, from: Int(startIndex), of: dirNodeID) }
                }

                // Emit "." and ".." with monotonic non-zero cookies when attributes aren't requested
                if !wantsAttributes {
                    if cookieValue == 0 {
                        let dotID = FSItem.Identifier(rawValue: UInt64(dirNodeID)) ?? .rootDirectory
                        if !unsafePacker.packEntry(
                            name: FSFileName(string: "."),
                            itemType: .directory,
                            itemID: dotID,
                            nextCookie: FSDirectoryCookie(rawValue: 1),
                            attributes: nil
                        ) {
                            sendableReply(currentVerifier, nil)
                            return
                        }
                    }
                    if cookieValue <= 1 {
                        let dotDotID = FSItem.Identifier(rawValue: UInt64(parentDirID)) ?? .parentOfRoot
                        if !unsafePacker.packEntry(
                            name: FSFileName(string: ".."),
                            itemType: .directory,
                            itemID: dotDotID,
                            nextCookie: FSDirectoryCookie(rawValue: 2),
                            attributes: nil
                        ) {
                            sendableReply(currentVerifier, nil)
                            return
                        }
                    }
                }

                for (offset, item) in items.enumerated() {
                    // Next cookie advances monotonically past "." (1) and ".." (2)
                    let nextCookie = FSDirectoryCookie(rawValue: UInt64(startIndex) + UInt64(offset) + 2)
                    let itemAttrs = wantsAttributes ? item.buildAttributes() : nil

                    let shouldContinue = unsafePacker.packEntry(
                        name: Self.localName(item.name),
                        itemType: item.itemType,
                        itemID: item.itemIdentifier,
                        nextCookie: nextCookie,
                        attributes: itemAttrs
                    )
                    if !shouldContinue {
                        sendableReply(currentVerifier, nil)
                        return
                    }
                }

                self.withStateLock { self._listings.remove(dirNodeID) }
                sendableReply(currentVerifier, nil)
            } catch let afpError as AFPError where afpError.isNotFound {
                // End of directory reached during pagination — not an error
                sendableReply(currentVerifier, nil)
            } catch {
                sendableReply(FSDirectoryVerifier(rawValue: verifierValue), self.mapErrorToPOSIX(error))
            }
        }
    }
}

// MARK: - FSVolume.OpenCloseOperations

extension AFPVolume: FSVolume.OpenCloseOperations {

    func openItem(_ item: FSItem, modes: FSVolume.OpenModes, replyHandler reply: @escaping ((any Error)?) -> Void) {
        guard let afpItem = item as? AFPItem else {
            reply(POSIXError(.EINVAL))
            return
        }

        if afpItem.isDirectory || afpItem.isSyntheticAppleDouble || afpItem.isSyntheticDSStore {
            afpItem.openModes = afpItem.openModes.union(modes)
            reply(nil)
            return
        }

        let wantsWrite = modes.contains(.write)

        // Reuse a fork that is already open in the current generation with sufficient permissions.
        let reused = withStateLock { () -> Bool in
            guard let entry = _openForks[afpItem.nodeID], entry.generation == _reconnectGeneration else {
                return false
            }
            return !wantsWrite || entry.writable
        }
        if reused {
            afpItem.openModes = afpItem.openModes.union(modes)
            reply(nil)
            return
        }

        let accessMode = Self.accessMode(writable: wantsWrite)
        let sendableReply = unsafeBitCast(reply, to: (@Sendable ((any Error)?) -> Void).self)
        Task.detached { [weak self] in
            guard let self = self else {
                sendableReply(POSIXError(.EIO))
                return
            }
            do {
                let (forkRefNum, openGen): (UInt16, UInt64) = try await self.withReconnect(.safeToRepeat) {
                    let gen = self.currentGeneration
                    let ref = try await self.client.openFork(
                        volumeID: self.currentVolumeID,
                        directoryID: afpItem.parentDirectoryID,
                        path: afpItem.name,
                        resourceFork: false,
                        accessMode: accessMode
                    )
                    return (ref, gen)
                }

                // Only record `forkRefNum` when the reconnect generation hasn't advanced since `openFork`.
                let (isCurrent, unneeded) = self.withStateLock { () -> (Bool, UInt16?) in
                    guard self._reconnectGeneration == openGen else { return (false, forkRefNum) }
                    let earlier = self._openForks[afpItem.nodeID].flatMap { $0.generation == openGen ? $0 : nil }
                    // Another open of this file finished first. Its fork stays if it can do all that
                    // this one can: reads and writes that use it may be on their way.
                    if let earlier, earlier.writable || !wantsWrite { return (true, forkRefNum) }
                    self._openForks[afpItem.nodeID] = OpenForkEntry(
                        forkRef: forkRefNum,
                        writable: wantsWrite,
                        generation: openGen,
                        readOnlyForkRef: earlier?.forkRef
                    )
                    return (true, nil)
                }
                if let unneeded { try? await self.client.closeFork(unneeded) }
                guard isCurrent else {
                    sendableReply(POSIXError(.ESTALE))
                    return
                }

                afpItem.openModes = afpItem.openModes.union(modes)
                sendableReply(nil)
            } catch {
                sendableReply(self.mapErrorToPOSIX(error))
            }
        }
    }

    func closeItem(_ item: FSItem, modes keepingModes: FSVolume.OpenModes, replyHandler reply: @escaping ((any Error)?) -> Void) {
        guard let afpItem = item as? AFPItem else {
            reply(POSIXError(.EINVAL))
            return
        }

        if afpItem.isDirectory || afpItem.isSyntheticAppleDouble || afpItem.isSyntheticDSStore {
            afpItem.openModes = keepingModes
            reply(nil)
            return
        }

        if keepingModes.isEmpty {
            // `keepingModes` is what stays open after this call. When it is empty, no opener is
            // left, however often `openItem` was called.
            let lostWrites = takeLostWrites(nodeID: afpItem.nodeID)
            let closing = withStateLock {
                _openForks.removeValue(forKey: afpItem.nodeID)
            }

            if let closing {
                let sendableReply = unsafeBitCast(reply, to: (@Sendable ((any Error)?) -> Void).self)
                Task.detached { [weak self] in
                    if let readOnly = closing.readOnlyForkRef { try? await self?.client.closeFork(readOnly) }
                    do {
                        try await self?.client.closeFork(closing.forkRef)
                        await self?.restoreDates(of: afpItem)
                        self?.refreshSpaceIfStale()
                        afpItem.openModes = []
                        sendableReply(lostWrites ? POSIXError(.EIO) : nil)
                    } catch {
                        afpItem.openModes = []
                        sendableReply(self?.mapErrorToPOSIX(error) ?? POSIXError(.EIO))
                    }
                }
            } else {
                afpItem.openModes = []
                reply(lostWrites ? POSIXError(.EIO) : nil)
            }
        } else {
            afpItem.openModes = keepingModes
            reply(nil)
        }
    }
}

// MARK: - FSVolume.ReadWriteOperations

extension AFPVolume: FSVolume.ReadWriteOperations {

    func read(from item: FSItem, at offset: Int64, length: Int, into buffer: FSMutableFileDataBuffer, replyHandler reply: @escaping (Int, (any Error)?) -> Void) {
        guard let afpItem = item as? AFPItem else {
            reply(0, POSIXError(.EINVAL))
            return
        }

        if afpItem.isSyntheticAppleDouble {
            readAppleDoubleData(from: afpItem, at: offset, length: length, into: buffer, replyHandler: reply)
            return
        }
        if afpItem.isSyntheticDSStore {
            readDSStoreData(from: afpItem, at: offset, length: length, into: buffer, replyHandler: reply)
            return
        }

        guard offset >= 0, length >= 0, length <= Int(Int32.max) else {
            reply(0, POSIXError(.EOVERFLOW))
            return
        }

        if length == 0 {
            reply(0, nil)
            return
        }

        nonisolated(unsafe) let unsafeBuffer = buffer
        let sendableReply = unsafeBitCast(reply, to: (@Sendable (Int, (any Error)?) -> Void).self)
        Task.detached { [weak self] in
            guard let self = self else {
                sendableReply(0, POSIXError(.EIO))
                return
            }
            do {
                let data = try await self.withReconnect(.safeToRepeat) {
                    let forkRef = try await self.ensureValidFork(for: afpItem, requireWrite: false)
                    // Past 2 GB this is FPReadExt, which needs AFP 3.0. Older servers have no such files.
                    return try await self.client.readExt(
                        forkRefNum: forkRef,
                        offset: offset,
                        length: Int32(length)
                    )
                }

                let bytesRead = min(data.count, unsafeBuffer.length)
                if bytesRead > 0 {
                    data.withUnsafeBytes { srcPtr in
                        unsafeBuffer.withUnsafeMutableBytes { dstPtr in
                            if let dst = dstPtr.baseAddress, let src = srcPtr.baseAddress {
                                memcpy(dst, src, bytesRead)
                            }
                        }
                    }
                }
                sendableReply(bytesRead, nil)
            } catch let error as AFPError {
                if case .afpError(let code, _) = error,
                   AFPResultCode(rawValue: code) == .eofErr {
                    sendableReply(0, nil)
                } else {
                    sendableReply(0, self.mapErrorToPOSIX(error))
                }
            } catch {
                sendableReply(0, self.mapErrorToPOSIX(error))
            }
        }
    }

    private func readSyntheticData(
        data: Data,
        offset: Int64,
        length: Int,
        buffer: UnsafeMutableRawBufferPointer,
        reply: @escaping (Int, (any Error)?) -> Void
    ) {
        guard offset >= 0, length >= 0 else {
            reply(0, POSIXError(.EINVAL))
            return
        }
        let dataSize = data.count
        guard offset < Int64(dataSize) else {
            reply(0, nil)
            return
        }

        let startOffset = Int(offset)
        let availableBytes = dataSize - startOffset
        let bytesToRead = min(length, min(availableBytes, buffer.count))

        if bytesToRead > 0 {
            let subdata = data.subdata(in: startOffset..<(startOffset + bytesToRead))
            subdata.withUnsafeBytes { srcPtr in
                if let dst = buffer.baseAddress, let src = srcPtr.baseAddress {
                    memcpy(dst, src, bytesToRead)
                }
            }
        }
        reply(bytesToRead, nil)
    }

    private func readAppleDoubleData(from afpItem: AFPItem, at offset: Int64, length: Int, into buffer: FSMutableFileDataBuffer, replyHandler reply: @escaping (Int, (any Error)?) -> Void) {
        let syntheticName = afpItem.name
        guard syntheticName.hasPrefix("._") else {
            reply(0, POSIXError(.EINVAL))
            return
        }
        let baseFilename = String(syntheticName.dropFirst(2))
        let parentDirID = afpItem.parentDirectoryID

        nonisolated(unsafe) let unsafeBuffer = buffer
        let sendableReply = unsafeBitCast(reply, to: (@Sendable (Int, (any Error)?) -> Void).self)
        Task.detached { [weak self] in
            guard let self = self else {
                sendableReply(0, POSIXError(.EIO))
                return
            }

            do {
                guard let appleDoubleData = try await self.appleDoubleHelper.readAppleDouble(
                    volumeID: self.currentVolumeID,
                    directoryID: parentDirID,
                    filename: baseFilename
                ) else {
                    sendableReply(0, POSIXError(.ENOENT))
                    return
                }

                unsafeBuffer.withUnsafeMutableBytes { bufferPtr in
                    self.readSyntheticData(
                        data: appleDoubleData,
                        offset: offset,
                        length: length,
                        buffer: bufferPtr,
                        reply: sendableReply
                    )
                }
            } catch {
                sendableReply(0, self.mapErrorToPOSIX(error))
            }
        }
    }

    private func readDSStoreData(from afpItem: AFPItem, at offset: Int64, length: Int, into buffer: FSMutableFileDataBuffer, replyHandler reply: @escaping (Int, (any Error)?) -> Void) {
        let parentDirID = afpItem.parentDirectoryID

        nonisolated(unsafe) let unsafeBuffer = buffer
        let sendableReply = unsafeBitCast(reply, to: (@Sendable (Int, (any Error)?) -> Void).self)
        Task.detached { [weak self] in
            guard let self = self else {
                sendableReply(0, POSIXError(.EIO))
                return
            }

            guard let dsStoreData = await self.dsStoreCache.get(parentNodeID: parentDirID) else {
                sendableReply(0, POSIXError(.ENOENT))
                return
            }

            unsafeBuffer.withUnsafeMutableBytes { bufferPtr in
                self.readSyntheticData(
                    data: dsStoreData,
                    offset: offset,
                    length: length,
                    buffer: bufferPtr,
                    reply: sendableReply
                )
            }
        }
    }

    func write(contents data: Data, to item: FSItem, at offset: Int64, replyHandler reply: @escaping (Int, (any Error)?) -> Void) {
        guard let afpItem = item as? AFPItem else {
            reply(0, POSIXError(.EINVAL))
            return
        }

        if afpItem.isSyntheticDSStore {
            writeDSStoreData(to: afpItem, data: data, at: offset, replyHandler: reply)
            return
        }

        if afpItem.name.hasPrefix("._") {
            reply(0, POSIXError(.EACCES))
            return
        }

        guard offset >= 0 else {
            reply(0, POSIXError(.EINVAL))
            return
        }
        let (endOffset, overflow) = offset.addingReportingOverflow(Int64(data.count))
        guard !overflow, endOffset <= Int64(Int32.max) else {
            reply(0, POSIXError(.EFBIG))
            return
        }

        if data.isEmpty {
            reply(0, nil)
            return
        }

        let sendableReply = unsafeBitCast(reply, to: (@Sendable (Int, (any Error)?) -> Void).self)
        Task.detached { [weak self] in
            guard let self = self else {
                sendableReply(0, POSIXError(.EIO))
                return
            }
            do {
                try await self.withReconnect(.mustNotRepeat) {
                    let generation = self.currentGeneration
                    let forkRef = try await self.ensureValidFork(for: afpItem, requireWrite: true)
                    // Clamp each FPWrite to the transport's maximum single-request write quantum
                    // (8 × 578 = 4,624 B on AppleTalk/ASP per Inside AppleTalk, 2nd Ed., Ch. 11;
                    // negotiated serverQuantum on DSI/TCP) and honor FPWrite's returned LastWritten
                    // offset (Inside AppleTalk, 2nd Ed., Ch. 13, p. 13-116) because Classic Mac
                    // File Sharing may accept fewer bytes than requested (e.g. 4,608 B per ASP burst).
                    let maxChunk = max(1, min(Self.writeChunkSize, await self.client.maximumWriteSize))
                    var written = 0
                    while written < data.count {
                        let chunkEnd = min(written + maxChunk, data.count)
                        let sliceStart = data.index(data.startIndex, offsetBy: written)
                        let sliceEnd = data.index(data.startIndex, offsetBy: chunkEnd)
                        let chunk = Data(data[sliceStart..<sliceEnd])
                        let writeOffset = Int32(offset + Int64(written))
                        let lastWritten = try await self.client.write(
                            forkRefNum: forkRef,
                            offset: writeOffset,
                            data: chunk
                        )
                        let advanced = Int(lastWritten) - Int(writeOffset)
                        guard advanced > 0 else {
                            throw AFPError.protocolError("AFP write made no forward progress at offset \(writeOffset)")
                        }
                        written += min(advanced, chunk.count)
                        self.withStateLock {
                            let earlier = self._unflushedWrites[afpItem.nodeID]
                            if let earlier, earlier.generation != generation {
                                self._lostWrites[afpItem.nodeID] = false
                            }
                            if earlier?.generation != generation {
                                self._unflushedWrites[afpItem.nodeID] = UnflushedWrite(generation: generation)
                            }
                        }
                    }
                }

                // Update cached item length & modification time so subsequent stat() reflects written data
                afpItem.grow(to: endOffset)
                self.itemCache.update(afpItem)
                sendableReply(data.count, nil)
            } catch {
                sendableReply(0, self.mapErrorToPOSIX(error))
            }
        }
    }

    private func writeDSStoreData(to afpItem: AFPItem, data: Data, at offset: Int64, replyHandler reply: @escaping (Int, (any Error)?) -> Void) {
        guard offset >= 0, offset <= Int64(DSStoreCache.maxEntryBytes) else {
            reply(0, POSIXError(.EFBIG))
            return
        }

        let parentDirID = afpItem.parentDirectoryID
        let sendableReply = unsafeBitCast(reply, to: (@Sendable (Int, (any Error)?) -> Void).self)
        Task.detached { [weak self] in
            guard let self = self else {
                sendableReply(0, POSIXError(.EIO))
                return
            }

            guard let newSize = await self.dsStoreCache.write(parentNodeID: parentDirID, offset: Int(offset), data: data) else {
                sendableReply(0, POSIXError(.EFBIG))
                return
            }

            // Update cached synthetic item size so Finder sees the new .DS_Store size immediately
            afpItem.updateSizeAndModTime(newLength: Int64(newSize))
            self.itemCache.update(afpItem)
            sendableReply(data.count, nil)
        }
    }
}

// MARK: - FSVolume.XattrOperations

extension AFPVolume: FSVolume.XattrOperations {

    var maximumXattrSize: Int {
        16 * 1024 * 1024  // 16 MB
    }

    func xattrs(of item: FSItem) async throws -> [FSFileName] {
        guard let afpItem = item as? AFPItem else {
            throw POSIXError(.EINVAL)
        }

        if afpItem.isSyntheticAppleDouble || afpItem.isSyntheticDSStore {
            return []
        }

        try await refreshItemIfStale(afpItem)

        var names: [FSFileName] = []
        if afpItem.hasNonZeroFinderInfo {
            names.append(FSFileName(string: "com.apple.FinderInfo"))
        }
        if !afpItem.isDirectory && afpItem.resourceForkLength > 0 {
            names.append(FSFileName(string: "com.apple.ResourceFork"))
        }
        return names
    }

    func xattr(named name: FSFileName, of item: FSItem) async throws -> Data {
        let xattrName = name.string ?? ""

        guard let afpItem = item as? AFPItem else {
            throw POSIXError(.EINVAL)
        }

        if afpItem.isSyntheticAppleDouble || afpItem.isSyntheticDSStore {
            throw POSIXError(.ENOATTR)
        }

        try await refreshItemIfStale(afpItem)

        switch xattrName {
        case "com.apple.FinderInfo":
            guard afpItem.hasNonZeroFinderInfo, let finderInfo = afpItem.finderInfo else {
                throw POSIXError(.ENOATTR)
            }
            return finderInfo.data

        case "com.apple.ResourceFork":
            let rsrcLen = afpItem.resourceForkLength
            guard rsrcLen > 0, let len32 = Int32(exactly: rsrcLen) else {
                throw POSIXError(.ENOATTR)
            }

            do {
                return try await withReconnect(.safeToRepeat) {
                    let forkRef = try await self.client.openFork(
                        volumeID: self.currentVolumeID,
                        directoryID: afpItem.parentDirectoryID,
                        path: afpItem.name,
                        resourceFork: true,
                        accessMode: .readOnly
                    )
                    do {
                        let data = try await self.client.read(forkRefNum: forkRef, offset: 0, length: len32)
                        try? await self.client.closeFork(forkRef)
                        return data
                    } catch {
                        try? await self.client.closeFork(forkRef)
                        throw error
                    }
                }
            } catch {
                throw mapErrorToPOSIX(error)
            }

        default:
            throw POSIXError(.ENOATTR)
        }
    }

    /// Whether an extended attribute is about the file's history on one Mac, and may be dropped.
    ///
    /// AFP has no place for it. After `ENOTSUP` macOS puts an attribute in a `._` file instead (`vn_setxattr` in
    /// `bsd/vfs/vfs_xattr.c` of xnu), which ``createItem`` refuses, so `cp` of a downloaded file would report
    /// "Permission denied". Attributes that a person sets, such as tags, still give that error.
    private static func isOfThisMacOnly(_ xattrName: String) -> Bool {
        [
            "com.apple.quarantine", "com.apple.provenance", "com.apple.macl", "com.apple.lastuseddate#PS",
            "com.apple.metadata:kMDItemWhereFroms", "com.apple.metadata:kMDItemDownloadedDate",
        ].contains(xattrName)
    }

    func setXattr(named name: FSFileName, to data: Data?, on item: FSItem, policy: FSVolume.SetXattrPolicy) async throws {
        guard let afpItem = item as? AFPItem else {
            throw POSIXError(.EINVAL)
        }
        if afpItem.isSyntheticAppleDouble {
            throw POSIXError(.EACCES)
        }
        let xattrName = name.string ?? ""
        if Self.isOfThisMacOnly(xattrName) {
            guard policy != .mustReplace, policy != .delete else { throw POSIXError(.ENOATTR) }
            return
        }
        guard !afpItem.isSyntheticDSStore,
              xattrName == "com.apple.FinderInfo" || xattrName == "com.apple.ResourceFork" else {
            throw POSIXError(.ENOTSUP)
        }

        if policy == .mustCreate || policy == .mustReplace {
            // Another computer may have changed the file since it was last looked at. AFP has no call that checks and
            // writes in one step, so a change between this answer and the write is still lost.
            do {
                let info = try await serverInfo(of: afpItem)
                afpItem.finderInfo = info.finderInfo
                afpItem.resourceForkLength = info.resourceForkLength
            } catch {
                throw mapErrorToPOSIX(error)
            }
        }
        let isPresent = xattrName == "com.apple.FinderInfo"
            ? afpItem.hasNonZeroFinderInfo : afpItem.resourceForkLength > 0
        switch policy {
        case .mustCreate where isPresent:
            throw POSIXError(.EEXIST)
        case .mustReplace where !isPresent, .delete where !isPresent:
            throw POSIXError(.ENOATTR)
        default:
            break
        }
        // Every file has both on the server, so deleting them means making them empty.
        let value = policy == .delete ? nil : data

        let place = Self.place(of: afpItem)
        do {
            if xattrName == "com.apple.FinderInfo" {
                let value = value ?? Data(count: 32)
                guard value.count == 32 else { throw POSIXError(.EINVAL) }
                let finderInfo = FinderInfo(data: value)
                try await withReconnect(.mustNotRepeat) {
                    try await self.client.setFileDirParams(
                        volumeID: self.currentVolumeID,
                        directoryID: place.directoryID,
                        path: place.path,
                        finderInfo: finderInfo
                    )
                }
                afpItem.finderInfo = finderInfo
            } else {
                guard !afpItem.isDirectory else { throw POSIXError(.EISDIR) }
                let value = value ?? Data()
                try await withReconnect(.mustNotRepeat) {
                    try await self.appleDoubleHelper.writeResourceFork(
                        volumeID: self.currentVolumeID,
                        directoryID: place.directoryID,
                        filename: place.path,
                        data: value
                    )
                }
                afpItem.resourceForkLength = Int64(value.count)
            }
        } catch {
            throw mapErrorToPOSIX(error)
        }
        // The `._` file of this item is made from both.
        await forgetSidecar(of: place.path, in: place.directoryID)
        itemCache.update(afpItem)
    }

    /// Forgets the `._` file made for what had this name until now. The caches know it by folder and
    /// name, so without this the next item of that name would show the old one's type, creator and
    /// resource fork.
    private func forgetSidecar(of name: String, in directoryID: UInt32) async {
        await appleDoubleHelper.invalidateCache(volumeID: currentVolumeID, directoryID: directoryID, filename: name)
        if let sidecar = itemCache.get(parentID: directoryID, name: "._" + name) {
            itemCache.remove(nodeID: sidecar.nodeID)
        }
    }
}

// MARK: - Date Extension for timespec

extension Date {
    init(_ time: timespec) {
        self.init(timeIntervalSince1970: TimeInterval(time.tv_sec) + TimeInterval(time.tv_nsec) / 1_000_000_000)
    }

    var timespec: timespec {
        let interval = self.timeIntervalSince1970
        var sec = Int(floor(interval))
        let fractional = interval - floor(interval)
        let usec = Int((fractional * 1_000_000).rounded())
        var nsec = usec * 1000
        if nsec >= 1_000_000_000 {
            sec += 1
            nsec -= 1_000_000_000
        } else if nsec < 0 {
            nsec = 0
        }
        return Darwin.timespec(tv_sec: sec, tv_nsec: nsec)
    }
}
