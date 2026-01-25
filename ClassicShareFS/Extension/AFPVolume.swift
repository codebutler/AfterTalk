// AFPVolume.swift
// ClassicShareFS
//
// FSKit volume implementation for AFP 2.1/2.2 volumes

import Foundation
@preconcurrency import FSKit
import os.log
import AFPProtocol
import Utilities

/// FSKit volume implementation for an AFP volume
final class AFPVolume: FSVolume, @unchecked Sendable {
    private let logger = Logger(subsystem: "com.classicshare.fs", category: "Volume")

    // AFP connection
    let client: AFPClient
    let afpVolumeID: UInt16
    let afpVolumeName: String

    // Item cache
    private var itemCache = AFPItemCache()

    // Root item (cached after activation)
    private var rootItem: AFPItem?

    // Open fork tracking (item nodeID -> fork ref num)
    private var openForks: [UInt32: UInt16] = [:]

    // Root directory ID (always 2 in AFP)
    private static let rootDirectoryID: UInt32 = 2

    // Debug logging to file (for sandbox debugging)
    func debugLog(_ msg: String) {
        // Try multiple locations in case of sandbox restrictions
        let paths = ["/tmp/csafp_debug.log", "/var/tmp/csafp_debug.log"]
        for debugFile in paths {
            do {
                if FileManager.default.fileExists(atPath: debugFile) {
                    let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: debugFile))
                    handle.seekToEndOfFile()
                    handle.write("\(Date()): \(msg)\n".data(using: .utf8)!)
                    handle.closeFile()
                } else {
                    try "\(Date()): \(msg)\n".write(toFile: debugFile, atomically: true, encoding: .utf8)
                }
                return  // Success, stop trying
            } catch {
                continue  // Try next path
            }
        }
    }

    init(volumeID: FSVolume.Identifier, volumeName: FSFileName, client: AFPClient, afpVolumeID: UInt16) {
        self.client = client
        self.afpVolumeID = afpVolumeID
        self.afpVolumeName = volumeName.string ?? "AFP Volume"

        super.init(volumeID: volumeID, volumeName: volumeName)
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
        let stats = FSStatFSResult(fileSystemTypeName: "afp")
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
        debugLog("activate called for volume '\(self.afpVolumeName)'")

        // Create and cache root item
        let root = AFPItem.rootItem(volumeID: afpVolumeID)
        itemCache.cache(root)
        rootItem = root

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

            // Clear cache
            self.itemCache.clear()
            self.rootItem = nil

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
        debugLog("getAttributes called: item=\(type(of: item))")

        guard let afpItem = item as? AFPItem else {
            debugLog("getAttributes: item is not AFPItem")
            reply(nil, POSIXError(.EINVAL))
            return
        }

        debugLog("getAttributes: afpItem name=\(afpItem.name), nodeID=\(afpItem.nodeID)")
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
        debugLog("lookupItem called: name=\(name.string ?? "<nil>"), directory=\(type(of: directory))")

        guard let afpDir = directory as? AFPItem, afpDir.isDirectory else {
            debugLog("lookupItem: directory is not AFPItem directory")
            reply(nil, nil, POSIXError(.ENOTDIR))
            return
        }

        let nameString = name.string ?? ""
        debugLog("lookupItem: looking up '\(nameString)' in dir nodeID=\(afpDir.nodeID)")

        // Check cache first, but only use if not stale
        if let cached = itemCache.get(parentID: afpDir.nodeID, name: nameString),
           !itemCache.isStale(cached.nodeID, maxAge: Self.itemCacheTTL) {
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
                let info = try await self.client.getFileDirParams(
                    volumeID: self.afpVolumeID,
                    directoryID: afpDir.nodeID,
                    path: nameString
                )

                let item = AFPItem(info: info, volumeID: self.afpVolumeID)
                self.itemCache.cache(item)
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

    func reclaimItem(_ item: FSItem, replyHandler reply: @escaping (Error?) -> Void) {
        if let afpItem = item as? AFPItem {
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

                self.logger.info("Calling AFP enumerate: volumeID=\(self.afpVolumeID), dirNodeID=\(dirNodeID), startIndex=\(startIndex)")

                // Debug: write to file before enumerate
                try? "Before enumerate: vol=\(self.afpVolumeID), dir=\(dirNodeID)\n".write(toFile: "/tmp/csafp_debug.log", atomically: false, encoding: .utf8)

                let items = try await self.client.enumerate(
                    volumeID: self.afpVolumeID,
                    directoryID: dirNodeID,
                    startIndex: startIndex
                )

                self.logger.info("AFP enumerate returned \(items.count) items")
                // Debug: write success
                if let fh = FileHandle(forWritingAtPath: "/tmp/csafp_debug.log") {
                    fh.seekToEndOfFile()
                    fh.write("Enumerate success: \(items.count) items\n".data(using: .utf8)!)
                    fh.closeFile()
                }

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
                // Write debug info to file
                let debugMsg = "enumerateDirectory error: \(error), type: \(type(of: error))\n"
                try? debugMsg.write(toFile: "/tmp/csafp_debug.log", atomically: false, encoding: .utf8)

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
        logger.fault("openItem called: item=\(type(of: item)), modes=\(modes.rawValue)")
        debugLog("openItem called: item=\(type(of: item)), modes=\(modes.rawValue)")

        guard let afpItem = item as? AFPItem else {
            logger.fault("openItem: item is not AFPItem, type=\(type(of: item))")
            debugLog("openItem: item is not AFPItem, type=\(type(of: item))")
            reply(POSIXError(.EINVAL))
            return
        }

        logger.fault("openItem: afpItem name=\(afpItem.name), isDirectory=\(afpItem.isDirectory), nodeID=\(afpItem.nodeID)")
        debugLog("openItem: afpItem name=\(afpItem.name), isDirectory=\(afpItem.isDirectory), nodeID=\(afpItem.nodeID)")

        // Directories can be "opened" for enumeration - no fork to open
        if afpItem.isDirectory {
            afpItem.openModes = modes
            reply(nil)
            return
        }

        // For files, determine access mode and open the data fork
        let accessMode: ForkAccessMode = modes.contains(.write) ? .readWrite : .readOnly

        logger.fault("openItem: starting fork open for file '\(afpItem.name)' parentDirID=\(afpItem.parentDirectoryID)")

        let sendableReply = unsafeBitCast(reply, to: (@Sendable (Error?) -> Void).self)
        Task.detached { [weak self] in
            guard let self = self else {
                self?.logger.fault("openItem: self is nil")
                sendableReply(POSIXError(.EIO))
                return
            }
            do {
                self.logger.fault("openItem: calling openFork")
                let forkRefNum = try await self.client.openFork(
                    volumeID: self.afpVolumeID,
                    directoryID: afpItem.parentDirectoryID,
                    path: afpItem.name,
                    resourceFork: false,
                    accessMode: accessMode
                )

                self.logger.fault("openItem: openFork succeeded, forkRefNum=\(forkRefNum)")

                // Track the open fork
                self.openForks[afpItem.nodeID] = forkRefNum
                afpItem.openModes = modes

                sendableReply(nil)
            } catch {
                self.logger.fault("openItem: openFork failed: \(error)")
                sendableReply(error)
            }
        }
    }

    func closeItem(_ item: FSItem, modes keepingModes: FSVolume.OpenModes, replyHandler reply: @escaping (Error?) -> Void) {
        guard let afpItem = item as? AFPItem else {
            reply(POSIXError(.EINVAL))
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
                let data = try await self.client.read(
                    forkRefNum: forkRef,
                    offset: Int32(offset),
                    length: Int32(length)
                )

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

    func write(contents data: Data, to item: FSItem, at offset: Int64, replyHandler reply: @escaping (Int, Error?) -> Void) {
        guard let afpItem = item as? AFPItem else {
            reply(0, POSIXError(.EINVAL))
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
                _ = try await self.client.write(
                    forkRefNum: forkRef,
                    offset: Int32(offset),
                    data: data
                )
                sendableReply(data.count, nil)
            } catch {
                sendableReply(0, error)
            }
        }
    }
}

// MARK: - Date Extension for timespec

extension Date {
    var timespec: timespec {
        let interval = self.timeIntervalSince1970
        let sec = Int(interval)
        let nsec = Int((interval - Double(sec)) * 1_000_000_000)
        return Darwin.timespec(tv_sec: sec, tv_nsec: nsec)
    }
}
