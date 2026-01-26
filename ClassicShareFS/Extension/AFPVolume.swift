// AFPVolume.swift
// ClassicShareFS
//
// FSKit volume implementation for AFP 2.1/2.2 volumes

import Foundation
@preconcurrency import FSKit
import Logging
import AFPProtocol
import Utilities
import NIOCore

/// Connection credentials for auto-reconnection
struct AFPConnectionInfo: Sendable {
    /// Transport type for the connection
    enum Transport: Sendable {
        case tcp(host: String, port: UInt16)
        case appleTalk(interface: String, serverNet: UInt16, serverNode: UInt8, serverSocket: UInt8)
    }

    let transport: Transport
    let username: String
    let password: String
    let volumeName: String
    let isGuest: Bool

    /// Convenience initializer for TCP connections (backwards compatible)
    init(host: String, port: UInt16, username: String, password: String, volumeName: String, isGuest: Bool) {
        self.transport = .tcp(host: host, port: port)
        self.username = username
        self.password = password
        self.volumeName = volumeName
        self.isGuest = isGuest
    }

    /// Initializer for AppleTalk connections
    init(interface: String, serverNet: UInt16, serverNode: UInt8, serverSocket: UInt8, username: String, password: String, volumeName: String, isGuest: Bool) {
        self.transport = .appleTalk(interface: interface, serverNet: serverNet, serverNode: serverNode, serverSocket: serverSocket)
        self.username = username
        self.password = password
        self.volumeName = volumeName
        self.isGuest = isGuest
    }
}

/// Actor to serialize reconnection attempts
private actor ReconnectCoordinator {
    enum State {
        case idle
        case reconnecting(Task<Void, Error>)
    }

    private var state: State = .idle

    /// Try to start a reconnection. Returns true if we should proceed, false if one is already in progress.
    func beginReconnect() async -> Bool {
        switch state {
        case .idle:
            return true
        case .reconnecting(let task):
            // Wait for the existing reconnect to complete
            try? await task.value
            return false
        }
    }

    /// Mark reconnection as in progress with the given task
    func setReconnecting(_ task: Task<Void, Error>) {
        state = .reconnecting(task)
    }

    /// Mark reconnection as complete
    func endReconnect() {
        state = .idle
    }
}

/// FSKit volume implementation for an AFP volume
final class AFPVolume: FSVolume, @unchecked Sendable {
    private let logger = Logger(label: "com.classicshare.fs.volume")

    // AFP connection (mutable for reconnection)
    private var client: AFPClient
    private var afpVolumeID: UInt16
    let afpVolumeName: String

    // Connection info for reconnection
    private let connectionInfo: AFPConnectionInfo

    // Reconnection coordinator (actor for thread-safe coordination)
    private let reconnectCoordinator = ReconnectCoordinator()

    // Item cache
    private var itemCache = AFPItemCache()

    // .DS_Store cache (in-memory only, never sent to AFP server)
    private let dsStoreCache = DSStoreCache()

    // AppleDouble helper for synthesizing ._* files
    private let appleDoubleHelper: AppleDoubleHelper

    // Root item (cached after activation)
    private var rootItem: AFPItem?

    // Open fork tracking (item nodeID -> fork ref num)
    private var openForks: [UInt32: UInt16] = [:]

    // Root directory ID (always 2 in AFP)
    private static let rootDirectoryID: UInt32 = 2


    init(volumeID: FSVolume.Identifier, volumeName: FSFileName, client: AFPClient, afpVolumeID: UInt16, connectionInfo: AFPConnectionInfo) {
        self.client = client
        self.afpVolumeID = afpVolumeID
        self.afpVolumeName = volumeName.string ?? "AFP Volume"
        self.connectionInfo = connectionInfo
        self.appleDoubleHelper = AppleDoubleHelper(client: client, cacheTTL: 60)

        super.init(volumeID: volumeID, volumeName: volumeName)
    }

    // MARK: - Auto-Reconnection

    /// Check if an error indicates a connection failure that can be retried
    private func isConnectionError(_ error: Error) -> Bool {
        // Log detailed error info for debugging
        let errorType = String(describing: type(of: error))
        let errorDesc = String(describing: error)
        let localDesc = (error as? LocalizedError)?.errorDescription ?? "none"
        logger.debug("isConnectionError checking: type=\(errorType)")
        logger.debug("  description: \(errorDesc.prefix(200))")
        logger.debug("  localizedDescription: \(localDesc.prefix(100))")

        // Check NIO channel errors (connection closed, etc.)
        if error is ChannelError {
            logger.debug("  -> YES: ChannelError type match")
            return true
        }

        // Check DSI errors (our own error type from AFPProtocol)
        if let dsiError = error as? DSIError {
            logger.debug("  DSIError cast succeeded: \(dsiError)")
            switch dsiError {
            case .connectionClosed, .sessionClosed, .notConnected, .connectionCancelled:
                logger.debug("  -> YES: DSIError.\(dsiError)")
                return true
            default:
                logger.debug("  DSIError but not connection-related: \(dsiError)")
            }
        } else {
            logger.debug("  DSIError cast failed")
        }

        // Check POSIX errors for connection-related issues
        if let posixError = error as? POSIXError {
            logger.debug("  POSIXError cast succeeded: code=\(posixError.code.rawValue)")
            switch posixError.code {
            case .ECONNRESET, .ECONNABORTED, .ENOTCONN, .EPIPE, .ENETDOWN, .ENETRESET:
                logger.debug("  -> YES: POSIXError.\(posixError.code.rawValue)")
                return true
            default:
                logger.debug("  POSIXError but not connection-related")
            }
        }

        // Check NSError bridging
        let nsError = error as NSError
        logger.debug("  NSError: domain=\(nsError.domain) code=\(nsError.code)")
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
            logger.debug("  Underlying error: \(type(of: underlying)) - \(underlying)")
        }

        // Fallback: check error description for common patterns (catches wrapped NIO/DSI errors)
        if errorDesc.contains("ChannelError") ||
           errorDesc.contains("ioOnClosedChannel") ||
           errorDesc.contains("NIOConnectionError") {
            logger.debug("  -> YES: String match (NIO pattern)")
            return true
        }

        if errorDesc.contains("DSIError") && (
               errorDesc.contains("connectionClosed") ||
               errorDesc.contains("sessionClosed") ||
               errorDesc.contains("notConnected") ||
               errorDesc.contains("Code=3") ||
               errorDesc.contains("Code=4")
           ) {
            logger.debug("  -> YES: String match (DSIError pattern)")
            return true
        }

