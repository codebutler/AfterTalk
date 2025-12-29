// AFPVolume.swift
// RetroMountFS
//
// FSKit volume implementation for AFP 2.1/2.2 volumes

import Foundation
import FSKit
import os.log

/// FSKit volume implementation for an AFP volume
final class AFPVolume: FSVolume {
    private let logger = Logger(subsystem: "com.retromount.fs", category: "Volume")

    // AFP connection
    let client: AFPClient
    let volumeID: UInt16
    let volumeName: String

    // Item cache
    private var itemCache = AFPItemCache()

    // Open fork tracking
    private var openForks: [UInt64: AFPForkHandle] = [:]
    private var nextForkID: UInt64 = 1

    // Root directory ID (always 2 in AFP)
    private static let rootDirectoryID: UInt32 = 2

    init(client: AFPClient, volumeID: UInt16, volumeName: String) {
        self.client = client
        self.volumeID = volumeID
        self.volumeName = volumeName

        super.init()

        // Set volume name
        self.volumeIdentifier = FSVolumeIdentifier(
            uuid: UUID(),
            name: volumeName
        )
    }
}

// MARK: - FSVolumeOperations

extension AFPVolume: FSVolumeOperations {

    var volumeSupportedCapabilities: FSVolumeSupportedCapabilities {
        let caps = FSVolumeSupportedCapabilities()
        caps.supportsHardLinks = false
        caps.supportsSymbolicLinks = false  // Classic Mac OS doesn't have symlinks
        caps.supportsPersistentObjectIDs = true
        caps.supportsHiddenFiles = true
        caps.supports64BitObjectIDs = false  // AFP 2.x uses 32-bit node IDs
        caps.supportsExclusiveRename = false
        return caps
    }

    func mount(options: FSTaskOptionsBundle, replyHandler reply: @escaping (Error?) -> Void) {
        Task {
            do {
                try await mountAsync()
                reply(nil)
            } catch {
                logger.error("Mount failed: \(error.localizedDescription)")
                reply(error)
            }
        }
    }

    private func mountAsync() async throws {
        logger.info("Mounting volume '\(self.volumeName)'")

        // Pre-cache root directory
        let rootInfo = AFPFileInfo(
            nodeID: Self.rootDirectoryID,
            parentDirectoryID: 1,
            isDirectory: true,
            name: ""
        )
        let rootItem = AFPItem(info: rootInfo, volumeID: volumeID)
        itemCache.cache(rootItem)
    }

    func unmount(replyHandler reply: @escaping (Error?) -> Void) {
        Task {
            await unmountAsync()
            reply(nil)
        }
    }

    private func unmountAsync() async {
        logger.info("Unmounting volume '\(self.volumeName)'")

        // Close all open forks
        for (_, forkHandle) in openForks {
            try? await client.closeFork(forkHandle.forkRefNum)
        }
        openForks.removeAll()

        // Close volume
        try? await client.closeVolume(volumeID)

        // Disconnect
        await client.disconnect()
    }

    func synchronize(flags: FSSyncFlags, replyHandler reply: @escaping (Error?) -> Void) {
        // AFP doesn't have a volume-level sync
        // Forks are flushed individually
        reply(nil)
    }
}

// MARK: - FSVolumePathConfOperations

extension AFPVolume: FSVolumePathConfOperations {

    func getPathConf(
        _ item: FSItem,
        property: FSVolumePathConfProperty,
        replyHandler reply: @escaping (Int, Error?) -> Void
    ) {
        switch property {
        case .maxLinkCount:
            reply(1, nil)  // No hard links
        case .maxNameLength:
            reply(31, nil)  // HFS limit
        case .noTruncate:
            reply(1, nil)  // Names are truncated, not rejected
        case .chownRestricted:
            reply(1, nil)
        default:
            reply(0, nil)
        }
    }
}

// MARK: - FSVolumeItemOperations

extension AFPVolume: FSVolumeItemOperations {

    func getRootItem(replyHandler reply: @escaping (FSItem?, Error?) -> Void) {
        if let cachedRoot = itemCache.get(nodeID: Self.rootDirectoryID) {
            reply(cachedRoot, nil)
            return
        }

        // Create root item
        let rootInfo = AFPFileInfo(
            nodeID: Self.rootDirectoryID,
            parentDirectoryID: 1,
            isDirectory: true,
            name: ""
        )
        let rootItem = AFPItem(info: rootInfo, volumeID: volumeID)
        itemCache.cache(rootItem)
        reply(rootItem, nil)
    }

