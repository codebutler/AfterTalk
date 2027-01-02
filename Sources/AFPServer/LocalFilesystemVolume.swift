// LocalFilesystemVolume.swift
// AFPServer
//
// A shared folder on this computer.

#if !os(WASI)
public import Foundation
import Dispatch
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import AFPProtocol
import Logging
public import Utilities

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

        try removeSidecar(join(dirPath, hostLeaf))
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

        try removeSidecar(join(dirPath, hostLeaf))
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
        try? removeSidecar(relativePath)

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

    /// Remove the AppleDouble file of an object that is gone, also when a host program deleted it. Another object that
    /// gets the name must not get the old one's resource fork, Type and Creator. A host folder that happens to have
    /// that name is none of ours, and of a symbolic link only the link itself goes.
    private func removeSidecar(_ relativePath: String) throws {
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
        do {
            // A sidecar already at the new name belongs to no file (the name was free), and must not become this one's.
            // With only the case changed, it can be the source itself.
            if let there = AFPHostIdentity(path: destinationFork.path),
               there != AFPHostIdentity(path: sourceFork.path) {
                try removeSidecar(newRelative)
            }
            if manager.fileExists(atPath: sourceFork.path) {
                try manager.moveItem(at: sourceFork, to: destinationFork)
            }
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

#endif // !os(WASI)