        logger.debug("  -> NO: Not a connection error")
        return false
    }

    /// Reconnect to the AFP server
    private func reconnect() async throws {
        logger.debug("reconnect() called")

        // Check if we should proceed (or wait for existing reconnect)
        let shouldProceed = await reconnectCoordinator.beginReconnect()
        logger.debug("reconnect: beginReconnect returned \(shouldProceed)")

        guard shouldProceed else {
            logger.debug("reconnect: Another reconnect in progress, waiting...")
            return
        }

        // Create and track our reconnect task
        let task = Task { [self] in
            logger.debug("reconnect task: Starting reconnection...")

            // Brief delay to let the server clean up its state
            logger.debug("reconnect task: Waiting 500ms...")
            try await Task.sleep(nanoseconds: 500_000_000)

            // Use client's reconnect method (handles disconnect, connect, auth)
            logger.debug("reconnect task: Calling client.reconnect...")
            try await client.reconnect(
                username: connectionInfo.username,
                password: connectionInfo.password,
                isGuest: connectionInfo.isGuest
            )
            logger.debug("reconnect task: client.reconnect succeeded")

            // Re-open the volume (ID may change after reconnect)
            logger.debug("reconnect task: Opening volume '\(self.connectionInfo.volumeName)'...")
            self.afpVolumeID = try await client.openVolume(name: connectionInfo.volumeName, password: nil)
            logger.debug("reconnect task: Volume opened with ID \(self.afpVolumeID)")

            // Clear cached state that depends on the old connection
            self.openForks.removeAll()
            self.itemCache = AFPItemCache()
            self.rootItem = nil
            await self.appleDoubleHelper.clearCache()
            await self.dsStoreCache.clear()

            logger.debug("reconnect task: Reconnection complete!")
        }

        await reconnectCoordinator.setReconnecting(task)

        do {
            try await task.value
            await reconnectCoordinator.endReconnect()
            logger.debug("reconnect: Success")
        } catch {
            await reconnectCoordinator.endReconnect()
            logger.debug("reconnect: FAILED with error: \(type(of: error)) - \(error)")
            throw error
        }
    }

    /// Execute an operation with automatic reconnection on connection failure
    func withReconnect<T>(_ operation: () async throws -> T) async throws -> T {
        do {
            return try await operation()
        } catch {
            logger.debug("withReconnect: Operation failed")
            if isConnectionError(error) {
                logger.debug("withReconnect: Will attempt reconnect...")
                do {
                    try await reconnect()
                    logger.debug("withReconnect: Reconnect succeeded, retrying operation...")
                    return try await operation()
                } catch {
                    logger.debug("withReconnect: Reconnect or retry failed: \(type(of: error)) - \(error)")
                    throw error
                }
            }
            logger.debug("withReconnect: Not a connection error, rethrowing")
            throw error
        }
    }

    /// Minimum interval between metadata refresh checks (in seconds)
    /// Reduces network calls when Finder rapidly queries xattrs
    private static let refreshInterval: TimeInterval = 30.0

    /// Refresh item metadata from server if modification time has changed
    /// This ensures FinderInfo and resourceForkLength are current before reading xattrs
    private func refreshItemIfStale(_ afpItem: AFPItem) async throws {
        // Skip synthetic items - they don't have server-side metadata
        guard !afpItem.isSyntheticAppleDouble && !afpItem.isSyntheticDSStore else { return }

        // Skip if we checked recently (avoid excessive network calls)
        let timeSinceLastRefresh = Date().timeIntervalSince(afpItem.lastRefreshed)
        guard timeSinceLastRefresh >= Self.refreshInterval else { return }

        do {
            // Fetch current metadata from server
            let currentInfo = try await withReconnect {
                try await client.getFileDirParams(
                    volumeID: afpVolumeID,
                    directoryID: afpItem.parentDirectoryID,
                    path: afpItem.name
                )
            }

            // Mark as refreshed (even if mtime didn't change)
            afpItem.lastRefreshed = Date()

            // If mtime changed, update the cached item
            if currentInfo.modificationDate != afpItem.modificationDate {
                logger.debug("refreshItemIfStale: mtime changed for '\(afpItem.name)', updating cached item")
                afpItem.update(from: currentInfo)
                itemCache.cache(afpItem)
            }
        } catch let error as AFPError {
            // If the file was deleted, let the xattr call fail naturally
            if error.isNotFound {
                logger.debug("refreshItemIfStale: item '\(afpItem.name)' no longer exists")
            }
            throw error
        }
    }
}

// MARK: - FSVolume.PathConfOperations

extension AFPVolume: FSVolume.PathConfOperations {
    var maximumLinkCount: Int {
        return 1  // No hard links in Classic Mac OS
    }

    var maximumNameLength: Int {
        return 31  // HFS filename limit
    }

    var maxFileSizeInBits: Int {
        return 31  // HFS max file size is 2GB (2^31 bytes)
    }

    var maxFileSize: UInt64 {
        return UInt64(Int64.max)  // Report as 64-bit max; actual limit is HFS 2GB
    }

    var restrictsOwnershipChanges: Bool {
        return true  // Classic Mac OS doesn't have Unix ownership
    }

    var truncatesLongNames: Bool {
        return false  // We reject names that are too long
    }
}

// MARK: - FSVolume.Operations

extension AFPVolume: FSVolume.Operations {

    var supportedVolumeCapabilities: FSVolume.SupportedCapabilities {
        let caps = FSVolume.SupportedCapabilities()
        caps.supportsHardLinks = false
        caps.supportsSymbolicLinks = false  // Classic Mac OS doesn't have symlinks
        caps.supportsPersistentObjectIDs = true
        caps.supportsHiddenFiles = true
        caps.supports64BitObjectIDs = false  // AFP 2.x uses 32-bit node IDs
        return caps
    }

    var volumeStatistics: FSStatFSResult {
        let stats = FSStatFSResult(fileSystemTypeName: "csafp")
        stats.blockSize = 4096
        stats.ioSize = 4096
        // Note: We could fetch actual volume stats from AFP FPGetVolParms
        // For now, report reasonable defaults
        stats.totalBlocks = 1000000
        stats.freeBlocks = 500000
        stats.availableBlocks = 500000
        return stats
    }

    func activate(options: FSTaskOptions, replyHandler reply: @escaping (FSItem?, Error?) -> Void) {
        logger.debug("activate called for volume '\(self.afpVolumeName)'")

        // Create and cache root item with proper volume name and timestamps
        let root = AFPItem.rootItem(volumeID: afpVolumeID, volumeName: afpVolumeName)
        itemCache.cache(root)
        rootItem = root

        logger.debug("activate: returning root item with name='\(root.name)', nodeID=\(root.nodeID), modDate=\(String(describing: root.modificationDate))")
        reply(root, nil)
    }

    func deactivate(options: FSDeactivateOptions, replyHandler reply: @escaping (Error?) -> Void) {
        logger.info("Deactivating volume '\(self.afpVolumeName)'")

        let sendableReply = unsafeBitCast(reply, to: (@Sendable (Error?) -> Void).self)
        Task.detached { [weak self] in
            guard let self = self else {
                sendableReply(nil)
                return
            }
            // Close all open forks
            for (_, forkRef) in self.openForks {
                try? await self.client.closeFork(forkRef)
            }
            self.openForks.removeAll()

            // Close volume
            try? await self.client.closeVolume(self.afpVolumeID)

            // Disconnect
            await self.client.disconnect()

            // Clear caches
            self.itemCache.clear()
            self.rootItem = nil
            await self.dsStoreCache.clear()

            sendableReply(nil)
        }
    }

    func mount(options: FSTaskOptions, replyHandler reply: @escaping (Error?) -> Void) {
        logger.info("Mounting volume '\(self.afpVolumeName)'")
        reply(nil)
    }

    func unmount(replyHandler reply: @escaping () -> Void) {
        logger.info("Unmounting volume '\(self.afpVolumeName)'")
        reply()
    }

    func synchronize(flags: FSSyncFlags, replyHandler reply: @escaping (Error?) -> Void) {
        // AFP doesn't have a volume-level sync
        reply(nil)
    }

    func getAttributes(_ request: FSItem.GetAttributesRequest, of item: FSItem, replyHandler reply: @escaping (FSItem.Attributes?, Error?) -> Void) {
        guard let afpItem = item as? AFPItem else {
            logger.debug("getAttributes: item is not AFPItem")
            reply(nil, POSIXError(.EINVAL))
            return
        }

        let typeCreator = afpItem.finderInfo.map { "\($0.fileType)/\($0.creator)" } ?? "none"
        logger.trace("getAttributes: '\(afpItem.name)' nodeID=\(afpItem.nodeID) finderInfo=\(afpItem.finderInfo != nil) type/creator=\(typeCreator)")
        reply(afpItem.buildAttributes(), nil)
    }