    func lookupItem(
        named name: FSFileName,
        inDirectory directory: FSItem,
        replyHandler reply: @escaping (FSItem?, Error?) -> Void
    ) {
        guard let afpDir = directory as? AFPItem, afpDir.isDirectory else {
            reply(nil, POSIXError(.ENOTDIR))
            return
        }

        let nameString = name.string ?? ""

        // Check cache first
        if let cached = itemCache.get(parentID: afpDir.nodeID, name: nameString) {
            reply(cached, nil)
            return
        }

        Task {
            do {
                let info = try await client.getFileDirParams(
                    volumeID: volumeID,
                    directoryID: afpDir.nodeID,
                    path: nameString
                )

                let item = AFPItem(info: info, volumeID: volumeID)
                itemCache.cache(item)
                reply(item, nil)
            } catch let error as AFPError {
                if error.isNotFound {
                    reply(nil, POSIXError(.ENOENT))
                } else {
                    reply(nil, error)
                }
            } catch {
                reply(nil, error)
            }
        }
    }

    func reclaimItem(_ item: FSItem, replyHandler reply: @escaping (Error?) -> Void) {
        if let afpItem = item as? AFPItem {
            itemCache.remove(nodeID: afpItem.nodeID)
        }
        reply(nil)
    }
}

// MARK: - FSVolumeDirectoryOperations

extension AFPVolume: FSVolumeDirectoryOperations {

    func enumerateDirectory(
        _ directory: FSItem,
        startingAt cookie: FSDirectoryCookie,
        verifier: FSDirectoryVerifier,
        provideItem: (FSFileName, FSItem, FSDirectoryCookie) -> Bool,
        replyHandler reply: @escaping (FSDirectoryVerifier, Error?) -> Void
    ) {
        guard let afpDir = directory as? AFPItem, afpDir.isDirectory else {
            reply(verifier, POSIXError(.ENOTDIR))
            return
        }

        Task {
            do {
                // AFP enumerate uses 1-based indexing
                // Cookie is the index of the last item returned
                let startIndex = UInt16(cookie.value) + 1

                let items = try await client.enumerate(
                    volumeID: volumeID,
                    directoryID: afpDir.nodeID,
                    startIndex: startIndex
                )

                for (offset, info) in items.enumerated() {
                    let item = AFPItem(info: info, volumeID: volumeID)
                    itemCache.cache(item)

                    let name = FSFileName(string: info.name)
                    let newCookie = FSDirectoryCookie(value: UInt64(startIndex) + UInt64(offset))

                    let shouldContinue = provideItem(name, item, newCookie)
                    if !shouldContinue {
                        break
                    }
                }

                // Use same verifier (we don't track directory changes)
                reply(verifier, nil)
            } catch {
                reply(verifier, error)
            }
        }
    }
}

// MARK: - FSVolumeOpenCloseOperations

extension AFPVolume: FSVolumeOpenCloseOperations {

    func openItem(
        _ item: FSItem,
        withMode mode: FSOpenMode,
        replyHandler reply: @escaping (FSFileHandle?, Error?) -> Void
    ) {
        guard let afpItem = item as? AFPItem, !afpItem.isDirectory else {
            reply(nil, POSIXError(.EISDIR))
            return
        }

        // Determine access mode
        let accessMode: ForkAccessMode
        switch mode {
        case .forReading:
            accessMode = .readOnly
        case .forWriting, .forReadingAndWriting:
            accessMode = .readWrite
        @unknown default:
            accessMode = .readOnly
        }

        Task {
            do {
                let forkRefNum = try await client.openFork(
                    volumeID: volumeID,
                    directoryID: afpItem.parentDirectoryID,
                    path: afpItem.name,
                    resourceFork: false,
                    accessMode: accessMode
                )

                let forkID = nextForkID
                nextForkID += 1

                let handle = AFPForkHandle(
                    forkID: forkID,
                    forkRefNum: forkRefNum,
                    item: afpItem,
                    isResourceFork: false,
                    accessMode: accessMode
                )

                openForks[forkID] = handle

                reply(handle, nil)
            } catch {
                reply(nil, error)
            }
        }
    }

    func closeItem(_ item: FSItem, forkID: UInt64, replyHandler reply: @escaping (Error?) -> Void) {
        guard let handle = openForks.removeValue(forKey: forkID) else {
            reply(POSIXError(.EBADF))
            return
        }

        Task {
            do {
                try await client.closeFork(handle.forkRefNum)
                reply(nil)
            } catch {
                reply(error)
            }
        }
    }
}

// MARK: - FSVolumeReadWriteOperations

extension AFPVolume: FSVolumeReadWriteOperations {