    func setAttributes(_ request: FSItem.SetAttributesRequest, on item: FSItem, replyHandler reply: @escaping (FSItem.Attributes?, Error?) -> Void) {
        guard let afpItem = item as? AFPItem else {
            reply(nil, POSIXError(.EINVAL))
            return
        }

        // AFP 2.x has limited attribute support
        // For now, just return the current attributes (read-only volume behavior)
        reply(afpItem.buildAttributes(), nil)
    }

    // Cache TTL for item lookups (15 seconds)
    private static let itemCacheTTL: TimeInterval = 15.0

    func lookupItem(named name: FSFileName, inDirectory directory: FSItem, replyHandler reply: @escaping (FSItem?, FSFileName?, Error?) -> Void) {
        let nameString = name.string ?? ""

        logger.debug("lookupItem called: name='\(nameString)', directory=\(type(of: directory))")

        guard let afpDir = directory as? AFPItem, afpDir.isDirectory else {
            logger.debug("lookupItem: directory is not AFPItem directory")
            reply(nil, nil, POSIXError(.ENOTDIR))
            return
        }

        // Handle .DS_Store lookup (synthetic, in-memory only)
        if nameString == ".DS_Store" {
            logger.debug("lookupItem: ** .DS_Store lookup detected ** dir nodeID=\(afpDir.nodeID)")
            lookupDSStoreItem(inDirectory: afpDir, replyHandler: reply)
            return
        }

        // Handle AppleDouble file lookup (Finder looking for ._ files)
        if nameString.hasPrefix("._") && nameString.count > 2 {
            logger.debug("lookupItem: ** AppleDouble lookup detected ** name='\(nameString)'")
            lookupAppleDoubleItem(named: nameString, inDirectory: afpDir, replyHandler: reply)
            return
        }

        logger.debug("lookupItem: looking up '\(nameString)' in dir nodeID=\(afpDir.nodeID)")

        // Check cache first, but only use if not stale
        if let cached = itemCache.get(parentID: afpDir.nodeID, name: nameString),
           !itemCache.isStale(cached.nodeID, maxAge: Self.itemCacheTTL) {
            let hasFinderInfo = cached.finderInfo != nil
            let typeCreator = cached.finderInfo.map { "\($0.fileType)/\($0.creator)" } ?? "none"
            logger.debug("lookupItem: CACHE HIT '\(nameString)' nodeID=\(cached.nodeID) finderInfo=\(hasFinderInfo) type/creator=\(typeCreator)")
            reply(cached, name, nil)
            return
        }

        let sendableReply = unsafeBitCast(reply, to: (@Sendable (FSItem?, FSFileName?, Error?) -> Void).self)
        Task.detached { [weak self] in
            guard let self = self else {
                sendableReply(nil, nil, POSIXError(.EIO))
                return
            }
            do {
                let info = try await self.withReconnect {
                    try await self.client.getFileDirParams(
                        volumeID: self.afpVolumeID,
                        directoryID: afpDir.nodeID,
                        path: nameString
                    )
                }

                let item = AFPItem(info: info, volumeID: self.afpVolumeID)
                self.itemCache.cache(item)
                let hasFinderInfo = item.finderInfo != nil
                let typeCreator = item.finderInfo.map { "\($0.fileType)/\($0.creator)" } ?? "none"
                self.logger.debug("lookupItem: FRESH '\(nameString)' nodeID=\(item.nodeID) finderInfo=\(hasFinderInfo) type/creator=\(typeCreator)")
                sendableReply(item, name, nil)
            } catch let error as AFPError {
                if error.isNotFound {
                    sendableReply(nil, nil, POSIXError(.ENOENT))
                } else {
                    sendableReply(nil, nil, error)
                }
            } catch {
                sendableReply(nil, nil, error)
            }
        }
    }

    /// Lookup a synthetic AppleDouble item (._filename)
    /// - Parameters:
    ///   - name: The AppleDouble filename (e.g., "._SomeFile")
    ///   - afpDir: The parent directory
    ///   - reply: FSKit reply handler
    private func lookupAppleDoubleItem(named name: String, inDirectory afpDir: AFPItem, replyHandler reply: @escaping (FSItem?, FSFileName?, Error?) -> Void) {
        // Extract base filename (remove "._" prefix)
        let baseFilename = String(name.dropFirst(2))
        logger.debug("lookupAppleDoubleItem: base filename='\(baseFilename)'")

        // Check if we have a cached synthetic item
        if let cached = itemCache.get(parentID: afpDir.nodeID, name: name),
           !itemCache.isStale(cached.nodeID, maxAge: Self.itemCacheTTL) {
            logger.debug("lookupAppleDoubleItem: returning cached synthetic item")
            reply(cached, FSFileName(string: name), nil)
            return
        }

        // Extract primitive values before entering async context (for data race safety)
        let dirNodeID = afpDir.nodeID

        let sendableReply = unsafeBitCast(reply, to: (@Sendable (FSItem?, FSFileName?, Error?) -> Void).self)
        Task.detached { [weak self] in
            guard let self = self else {
                sendableReply(nil, nil, POSIXError(.EIO))
                return
            }

            do {
                // First, look up the base file to verify it exists
                let baseInfo = try await self.withReconnect {
                    try await self.client.getFileDirParams(
                        volumeID: self.afpVolumeID,
                        directoryID: dirNodeID,
                        path: baseFilename
                    )
                }

                // Don't synthesize AppleDouble for directories
                if baseInfo.isDirectory {
                    self.logger.debug("lookupAppleDoubleItem: base is directory, returning ENOENT")
                    sendableReply(nil, nil, POSIXError(.ENOENT))
                    return
                }

                // Check if the base file has metadata worth synthesizing
                let hasMetadata = ClassicMacPath.hasMetadata(
                    finderInfo: baseInfo.finderInfo?.data,
                    resourceForkLength: baseInfo.resourceForkLength
                )

                guard hasMetadata else {
                    self.logger.debug("lookupAppleDoubleItem: no metadata, returning ENOENT")
                    sendableReply(nil, nil, POSIXError(.ENOENT))
                    return
                }

                // Get AppleDouble file info (size, dates) from helper
                guard let adInfo = try await self.appleDoubleHelper.getAppleDoubleFileInfo(
                    volumeID: self.afpVolumeID,
                    directoryID: dirNodeID,
                    filename: baseFilename
                ) else {
                    self.logger.debug("lookupAppleDoubleItem: helper returned nil (no metadata)")
                    sendableReply(nil, nil, POSIXError(.ENOENT))
                    return
                }

                // Create base AFPItem for the factory method
                let baseItem = AFPItem(info: baseInfo, volumeID: self.afpVolumeID)
                self.itemCache.cache(baseItem)

                // Create synthetic AppleDouble item
                let syntheticItem = AFPItem.syntheticAppleDouble(from: baseItem, appleDoubleSize: adInfo.size)
                self.itemCache.cache(syntheticItem)

                self.logger.debug("lookupAppleDoubleItem: created synthetic item, size=\(adInfo.size)")
                sendableReply(syntheticItem, FSFileName(string: name), nil)

            } catch let error as AFPError {
                if error.isNotFound {
                    self.logger.debug("lookupAppleDoubleItem: base file not found")
                    sendableReply(nil, nil, POSIXError(.ENOENT))
                } else {
                    self.logger.debug("lookupAppleDoubleItem: AFP error: \(error)")
                    sendableReply(nil, nil, error)
                }
            } catch {
                self.logger.debug("lookupAppleDoubleItem: error: \(error)")
                sendableReply(nil, nil, error)
            }
        }
    }