    func readFromItem(
        _ item: FSItem,
        forkID: UInt64,
        offset: UInt64,
        length: Int,
        intoBuffer buffer: FSMutableFileDataBuffer,
        replyHandler reply: @escaping (Int, Error?) -> Void
    ) {
        guard let handle = openForks[forkID] else {
            reply(0, POSIXError(.EBADF))
            return
        }

        // Check for overflow (AFP 2.x uses 32-bit offsets)
        guard offset <= Int32.max, length <= Int32.max else {
            reply(0, POSIXError(.EOVERFLOW))
            return
        }

        Task {
            do {
                let data = try await client.read(
                    forkRefNum: handle.forkRefNum,
                    offset: Int32(offset),
                    length: Int32(length)
                )

                buffer.append(data)
                reply(data.count, nil)
            } catch let error as AFPError {
                if case .afpError(let code) = error,
                   AFPResultCode(rawValue: code) == .eofErr {
                    // EOF is not an error
                    reply(0, nil)
                } else {
                    reply(0, error)
                }
            } catch {
                reply(0, error)
            }
        }
    }

    func writeToItem(
        _ item: FSItem,
        forkID: UInt64,
        offset: UInt64,
        fromBuffer buffer: FSFileDataBuffer,
        replyHandler reply: @escaping (Int, Error?) -> Void
    ) {
        guard let handle = openForks[forkID] else {
            reply(0, POSIXError(.EBADF))
            return
        }

        guard handle.accessMode.contains(.write) else {
            reply(0, POSIXError(.EBADF))
            return
        }

        // Check for overflow
        guard offset <= Int32.max else {
            reply(0, POSIXError(.EOVERFLOW))
            return
        }

        let data = buffer.data ?? Data()

        Task {
            do {
                _ = try await client.write(
                    forkRefNum: handle.forkRefNum,
                    offset: Int32(offset),
                    data: data
                )
                reply(data.count, nil)
            } catch {
                reply(0, error)
            }
        }
    }
}

// MARK: - FSVolumeCreateOperations

extension AFPVolume: FSVolumeCreateOperations {

    func createItem(
        named name: FSFileName,
        type: FSItemType,
        inDirectory directory: FSItem,
        attributes: FSItemSetAttributesRequest?,
        replyHandler reply: @escaping (FSItem?, Error?) -> Void
    ) {
        guard let afpDir = directory as? AFPItem, afpDir.isDirectory else {
            reply(nil, POSIXError(.ENOTDIR))
            return
        }

        let nameString = name.string ?? "Untitled"

        Task {
            do {
                switch type {
                case .regular:
                    try await client.createFile(
                        volumeID: volumeID,
                        directoryID: afpDir.nodeID,
                        name: nameString
                    )

                case .directory:
                    _ = try await client.createDirectory(
                        volumeID: volumeID,
                        directoryID: afpDir.nodeID,
                        name: nameString
                    )

                default:
                    reply(nil, POSIXError(.EINVAL))
                    return
                }

                // Fetch the created item
                let info = try await client.getFileDirParams(
                    volumeID: volumeID,
                    directoryID: afpDir.nodeID,
                    path: nameString
                )

                let item = AFPItem(info: info, volumeID: volumeID)
                itemCache.cache(item)
                reply(item, nil)
            } catch {
                reply(nil, error)
            }
        }
    }
}

// MARK: - FSVolumeRemoveOperations

extension AFPVolume: FSVolumeRemoveOperations {

    func removeItem(
        _ item: FSItem,
        named name: FSFileName,
        fromDirectory directory: FSItem,
        replyHandler reply: @escaping (Error?) -> Void
    ) {
        guard let afpDir = directory as? AFPItem,
              let afpItem = item as? AFPItem else {
            reply(POSIXError(.EINVAL))
            return
        }

        let nameString = name.string ?? afpItem.name

        Task {
            do {
                try await client.delete(
                    volumeID: volumeID,
                    directoryID: afpDir.nodeID,
                    path: nameString
                )

                itemCache.remove(nodeID: afpItem.nodeID)
                reply(nil)
            } catch {
                reply(error)
            }
        }
    }
}

// MARK: - FSVolumeRenameOperations

extension AFPVolume: FSVolumeRenameOperations {

    func renameItem(
        _ item: FSItem,
        inDirectory sourceDirectory: FSItem,
        named sourceName: FSFileName,
        toNewName destinationName: FSFileName,
        inDirectory destinationDirectory: FSItem,
        overItem: FSItem?,
        replyHandler reply: @escaping (FSItem?, Error?) -> Void
    ) {
        guard let afpItem = item as? AFPItem,
              let srcDir = sourceDirectory as? AFPItem,
              let dstDir = destinationDirectory as? AFPItem else {
            reply(nil, POSIXError(.EINVAL))
            return
        }

        // AFP 2.x only supports rename within same directory
        guard srcDir.nodeID == dstDir.nodeID else {
            reply(nil, POSIXError(.EXDEV))
            return
        }

        let srcName = sourceName.string ?? afpItem.name
        let dstName = destinationName.string ?? ""

        Task {
            do {
                try await client.rename(
                    volumeID: volumeID,
                    directoryID: srcDir.nodeID,
                    oldPath: srcName,
                    newName: dstName
                )

                // Fetch updated info
                let info = try await client.getFileDirParams(
                    volumeID: volumeID,
                    directoryID: dstDir.nodeID,
                    path: dstName
                )

                let newItem = AFPItem(info: info, volumeID: volumeID)
                itemCache.remove(nodeID: afpItem.nodeID)
                itemCache.cache(newItem)
                reply(newItem, nil)
            } catch {
                reply(nil, error)
            }
        }
    }
}