    /// Lookup a synthetic .DS_Store item (in-memory cache only)
    /// - Parameters:
    ///   - afpDir: The parent directory
    ///   - reply: FSKit reply handler
    private func lookupDSStoreItem(inDirectory afpDir: AFPItem, replyHandler reply: @escaping (FSItem?, FSFileName?, Error?) -> Void) {
        let dirNodeID = afpDir.nodeID

        // Check if we have a cached synthetic item first
        if let cached = itemCache.get(parentID: dirNodeID, name: ".DS_Store") {
            logger.debug("lookupDSStoreItem: returning cached synthetic item, nodeID=\(cached.nodeID)")
            reply(cached, FSFileName(string: ".DS_Store"), nil)
            return
        }

        // Extract primitive values before Task to avoid data races
        let dirVolumeID = afpDir.volumeID

        let sendableReply = unsafeBitCast(reply, to: (@Sendable (FSItem?, FSFileName?, Error?) -> Void).self)
        Task.detached { [weak self] in
            guard let self = self else {
                sendableReply(nil, nil, POSIXError(.EIO))
                return
            }

            // Check if we have cached .DS_Store data for this directory
            let cachedSize = await self.dsStoreCache.size(parentNodeID: dirNodeID)
            if cachedSize > 0 {
                // Create synthetic item with cached data size
                let syntheticItem = AFPItem.syntheticDSStore(parentNodeID: dirNodeID, volumeID: dirVolumeID, size: cachedSize)
                self.itemCache.cache(syntheticItem)
                self.logger.debug("lookupDSStoreItem: created synthetic item from cache, size=\(cachedSize)")
                sendableReply(syntheticItem, FSFileName(string: ".DS_Store"), nil)
            } else {
                // No cached .DS_Store - return ENOENT (Finder will create it)
                self.logger.debug("lookupDSStoreItem: no cached .DS_Store, returning ENOENT")
                sendableReply(nil, nil, POSIXError(.ENOENT))
            }
        }
    }

    func reclaimItem(_ item: FSItem, replyHandler reply: @escaping (Error?) -> Void) {
        if let afpItem = item as? AFPItem {
            logger.debug("reclaimItem: '\(afpItem.name)' nodeID=\(afpItem.nodeID) finderInfo=\(afpItem.finderInfo != nil)")
            // Close any open fork for this item
            if let forkRef = openForks.removeValue(forKey: afpItem.nodeID) {
                Task.detached { [weak self] in
                    try? await self?.client.closeFork(forkRef)
                }
            }
            itemCache.remove(nodeID: afpItem.nodeID)
        }
        reply(nil)
    }

    func readSymbolicLink(_ item: FSItem, replyHandler reply: @escaping (FSFileName?, Error?) -> Void) {
        // Classic Mac OS doesn't have symlinks
        reply(nil, POSIXError(.ENOTSUP))
    }

    func createItem(named name: FSFileName, type: FSItem.ItemType, inDirectory directory: FSItem, attributes: FSItem.SetAttributesRequest, replyHandler reply: @escaping (FSItem?, FSFileName?, Error?) -> Void) {
        guard let afpDir = directory as? AFPItem, afpDir.isDirectory else {
            reply(nil, nil, POSIXError(.ENOTDIR))
            return
        }

        let nameString = name.string ?? ""

        // Handle .DS_Store creation - create synthetic item in memory only
        if nameString == ".DS_Store" {
            logger.debug("createItem: .DS_Store creation requested, creating synthetic item")
            // Extract primitive values before Task to avoid data races
            let dirNodeID = afpDir.nodeID
            let dirVolumeID = afpDir.volumeID
            let sendableReply = unsafeBitCast(reply, to: (@Sendable (FSItem?, FSFileName?, Error?) -> Void).self)
            Task.detached { [weak self] in
                guard let self = self else {
                    sendableReply(nil, nil, POSIXError(.EIO))
                    return
                }
                // Initialize empty .DS_Store data in cache
                await self.dsStoreCache.set(parentNodeID: dirNodeID, data: Data())
                // Create synthetic item with size 0
                let syntheticItem = AFPItem.syntheticDSStore(parentNodeID: dirNodeID, volumeID: dirVolumeID, size: 0)
                self.itemCache.cache(syntheticItem)
                self.logger.debug("createItem: created synthetic .DS_Store, nodeID=\(syntheticItem.nodeID)")
                sendableReply(syntheticItem, name, nil)
            }
            return
        }

        // Block AppleDouble files - they clutter Classic Mac volumes
        if nameString.hasPrefix("._") {
            reply(nil, nil, POSIXError(.EACCES))
            return
        }
        let isDir = (type == .directory)

        let sendableReply = unsafeBitCast(reply, to: (@Sendable (FSItem?, FSFileName?, Error?) -> Void).self)
        Task.detached { [weak self] in
            guard let self = self else {
                sendableReply(nil, nil, POSIXError(.EIO))
                return
            }
            do {
                if isDir {
                    let _ = try await self.client.createDirectory(
                        volumeID: self.afpVolumeID,
                        directoryID: afpDir.nodeID,
                        name: nameString
                    )
                    // Fetch the created directory's info
                    let info = try await self.client.getFileDirParams(
                        volumeID: self.afpVolumeID,
                        directoryID: afpDir.nodeID,
                        path: nameString
                    )
                    let item = AFPItem(info: info, volumeID: self.afpVolumeID)
                    self.itemCache.cache(item)
                    sendableReply(item, name, nil)
                } else {
                    try await self.client.createFile(
                        volumeID: self.afpVolumeID,
                        directoryID: afpDir.nodeID,
                        name: nameString
                    )
                    // Fetch the created file's info
                    let info = try await self.client.getFileDirParams(
                        volumeID: self.afpVolumeID,
                        directoryID: afpDir.nodeID,
                        path: nameString
                    )
                    let item = AFPItem(info: info, volumeID: self.afpVolumeID)
                    self.itemCache.cache(item)
                    sendableReply(item, name, nil)
                }
            } catch {
                sendableReply(nil, nil, error)
            }
        }
    }

    func createSymbolicLink(named name: FSFileName, inDirectory directory: FSItem, attributes: FSItem.SetAttributesRequest, linkContents: FSFileName, replyHandler reply: @escaping (FSItem?, FSFileName?, Error?) -> Void) {
        // Classic Mac OS doesn't have symlinks
        reply(nil, nil, POSIXError(.ENOTSUP))
    }

    func createLink(to item: FSItem, named name: FSFileName, inDirectory directory: FSItem, replyHandler reply: @escaping (FSFileName?, Error?) -> Void) {
        // Classic Mac OS doesn't have hard links
        reply(nil, POSIXError(.ENOTSUP))
    }

    func removeItem(_ item: FSItem, named name: FSFileName, fromDirectory directory: FSItem, replyHandler reply: @escaping (Error?) -> Void) {
        guard let afpItem = item as? AFPItem,
              let afpDir = directory as? AFPItem else {
            reply(POSIXError(.EINVAL))
            return
        }

        // Handle synthetic .DS_Store removal
        if afpItem.isSyntheticDSStore {
            logger.debug("removeItem: removing synthetic .DS_Store from cache")
            let sendableReply = unsafeBitCast(reply, to: (@Sendable (Error?) -> Void).self)
            Task.detached { [weak self] in
                guard let self = self else {
                    sendableReply(POSIXError(.EIO))
                    return
                }
                await self.dsStoreCache.remove(parentNodeID: afpDir.nodeID)
                self.itemCache.remove(nodeID: afpItem.nodeID)
                sendableReply(nil)
            }
            return
        }

        let sendableReply = unsafeBitCast(reply, to: (@Sendable (Error?) -> Void).self)
        Task.detached { [weak self] in
            guard let self = self else {
                sendableReply(POSIXError(.EIO))
                return
            }
            do {
                try await self.client.delete(
                    volumeID: self.afpVolumeID,
                    directoryID: afpDir.nodeID,
                    path: afpItem.name
                )
                self.itemCache.remove(nodeID: afpItem.nodeID)
                sendableReply(nil)
            } catch {
                sendableReply(error)
            }
        }
    }

    func renameItem(_ item: FSItem, inDirectory sourceDirectory: FSItem, named sourceName: FSFileName, to destinationName: FSFileName, inDirectory destinationDirectory: FSItem, overItem: FSItem?, replyHandler reply: @escaping (FSFileName?, Error?) -> Void) {
        guard let afpItem = item as? AFPItem,
              let srcDir = sourceDirectory as? AFPItem,
              let dstDir = destinationDirectory as? AFPItem else {
            reply(nil, POSIXError(.EINVAL))
            return
        }

        // AFP 2.x FPRename only supports same-directory renames
        guard srcDir.nodeID == dstDir.nodeID else {
            reply(nil, POSIXError(.EXDEV))  // Cross-device link not supported
            return
        }

        // Extract primitive values before entering async context
        let newName = destinationName.string ?? ""
        let srcDirID = srcDir.nodeID
        let dstDirID = dstDir.nodeID
        let itemName = afpItem.name
        let itemNodeID = afpItem.nodeID
        let overItemInfo: (name: String, nodeID: UInt32)? = (overItem as? AFPItem).map { ($0.name, $0.nodeID) }

        let sendableReply = unsafeBitCast(reply, to: (@Sendable (FSFileName?, Error?) -> Void).self)
        Task.detached { [weak self] in
            guard let self = self else {
                sendableReply(nil, POSIXError(.EIO))
                return
            }
            do {
                // If there's an item to overwrite, delete it first
                if let overItemInfo = overItemInfo {
                    try await self.client.delete(
                        volumeID: self.afpVolumeID,
                        directoryID: dstDirID,
                        path: overItemInfo.name
                    )
                    self.itemCache.remove(nodeID: overItemInfo.nodeID)
                }

                // Perform the rename
                try await self.client.rename(
                    volumeID: self.afpVolumeID,
                    directoryID: srcDirID,
                    oldPath: itemName,
                    newName: newName
                )

                // Update cache
                self.itemCache.remove(nodeID: itemNodeID)

                sendableReply(FSFileName(string: newName), nil)
            } catch {
                sendableReply(nil, error)
            }
        }
    }

    func enumerateDirectory(_ directory: FSItem, startingAt cookie: FSDirectoryCookie, verifier: FSDirectoryVerifier, attributes: FSItem.GetAttributesRequest?, packer: FSDirectoryEntryPacker, replyHandler reply: @escaping (FSDirectoryVerifier, Error?) -> Void) {
        logger.debug("enumerateDirectory called: volumeID=\(self.afpVolumeID) directory=\(String(describing: (directory as? AFPItem)?.nodeID))")
        logger.info("enumerateDirectory called for directory nodeID=\(String(describing: (directory as? AFPItem)?.nodeID))")

        guard let afpDir = directory as? AFPItem, afpDir.isDirectory else {
            logger.error("enumerateDirectory: not a directory or wrong type")
            reply(verifier, POSIXError(.ENOTDIR))
            return
        }

        // Extract primitive values before entering async context
        let dirNodeID = afpDir.nodeID
        let parentDirID = afpDir.parentDirectoryID
        let cookieValue = cookie.rawValue
        let verifierValue = verifier.rawValue
        let isInitial = (cookie == .initial)
        let wantsAttributes = (attributes != nil)

        // Use nonisolated(unsafe) to capture the packer (FSKit guarantees single-threaded access)
        nonisolated(unsafe) let unsafePacker = packer

        let sendableReply = unsafeBitCast(reply, to: (@Sendable (FSDirectoryVerifier, Error?) -> Void).self)
        Task.detached { [weak self] in
            guard let self = self else {
                sendableReply(FSDirectoryVerifier(rawValue: verifierValue), POSIXError(.EIO))
                return
            }
            do {
                // AFP enumerate uses 1-based indexing
                let startIndex = UInt16(truncatingIfNeeded: cookieValue) + 1

                self.logger.trace("Calling AFP enumerate: volumeID=\(self.afpVolumeID), dirNodeID=\(dirNodeID), startIndex=\(startIndex)")

                let items = try await self.withReconnect {
                    try await self.client.enumerate(
                        volumeID: self.afpVolumeID,
                        directoryID: dirNodeID,
                        startIndex: startIndex
                    )
                }

                self.logger.info("AFP enumerate returned \(items.count) items")

                // If no attributes requested, pack "." and ".." first (only for initial enumeration)
                if !wantsAttributes && isInitial {
                    // Pack "." entry
                    let dotID = FSItem.Identifier(rawValue: UInt64(dirNodeID)) ?? .rootDirectory
                    _ = unsafePacker.packEntry(
                        name: FSFileName(string: "."),
                        itemType: .directory,
                        itemID: dotID,
                        nextCookie: FSDirectoryCookie(rawValue: 0),
                        attributes: nil
                    )

                    // Pack ".." entry
                    let dotDotID = FSItem.Identifier(rawValue: UInt64(parentDirID)) ?? .parentOfRoot
                    _ = unsafePacker.packEntry(
                        name: FSFileName(string: ".."),
                        itemType: .directory,
                        itemID: dotDotID,
                        nextCookie: FSDirectoryCookie(rawValue: 0),
                        attributes: nil
                    )
                }

                for (offset, info) in items.enumerated() {
                    let item = AFPItem(info: info, volumeID: self.afpVolumeID)
                    self.itemCache.cache(item)

                    // Debug: log finderInfo status for each enumerated item
                    let hasFinderInfo = item.finderInfo != nil
                    let typeCreator = item.finderInfo.map { "\($0.fileType)/\($0.creator)" } ?? "none"
                    self.logger.trace("enumerate: '\(info.name)' nodeID=\(item.nodeID) finderInfo=\(hasFinderInfo) type/creator=\(typeCreator)")

                    let name = FSFileName(string: info.name)
                    let nextCookie = FSDirectoryCookie(rawValue: UInt64(startIndex) + UInt64(offset))
                    let itemAttrs = wantsAttributes ? item.buildAttributes() : nil

                    let shouldContinue = unsafePacker.packEntry(
                        name: name,
                        itemType: item.itemType,
                        itemID: item.itemIdentifier,
                        nextCookie: nextCookie,
                        attributes: itemAttrs
                    )

                    if !shouldContinue {
                        break
                    }
                }

                // Use a simple verifier (just use 1 - we don't track directory version)
                sendableReply(FSDirectoryVerifier(rawValue: 1), nil)
            } catch {
                self.logger.error("enumerateDirectory failed: \(error)")

                // Convert to appropriate POSIX error
                if let posixError = error as? POSIXError {
                    sendableReply(FSDirectoryVerifier(rawValue: verifierValue), posixError)
                } else if let afpError = error as? AFPError {
                    self.logger.error("AFP error: \(afpError)")
                    sendableReply(FSDirectoryVerifier(rawValue: verifierValue), POSIXError(.EIO))
                } else {
                    // Unknown error - likely network issue
                    self.logger.error("Unknown error type: \(type(of: error))")
                    sendableReply(FSDirectoryVerifier(rawValue: verifierValue), POSIXError(.EIO))
                }
            }
        }
    }
}