// MARK: - FSVolumeGetSetAttributesOperations

extension AFPVolume: FSVolumeGetSetAttributesOperations {

    func getAttributes(
        of item: FSItem,
        requested requestedAttributes: FSItemGetAttributesRequest,
        replyHandler reply: @escaping (FSItemAttributes?, Error?) -> Void
    ) {
        guard let afpItem = item as? AFPItem else {
            reply(nil, POSIXError(.EINVAL))
            return
        }

        // Return cached attributes
        reply(afpItem.attributes, nil)
    }

    func setAttributes(
        of item: FSItem,
        attributes: FSItemSetAttributesRequest,
        replyHandler reply: @escaping (FSItem?, Error?) -> Void
    ) {
        // AFP 2.x has limited attribute setting support
        // For now, just return the unchanged item
        reply(item, nil)
    }
}

// MARK: - FSVolumeXattrOperations (for Resource Forks)

extension AFPVolume: FSVolumeXattrOperations {

    func listXattrs(
        of item: FSItem,
        replyHandler reply: @escaping ([String], Error?) -> Void
    ) {
        guard let afpItem = item as? AFPItem else {
            reply([], POSIXError(.EINVAL))
            return
        }

        var attrs: [String] = []

        // Check for resource fork
        if !afpItem.isDirectory && afpItem.resourceForkLength > 0 {
            attrs.append("com.apple.ResourceFork")
        }

        // Finder info is always available
        attrs.append("com.apple.FinderInfo")

        reply(attrs, nil)
    }

    func getXattr(
        named name: String,
        of item: FSItem,
        replyHandler reply: @escaping (Data?, Error?) -> Void
    ) {
        guard let afpItem = item as? AFPItem else {
            reply(nil, POSIXError(.EINVAL))
            return
        }

        switch name {
        case "com.apple.ResourceFork":
            // Read the entire resource fork
            Task {
                do {
                    let forkRef = try await client.openFork(
                        volumeID: volumeID,
                        directoryID: afpItem.parentDirectoryID,
                        path: afpItem.name,
                        resourceFork: true,
                        accessMode: .readOnly
                    )

                    defer {
                        Task { try? await client.closeFork(forkRef) }
                    }

                    let data = try await client.read(
                        forkRefNum: forkRef,
                        offset: 0,
                        length: Int32(afpItem.resourceForkLength)
                    )

                    reply(data, nil)
                } catch {
                    reply(nil, error)
                }
            }

        case "com.apple.FinderInfo":
            // Return Finder info from cached item
            let finderData = afpItem.finderInfo?.data ?? Data(count: 32)
            reply(finderData, nil)

        default:
            reply(nil, POSIXError(.ENOATTR))
        }
    }

    func setXattr(
        named name: String,
        of item: FSItem,
        value: Data,
        how: FSSetXattrPolicy,
        replyHandler reply: @escaping (Error?) -> Void
    ) {
        guard let afpItem = item as? AFPItem else {
            reply(POSIXError(.EINVAL))
            return
        }

        switch name {
        case "com.apple.ResourceFork":
            // Write to resource fork
            Task {
                do {
                    let forkRef = try await client.openFork(
                        volumeID: volumeID,
                        directoryID: afpItem.parentDirectoryID,
                        path: afpItem.name,
                        resourceFork: true,
                        accessMode: .readWrite
                    )

                    defer {
                        Task { try? await client.closeFork(forkRef) }
                    }

                    _ = try await client.write(
                        forkRefNum: forkRef,
                        offset: 0,
                        data: value
                    )

                    reply(nil)
                } catch {
                    reply(error)
                }
            }

        case "com.apple.FinderInfo":
            // Setting Finder info requires FPSetFileDirParms
            // Not implemented for simplicity
            reply(nil)

        default:
            reply(POSIXError(.ENOTSUP))
        }
    }

    func removeXattr(
        named name: String,
        of item: FSItem,
        replyHandler reply: @escaping (Error?) -> Void
    ) {
        // Resource forks can't be "removed" in AFP
        // Setting to empty data would be the equivalent
        reply(POSIXError(.ENOTSUP))
    }
}