// MARK: - FSVolume.OpenCloseOperations

extension AFPVolume: FSVolume.OpenCloseOperations {

    func openItem(_ item: FSItem, modes: FSVolume.OpenModes, replyHandler reply: @escaping (Error?) -> Void) {
        logger.debug("openItem called: item=\(type(of: item)), modes=\(modes.rawValue)")
        logger.debug("openItem called: item=\(type(of: item)), modes=\(modes.rawValue)")

        guard let afpItem = item as? AFPItem else {
            logger.debug("openItem: item is not AFPItem, type=\(type(of: item))")
            logger.debug("openItem: item is not AFPItem, type=\(type(of: item))")
            reply(POSIXError(.EINVAL))
            return
        }

        logger.debug("openItem: afpItem name=\(afpItem.name), isDirectory=\(afpItem.isDirectory), nodeID=\(afpItem.nodeID)")
        logger.debug("openItem: afpItem name=\(afpItem.name), isDirectory=\(afpItem.isDirectory), nodeID=\(afpItem.nodeID)")

        // Directories can be "opened" for enumeration - no fork to open
        if afpItem.isDirectory {
            afpItem.openModes = modes
            reply(nil)
            return
        }

        // Synthetic AppleDouble items don't have AFP forks to open
        if afpItem.isSyntheticAppleDouble {
            logger.debug("openItem: synthetic AppleDouble item, no AFP fork to open")
            afpItem.openModes = modes
            reply(nil)
            return
        }

        // Synthetic .DS_Store items don't have AFP forks to open
        if afpItem.isSyntheticDSStore {
            logger.debug("openItem: synthetic .DS_Store item, no AFP fork to open")
            afpItem.openModes = modes
            reply(nil)
            return
        }

        // For files, determine access mode and open the data fork
        let accessMode: ForkAccessMode = modes.contains(.write) ? .readWrite : .readOnly

        logger.debug("openItem: starting fork open for file '\(afpItem.name)' parentDirID=\(afpItem.parentDirectoryID)")

        let sendableReply = unsafeBitCast(reply, to: (@Sendable (Error?) -> Void).self)
        Task.detached { [weak self] in
            guard let self = self else {
                self?.logger.debug("openItem: self is nil")
                sendableReply(POSIXError(.EIO))
                return
            }
            do {
                self.logger.debug("openItem: calling openFork")
                let forkRefNum = try await self.withReconnect {
                    try await self.client.openFork(
                        volumeID: self.afpVolumeID,
                        directoryID: afpItem.parentDirectoryID,
                        path: afpItem.name,
                        resourceFork: false,
                        accessMode: accessMode
                    )
                }

                self.logger.debug("openItem: openFork succeeded, forkRefNum=\(forkRefNum)")

                // Track the open fork
                self.openForks[afpItem.nodeID] = forkRefNum
                afpItem.openModes = modes

                sendableReply(nil)
            } catch {
                self.logger.debug("openItem: openFork failed: \(error)")
                sendableReply(error)
            }
        }
    }

    func closeItem(_ item: FSItem, modes keepingModes: FSVolume.OpenModes, replyHandler reply: @escaping (Error?) -> Void) {
        guard let afpItem = item as? AFPItem else {
            reply(POSIXError(.EINVAL))
            return
        }

        // Synthetic AppleDouble items don't have AFP forks to close
        if afpItem.isSyntheticAppleDouble {
            afpItem.openModes = keepingModes
            reply(nil)
            return
        }

        // Synthetic .DS_Store items don't have AFP forks to close
        if afpItem.isSyntheticDSStore {
            afpItem.openModes = keepingModes
            reply(nil)
            return
        }

        // If we're closing completely (no modes to keep)
        if keepingModes.isEmpty {
            if let forkRef = openForks.removeValue(forKey: afpItem.nodeID) {
                let sendableReply = unsafeBitCast(reply, to: (@Sendable (Error?) -> Void).self)
                Task.detached { [weak self] in
                    do {
                        try await self?.client.closeFork(forkRef)
                        afpItem.openModes = []
                        sendableReply(nil)
                    } catch {
                        sendableReply(error)
                    }
                }
            } else {
                reply(nil)
            }
        } else {
            // Partial close - just update the modes we're keeping
            afpItem.openModes = keepingModes
            reply(nil)
        }
    }
}

// MARK: - FSVolume.ReadWriteOperations

extension AFPVolume: FSVolume.ReadWriteOperations {

    func read(from item: FSItem, at offset: Int64, length: Int, into buffer: FSMutableFileDataBuffer, replyHandler reply: @escaping (Int, Error?) -> Void) {
        guard let afpItem = item as? AFPItem else {
            reply(0, POSIXError(.EINVAL))
            return
        }

        // Dispatch synthetic AppleDouble reads to helper method
        if afpItem.isSyntheticAppleDouble {
            readAppleDoubleData(from: afpItem, at: offset, length: length, into: buffer, replyHandler: reply)
            return
        }

        // Dispatch synthetic .DS_Store reads to helper method
        if afpItem.isSyntheticDSStore {
            readDSStoreData(from: afpItem, at: offset, length: length, into: buffer, replyHandler: reply)
            return
        }

        guard let forkRef = openForks[afpItem.nodeID] else {
            reply(0, POSIXError(.EBADF))
            return
        }

        // Check for overflow (AFP 2.x uses 32-bit offsets)
        guard offset <= Int32.max, length <= Int32.max else {
            reply(0, POSIXError(.EOVERFLOW))
            return
        }

        let sendableReply = unsafeBitCast(reply, to: (@Sendable (Int, Error?) -> Void).self)
        Task.detached { [weak self] in
            guard let self = self else {
                sendableReply(0, POSIXError(.EIO))
                return
            }
            do {
                let data = try await self.withReconnect {
                    try await self.client.read(
                        forkRefNum: forkRef,
                        offset: Int32(offset),
                        length: Int32(length)
                    )
                }

                // Copy data into the buffer
                let bytesRead = min(data.count, buffer.length)
                if bytesRead > 0 {
                    data.withUnsafeBytes { srcPtr in
                        buffer.withUnsafeMutableBytes { dstPtr in
                            memcpy(dstPtr.baseAddress, srcPtr.baseAddress, bytesRead)
                        }
                    }
                }
                sendableReply(bytesRead, nil)
            } catch let error as AFPError {
                if case .afpError(let code, _) = error,
                   AFPResultCode(rawValue: code) == .eofErr {
                    // EOF is not an error
                    sendableReply(0, nil)
                } else {
                    sendableReply(0, error)
                }
            } catch {
                sendableReply(0, error)
            }
        }
    }

    /// Read synthesized AppleDouble data for a synthetic ._* item
    private func readAppleDoubleData(from afpItem: AFPItem, at offset: Int64, length: Int, into buffer: FSMutableFileDataBuffer, replyHandler reply: @escaping (Int, Error?) -> Void) {
        // Extract base filename from synthetic item name (remove "._" prefix)
        let syntheticName = afpItem.name
        guard syntheticName.hasPrefix("._") else {
            logger.debug("readAppleDoubleData: item name doesn't start with ._ : '\(syntheticName)'")
            reply(0, POSIXError(.EINVAL))
            return
        }
        let baseFilename = String(syntheticName.dropFirst(2))

        logger.debug("readAppleDoubleData: reading AppleDouble for '\(baseFilename)' offset=\(offset) length=\(length)")

        // Extract primitive values before entering async context (for data race safety)
        let parentDirID = afpItem.parentDirectoryID

        // Use nonisolated(unsafe) to capture the buffer (FSKit guarantees single-threaded access)
        nonisolated(unsafe) let unsafeBuffer = buffer

        let sendableReply = unsafeBitCast(reply, to: (@Sendable (Int, Error?) -> Void).self)
        Task.detached { [weak self] in
            guard let self = self else {
                sendableReply(0, POSIXError(.EIO))
                return
            }

            do {
                // Get the synthesized AppleDouble data from helper
                guard let appleDoubleData = try await self.appleDoubleHelper.readAppleDouble(
                    volumeID: self.afpVolumeID,
                    directoryID: parentDirID,
                    filename: baseFilename
                ) else {
                    // No metadata - shouldn't happen if lookupItem worked correctly
                    self.logger.debug("readAppleDoubleData: no AppleDouble data available")
                    sendableReply(0, POSIXError(.ENOENT))
                    return
                }

                // Extract requested byte range
                let dataSize = appleDoubleData.count
                let startOffset = Int(offset)

                // Check if offset is beyond data
                if startOffset >= dataSize {
                    self.logger.debug("readAppleDoubleData: offset \(startOffset) >= dataSize \(dataSize), returning 0 bytes (EOF)")
                    sendableReply(0, nil)
                    return
                }

                // Calculate how many bytes to read
                let availableBytes = dataSize - startOffset
                let bytesToRead = min(length, availableBytes)

                // Copy data into buffer
                if bytesToRead > 0 {
                    let subdata = appleDoubleData.subdata(in: startOffset..<(startOffset + bytesToRead))
                    subdata.withUnsafeBytes { srcPtr in
                        unsafeBuffer.withUnsafeMutableBytes { dstPtr in
                            memcpy(dstPtr.baseAddress, srcPtr.baseAddress, bytesToRead)
                        }
                    }
                }

                self.logger.debug("readAppleDoubleData: read \(bytesToRead) bytes from offset \(startOffset)")
                sendableReply(bytesToRead, nil)

            } catch {
                self.logger.debug("readAppleDoubleData: error: \(error)")
                sendableReply(0, error)
            }
        }
    }

    /// Read from synthetic .DS_Store cache
    private func readDSStoreData(from afpItem: AFPItem, at offset: Int64, length: Int, into buffer: FSMutableFileDataBuffer, replyHandler reply: @escaping (Int, Error?) -> Void) {
        logger.debug("readDSStoreData: reading .DS_Store offset=\(offset) length=\(length)")

        // Extract primitive values before entering async context (for data race safety)
        let parentDirID = afpItem.parentDirectoryID

        // Use nonisolated(unsafe) to capture the buffer (FSKit guarantees single-threaded access)
        nonisolated(unsafe) let unsafeBuffer = buffer

        let sendableReply = unsafeBitCast(reply, to: (@Sendable (Int, Error?) -> Void).self)
        Task.detached { [weak self] in
            guard let self = self else {
                sendableReply(0, POSIXError(.EIO))
                return
            }

            // Get cached .DS_Store data
            guard let dsStoreData = await self.dsStoreCache.get(parentNodeID: parentDirID) else {
                self.logger.debug("readDSStoreData: no cached data")
                sendableReply(0, POSIXError(.ENOENT))
                return
            }

            // Extract requested byte range
            let dataSize = dsStoreData.count
            let startOffset = Int(offset)

            // Check if offset is beyond data
            if startOffset >= dataSize {
                self.logger.debug("readDSStoreData: offset \(startOffset) >= dataSize \(dataSize), returning 0 bytes (EOF)")
                sendableReply(0, nil)
                return
            }

            // Calculate how many bytes to read
            let availableBytes = dataSize - startOffset
            let bytesToRead = min(length, availableBytes)

            // Copy data into buffer
            if bytesToRead > 0 {
                let subdata = dsStoreData.subdata(in: startOffset..<(startOffset + bytesToRead))
                subdata.withUnsafeBytes { srcPtr in
                    unsafeBuffer.withUnsafeMutableBytes { dstPtr in
                        memcpy(dstPtr.baseAddress, srcPtr.baseAddress, bytesToRead)
                    }
                }
            }

            self.logger.debug("readDSStoreData: read \(bytesToRead) bytes from offset \(startOffset)")
            sendableReply(bytesToRead, nil)
        }
    }

    func write(contents data: Data, to item: FSItem, at offset: Int64, replyHandler reply: @escaping (Int, Error?) -> Void) {
        guard let afpItem = item as? AFPItem else {
            reply(0, POSIXError(.EINVAL))
            return
        }

        // Handle synthetic .DS_Store writes - store in memory only
        if afpItem.isSyntheticDSStore {
            writeDSStoreData(to: afpItem, data: data, at: offset, replyHandler: reply)
            return
        }

        // Block writes to AppleDouble files
        if afpItem.name.hasPrefix("._") {
            reply(0, POSIXError(.EACCES))
            return
        }

        guard let forkRef = openForks[afpItem.nodeID] else {
            reply(0, POSIXError(.EBADF))
            return
        }

        guard afpItem.openModes.contains(.write) else {
            reply(0, POSIXError(.EBADF))
            return
        }

        // Check for overflow
        guard offset <= Int32.max else {
            reply(0, POSIXError(.EOVERFLOW))
            return
        }

        let sendableReply = unsafeBitCast(reply, to: (@Sendable (Int, Error?) -> Void).self)
        Task.detached { [weak self] in
            guard let self = self else {
                sendableReply(0, POSIXError(.EIO))
                return
            }
            do {
                _ = try await self.withReconnect {
                    try await self.client.write(
                        forkRefNum: forkRef,
                        offset: Int32(offset),
                        data: data
                    )
                }
                sendableReply(data.count, nil)
            } catch {
                sendableReply(0, error)
            }
        }
    }

    /// Write to synthetic .DS_Store cache
    private func writeDSStoreData(to afpItem: AFPItem, data: Data, at offset: Int64, replyHandler reply: @escaping (Int, Error?) -> Void) {
        logger.debug("writeDSStoreData: writing \(data.count) bytes at offset \(offset)")

        // Extract primitive values before entering async context (for data race safety)
        let parentDirID = afpItem.parentDirectoryID

        let sendableReply = unsafeBitCast(reply, to: (@Sendable (Int, Error?) -> Void).self)
        Task.detached { [weak self] in
            guard let self = self else {
                sendableReply(0, POSIXError(.EIO))
                return
            }

            // Get existing cached data (or empty if none)
            var existingData = await self.dsStoreCache.get(parentNodeID: parentDirID) ?? Data()

            let startOffset = Int(offset)
            let endOffset = startOffset + data.count

            // Expand data if necessary
            if endOffset > existingData.count {
                existingData.append(Data(count: endOffset - existingData.count))
            }

            // Write the new data at the specified offset
            existingData.replaceSubrange(startOffset..<endOffset, with: data)

            // Store back to cache
            await self.dsStoreCache.set(parentNodeID: parentDirID, data: existingData)

            // Note: We don't update the cached item's size here - next lookup
            // will recreate the synthetic item with correct size from dsStoreCache

            self.logger.debug("writeDSStoreData: wrote \(data.count) bytes, total size now \(existingData.count)")
            sendableReply(data.count, nil)
        }
    }
}

// MARK: - FSVolume.XattrOperations

extension AFPVolume: FSVolume.XattrOperations {

    // Maximum xattr size (16MB for resource fork, 32 bytes for FinderInfo)
    var maximumXattrSize: Int {
        return 16 * 1024 * 1024  // 16 MB
    }

    // Note: We do NOT implement supportedXattrNames to get "general" xattr support
    // rather than "limited" support. FSKit will call xattrs(of:) to list available xattrs.

    func xattrs(of item: FSItem) async throws -> [FSFileName] {
        logger.debug("xattrs(of:) called for item: \(type(of: item))")

        guard let afpItem = item as? AFPItem else {
            logger.debug("xattrs: not an AFPItem")
            throw POSIXError(.EINVAL)
        }

        let typeCreator = afpItem.finderInfo.map { "\($0.fileType)/\($0.creator)" } ?? "none"
        logger.debug("xattrs: item '\(afpItem.name)' nodeID=\(afpItem.nodeID) isDir=\(afpItem.isDirectory) finderInfo=\(afpItem.finderInfo != nil) type/creator=\(typeCreator) rsrcLen=\(afpItem.resourceForkLength)")

        // Synthetic AppleDouble items don't have their own xattrs - they ARE the metadata carrier
        if afpItem.isSyntheticAppleDouble {
            logger.debug("xattrs: synthetic AppleDouble item, returning empty list")
            return []
        }

        // Synthetic .DS_Store items don't have xattrs
        if afpItem.isSyntheticDSStore {
            logger.debug("xattrs: synthetic .DS_Store item, returning empty list")
            return []
        }

        // Refresh item metadata if stale (ensure finderInfo is current)
        try await refreshItemIfStale(afpItem)
        let typeCreatorAfter = afpItem.finderInfo.map { "\($0.fileType)/\($0.creator)" } ?? "none"
        logger.debug("xattrs: AFTER REFRESH '\(afpItem.name)' finderInfo=\(afpItem.finderInfo != nil) type/creator=\(typeCreatorAfter) rsrcLen=\(afpItem.resourceForkLength)")

        var names: [FSFileName] = []

        // Both files and directories can have FinderInfo (window position, custom icons, etc.)
        if afpItem.finderInfo != nil {
            names.append(FSFileName(string: "com.apple.FinderInfo"))
        }

        // Only files can have ResourceFork (directories don't have resource forks)
        if !afpItem.isDirectory && afpItem.resourceForkLength > 0 {
            names.append(FSFileName(string: "com.apple.ResourceFork"))
        }

        logger.debug("xattrs: returning \(names.count) names")
        return names
    }

    func xattr(named name: FSFileName, of item: FSItem) async throws -> Data {
        let xattrName = name.string ?? ""
        logger.debug("getXattr called: name='\(xattrName)' item=\(type(of: item))")

        guard let afpItem = item as? AFPItem else {
            logger.debug("getXattr: not an AFPItem")
            throw POSIXError(.EINVAL)
        }

        logger.debug("getXattr: item '\(afpItem.name)' nodeID=\(afpItem.nodeID)")

        // Synthetic AppleDouble items don't have their own xattrs
        if afpItem.isSyntheticAppleDouble {
            logger.debug("getXattr: synthetic AppleDouble item, throwing ENOATTR")
            throw POSIXError(.ENOATTR)
        }

        // Synthetic .DS_Store items don't have xattrs
        if afpItem.isSyntheticDSStore {
            logger.debug("getXattr: synthetic .DS_Store item, throwing ENOATTR")
            throw POSIXError(.ENOATTR)
        }

        // Refresh item metadata if stale (ensure FinderInfo and resourceForkLength are current)
        try await refreshItemIfStale(afpItem)

        switch xattrName {
        case "com.apple.FinderInfo":
            // Return 32-byte FinderInfo structure
            if let finderInfo = afpItem.finderInfo {
                let data = finderInfo.data
                logger.debug("getXattr: returning FinderInfo (\(data.count) bytes) type=\(finderInfo.fileType) creator=\(finderInfo.creator)")
                return data
            } else {
                logger.debug("getXattr: no FinderInfo, throwing ENOATTR")
                throw POSIXError(.ENOATTR)
            }

        case "com.apple.ResourceFork":
            // Read the resource fork from AFP
            if afpItem.resourceForkLength <= 0 {
                logger.debug("getXattr: no resource fork (length=\(afpItem.resourceForkLength))")
                throw POSIXError(.ENOATTR)
            }

            logger.debug("getXattr: reading resource fork (length=\(afpItem.resourceForkLength))")

            // Open, read, and close the resource fork (with reconnection support)
            let data = try await withReconnect {
                let forkRef = try await self.client.openFork(
                    volumeID: self.afpVolumeID,
                    directoryID: afpItem.parentDirectoryID,
                    path: afpItem.name,
                    resourceFork: true,
                    accessMode: .readOnly
                )

                defer {
                    Task.detached { [weak self] in
                        try? await self?.client.closeFork(forkRef)
                    }
                }

                return try await self.client.read(
                    forkRefNum: forkRef,
                    offset: 0,
                    length: Int32(afpItem.resourceForkLength)
                )
            }

            logger.debug("getXattr: read \(data.count) bytes from resource fork")
            return data

        default:
            logger.debug("getXattr: unknown xattr '\(xattrName)'")
            throw POSIXError(.ENOATTR)
        }
    }

    func setXattr(named name: FSFileName, to data: Data?, on item: FSItem, policy: FSVolume.SetXattrPolicy) async throws {
        let xattrName = name.string ?? ""
        logger.debug("setXattr called: name='\(xattrName)' item=\(type(of: item)) policy=\(String(describing: policy)) dataLen=\(data?.count ?? -1)")

        guard let afpItem = item as? AFPItem else {
            logger.debug("setXattr: not an AFPItem")
            throw POSIXError(.EINVAL)
        }

        logger.debug("setXattr: item '\(afpItem.name)' nodeID=\(afpItem.nodeID)")

        // Synthetic AppleDouble items are read-only
        if afpItem.isSyntheticAppleDouble {
            logger.debug("setXattr: synthetic AppleDouble item, throwing EACCES")
            throw POSIXError(.EACCES)
        }

        // Synthetic .DS_Store items don't support xattrs
        if afpItem.isSyntheticDSStore {
            logger.debug("setXattr: synthetic .DS_Store item, throwing ENOTSUP")
            throw POSIXError(.ENOTSUP)
        }

        // For now, we don't support writing xattrs (read-only Classic Mac behavior)
        // This could be implemented later using FPSetFileParms for FinderInfo
        // and writing to resource fork for ResourceFork
        logger.debug("setXattr: not supported (read-only)")
        throw POSIXError(.ENOTSUP)
    }
}

// MARK: - Date Extension for timespec

extension Date {
    /// Convert Date to timespec with stable nanosecond handling.
    /// AFP timestamps are second-resolution, so we truncate nanoseconds to avoid
    /// floating-point precision artifacts that could cause Finder cache invalidation.
    var timespec: timespec {
        let interval = self.timeIntervalSince1970
        // Use floor() for consistent truncation toward negative infinity
        let sec = Int(floor(interval))
        // For AFP sources (which are second-resolution), the fractional part should be ~0.
        // Truncate nanoseconds to microsecond precision to avoid floating-point noise.
        // This ensures timestamps are stable across multiple reads.
        let fractional = interval - floor(interval)
        // Round to microseconds then convert to nanoseconds for stability
        let usec = Int((fractional * 1_000_000).rounded())
        let nsec = usec * 1000
        return Darwin.timespec(tv_sec: sec, tv_nsec: nsec)
    }
}
