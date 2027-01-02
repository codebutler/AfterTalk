// BrowserSession+Transfers.swift
// AfterTalkGUI
//
// Safe local path resolution, streaming downloads/uploads, and recursive transfer helpers.

import Foundation
import AfterTalkClient
import CImGui
import SwiftImGui
import AFPProtocol
import ClassicMacArchives
import ClassicMacFormats
import Utilities

extension BrowserSession {
    // MARK: - Safe Local Path Resolution

    /// Destination for a server item inside `parentURL`. Characters a local name cannot hold are
    /// replaced ("/" is legal in a Mac name), and an existing item is never reused: the new one is
    /// numbered instead. For a folder that includes the companion its Finder info is stored in.
    nonisolated static func newDownloadURL(
        canonicalRootPath: String,
        parentURL: URL,
        remoteName: String,
        isDirectory: Bool = false
    ) throws -> URL {
        try DiskImageSession.resolveSafeExtractionURL(
            canonicalRootPath: canonicalRootPath,
            parentURL: parentURL,
            componentName: LocalNaming.uniqueName(
                for: DiskImageSession.safeLocalName(remoteName), in: parentURL, withMetadata: isDirectory
            )
        )
    }

    /// Put a finished download in place. A file at `destination` is replaced in one step, so a
    /// failure leaves it intact; a folder is never replaced.
    nonisolated static func installDownload(from tempURL: URL, to destination: URL) throws {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        if fm.fileExists(atPath: destination.path, isDirectory: &isDirectory), isDirectory.boolValue {
            throw BrowserTransferError.wouldReplaceFolder(destination.lastPathComponent)
        }
        #if os(WASI)
        if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
        try fm.moveItem(at: tempURL, to: destination)
        #else
        guard rename(tempURL.path, destination.path) == 0 else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: destination.path])
        }
        #endif
    }

    // MARK: - Streaming Transfers (Multi-file, Folders, Telemetry, Cancellation)

    func downloadItem(_ item: AFPFileInfo, to localURL: URL) {
        guard !item.isDirectory, !isTransferring else { return }
        let total = item.totalForkLength
        let client = self.client
        let volumeID = self.volumeID
        let dirID = directoryID(for: item)

        startTransfer("Downloading...", fileName: item.name, totalBytes: total) { onStatus in
            let onBytes: @Sendable (Int64) -> Void = { onStatus(item.name, $0, total) }
            try await Self.downloadSingleFile(
                client: client,
                volumeID: volumeID,
                directoryID: dirID,
                item: item,
                to: localURL,
                onBytes: onBytes
            )
            PlatformBridge.finalizeExportFile(at: localURL)
        }
    }

    /// Download one or more files and/or folders into a chosen local destination directory
    func downloadItems(_ targetItems: [AFPFileInfo], to destinationDirectoryURL: URL) {
        guard !targetItems.isEmpty, !refuseIfTransferring() else { return }
        let client = self.client
        let volumeID = self.volumeID
        let pairs: [(item: AFPFileInfo, parentDirID: UInt32)] = operationItems(targetItems).map {
            ($0, $0.parentDirectoryID)
        }

        startTransfer("Downloading...", fileName: targetItems.first?.name ?? "", totalBytes: 0) { onStatus in
            try FileManager.default.createDirectory(at: destinationDirectoryURL, withIntermediateDirectories: true)
            let canonicalRoot = destinationDirectoryURL.standardizedFileURL.resolvingSymlinksInPath().path

            var totalBytes: Int64 = 0
            var countVisited: Set<UInt32> = []
            var countLimit = AFPTreeLimit()
            for pair in pairs {
                if pair.item.isDirectory {
                    countVisited.insert(pair.item.nodeID)
                    let folderBytes = try await Self.measureDirectoryBytes(
                        client: client, volumeID: volumeID,
                        directoryID: pair.item.nodeID, depth: 0, visited: &countVisited, limit: &countLimit
                    )
                    totalBytes = ForkLengths.sum(totalBytes, folderBytes)
                } else {
                    totalBytes = ForkLengths.sum(totalBytes, pair.item.totalForkLength)
                }
            }

            let finalTotalBytes = totalBytes
            var doneBytes: Int64 = 0
            var dlVisited: Set<UInt32> = []
            // Counted again: the server may list something else now.
            var dlLimit = AFPTreeLimit()
            for pair in pairs {
                try Task.checkCancellation()
                let targetURL = try Self.newDownloadURL(
                    canonicalRootPath: canonicalRoot,
                    parentURL: destinationDirectoryURL,
                    remoteName: pair.item.name,
                    isDirectory: pair.item.isDirectory
                )
                if pair.item.isDirectory {
                    dlVisited.insert(pair.item.nodeID)
                    try await Self.downloadDirectoryRecursive(
                        client: client, volumeID: volumeID,
                        folder: pair.item,
                        canonicalRoot: canonicalRoot,
                        to: targetURL,
                        depth: 0,
                        visited: &dlVisited,
                        limit: &dlLimit,
                        totalBytes: finalTotalBytes,
                        doneBytes: &doneBytes,
                        onStatus: onStatus
                    )
                } else {
                    let baseDone = doneBytes
                    let itemName = pair.item.name
                    onStatus(itemName, doneBytes, finalTotalBytes)
                    try await Self.downloadSingleFile(
                        client: client, volumeID: volumeID,
                        directoryID: pair.parentDirID,
                        item: pair.item,
                        to: targetURL,
                        onBytes: { fileBytes in
                            onStatus(itemName, ForkLengths.sum(baseDone, fileBytes), finalTotalBytes)
                        }
                    )
                    doneBytes = ForkLengths.sum(doneBytes, pair.item.totalForkLength)
                    onStatus(itemName, doneBytes, finalTotalBytes)
                }
            }
            PlatformBridge.finalizeExportDirectory(at: destinationDirectoryURL)
        }
    }

    nonisolated static func downloadSingleFile(
        client: AFPClient,
        volumeID: UInt16,
        directoryID: UInt32,
        item: AFPFileInfo,
        to localURL: URL,
        onBytes: (@Sendable (Int64) -> Void)?
    ) async throws {
        guard item.dataForkLength >= 0, item.dataForkLength <= Int64(Int32.max) else {
            throw BrowserTransferError.fileTooLarge(item.dataForkLength)
        }
        guard item.resourceForkLength >= 0, item.resourceForkLength <= Int64(Int32.max) else {
            throw BrowserTransferError.fileTooLarge(item.resourceForkLength)
        }

        let folderURL = localURL.deletingLastPathComponent()
        let tempURL = folderURL.appendingPathComponent(".afttmp.\(UUID().uuidString)")
        let tempSidecarURL = DiskImageSession.appleDoubleURL(for: tempURL)
        _ = FileManager.default.createFile(atPath: tempURL.path, contents: nil)
        defer {
            try? FileManager.default.removeItem(at: tempURL)
            try? FileManager.default.removeItem(at: tempSidecarURL)
        }

        let fileHandle = try FileHandle(forWritingTo: tempURL)
        var dataBytes: Int64 = 0
        do {
            try await readFork(
                client: client, volumeID: volumeID, directoryID: directoryID, item: item, resourceFork: false
            ) { _, chunk in
                try fileHandle.write(contentsOf: chunk)
                dataBytes += Int64(chunk.count)
                onBytes?(dataBytes)
            }
            try fileHandle.close()
        } catch {
            try? fileHandle.close()
            throw error
        }

        let resourceFork = try await readCompleteFork(
            client: client, volumeID: volumeID, directoryID: directoryID, item: item, resourceFork: true,
            onBytes: { [dataBytes] done in onBytes?(dataBytes + done) }
        )

        do {
            try DiskImageSession.writeLocalMetadata(
                resourceFork: resourceFork, finderInfo: item.finderInfo?.data, to: tempURL
            )
        } catch {
            throw BrowserTransferError.metadataNotSaved(item.name)
        }
        tempURL.markAsDownloaded()
        try installDownload(from: tempURL, to: localURL)

        // Off macOS the metadata lives in an AppleDouble companion that has to follow the file. A
        // stale one left by a replaced file must not be attributed to the new file.
        #if !os(macOS)
        let sidecarURL = DiskImageSession.appleDoubleURL(for: localURL)
        if FileManager.default.fileExists(atPath: tempSidecarURL.path) {
            try installDownload(from: tempSidecarURL, to: sidecarURL)
        } else {
            try? FileManager.default.removeItem(at: sidecarURL)
        }
        #endif
        DiskImageSession.applyLocalDates(
            creationDate: item.creationDate, modificationDate: item.modificationDate, to: localURL
        )
    }

    /// Upload one or more local files and/or directories recursively into `currentDirectoryID`
    func uploadURLs(_ urls: [URL], autoDecodeArchives: Bool = false) {
        guard !urls.isEmpty, !refuseIfReadOnly(), !refuseIfTransferring() else { return }
        let client = self.client
        let volumeID = self.volumeID
        let rootDirID = self.currentDirectoryID
        let existingNames = Set(allItems.map { $0.name.lowercased() })

        let onLayerSummary: @Sendable (String) -> Void = { [weak self] chain in
            Task { @MainActor in
                self?.transferStatusLabel = "Uploading Unpacked Files..."
                self?.transferDetailText = chain.isEmpty ? "" : "Layers: \(chain)"
            }
        }

        let onUnpackFinished: @Sendable (UnpackSummaryNotice) -> Void = { [weak self] notice in
            Task { @MainActor in
                self?.unpackSummary = notice
            }
        }

        startTransfer("Uploading...", fileName: urls.first?.lastPathComponent ?? "", totalBytes: 0, refreshWhenCancelled: true) { [weak self] onStatus in
            let totalBytes = Self.measureLocalURLs(urls, enclosing: [])
            let longNames = await client.afpVersion >= .afp30
            var doneBytes: Int64 = 0
            var usedNames = existingNames
            for url in urls {
                try Task.checkCancellation()
                try await Self.uploadURLRecursive(
                    client: client, volumeID: volumeID,
                    directoryID: rootDirID, localURL: url, enclosing: [],
                    autoDecodeArchives: autoDecodeArchives, longNames: longNames,
                    usedLowercasedNames: &usedNames,
                    totalBytes: totalBytes, doneBytes: &doneBytes,
                    onStatus: onStatus,
                    onLayerSummary: onLayerSummary,
                    onUnpackFinished: onUnpackFinished
                )
            }
            Task { @MainActor [weak self] in
                self?.refresh()
            }
        }
    }

    func uploadFile(from localURL: URL, autoDecodeArchives: Bool = false) {
        uploadURLs([localURL], autoDecodeArchives: autoDecodeArchives)
    }

    /// Extract a file's byte count from `FileManager.attributesOfItem(atPath:)` across
    /// Darwin (`NSNumber`), Linux, and WASI (`UInt64` / `Int64` / `Int`).
    nonisolated private static func fileSizeAttribute(_ attrs: [FileAttributeKey: Any]) -> Int64? {
        if let n = attrs[.size] as? Int64 { return n }
        if let n = attrs[.size] as? UInt64 { return Int64(clamping: n) }
        if let n = attrs[.size] as? Int { return Int64(n) }
        if let n = attrs[.size] as? NSNumber { return n.int64Value }
        return nil
    }

    /// Attempt to recursively unpack a local Classic Mac archive (`.hqx`, `.bin`, `.macbin`,
    /// `.sit`, `.sea`, `.dsk`, `.img`, `.smi`, `.hfv`, or `.zip` carrying `__MACOSX` metadata
    /// or nested Classic Mac archives) on the host CPU before uploading to an AFP volume.
    nonisolated private static func tryUnpackLocalArchiveForUpload(_ url: URL) async -> ClassicMacUnpackResult? {
        let ext = url.pathExtension.lowercased()
        let classicExts: Set<String> = ["hqx", "bin", "macbin", "sit", "sea", "dsk", "img", "smi", "hfv", "zip"]
        guard classicExts.contains(ext) else { return nil }

        guard let (dataFork, resourceFork) = try? await PlatformBridge.readLocalFileForksAsync(
            at: url,
            maxBytes: 128 * 1024 * 1024
        ) else {
            return nil
        }

        // For plain .zip files during generic drag/upload, only auto-unpack when the archive
        // contains __MACOSX AppleDouble metadata OR wraps nested Classic Mac archive layers
        // (e.g., Macintosh Garden `.sit.zip` / `.img.zip`). Explicit "Unpack Local Archive Here..."
        // unpacks any valid .zip unconditionally.
        let isZip = (ext == "zip")
        let hasMacOSXZipMeta = isZip ? MacZipArchive.containsMacOSXMetadata(dataFork) : false

        guard let result = try? ClassicMacUnpacker.unpack(
            dataFork: dataFork,
            resourceFork: resourceFork,
            filename: url.lastPathComponent
        ), !result.nodes.isEmpty else {
            return nil
        }

        if isZip && !hasMacOSXZipMeta && result.layers.count <= 1 {
            return nil
        }
        return result
    }

    /// Lowercased names of everything in a folder on the server.
    nonisolated static func remoteNames(
        client: AFPClient, volumeID: UInt16, directoryID: UInt32
    ) async throws -> Set<String> {
        Set(try await client.enumerate(volumeID: volumeID, directoryID: directoryID).map { $0.name.lowercased() })
    }

    nonisolated static func uniqueRemoteName(
        base: String, usedLowercased: inout Set<String>, longNames: Bool = false
    ) -> String {
        RemoteNaming.unique(base: base, used: &usedLowercased, longNames: longNames)
    }

    /// Upload an in-memory `ClassicMacFile` (data fork, resource fork, FinderInfo, timestamps) directly to AFP.
    nonisolated static func uploadClassicMacFile(
        client: AFPClient,
        volumeID: UInt16,
        directoryID: UInt32,
        file: ClassicMacFile,
        remoteName: String,
        totalBytes: Int64,
        doneBytes: inout Int64,
        onStatus: @escaping @Sendable (String, Int64, Int64) -> Void
    ) async throws {
        guard file.dataFork.count <= Int(Int32.max), file.resourceFork.count <= Int(Int32.max) else {
            throw BrowserTransferError.fileTooLarge(Int64(max(file.dataFork.count, file.resourceFork.count)))
        }

        try await Self.createFile(client: client, volumeID: volumeID, directoryID: directoryID, name: remoteName)
        let chunkSize = max(1, await client.maximumWriteSize)

        do {
            for (isRes, forkData) in [(false, file.dataFork), (true, file.resourceFork)] where !forkData.isEmpty {
                let forkRef = try await client.openFork(
                    volumeID: volumeID,
                    directoryID: directoryID,
                    path: remoteName,
                    resourceFork: isRes,
                    accessMode: .write
                )
                do {
                    var offset = 0
                    while offset < forkData.count {
                        try Task.checkCancellation()
                        let end = min(offset + chunkSize, forkData.count)
                        let chunk = forkData.subdata(in: offset..<end)
                        _ = try await client.write(forkRefNum: forkRef, offset: Int32(offset), data: chunk)
                        offset = end
                        doneBytes += Int64(chunk.count)
                        onStatus(remoteName, doneBytes, totalBytes)
                    }
                    try await client.flushFork(forkRef)
                    try? await client.closeFork(forkRef)
                } catch {
                    try? await client.closeFork(forkRef)
                    throw error
                }
            }
        } catch {
            await removePartialFile(client: client, volumeID: volumeID, directoryID: directoryID, name: remoteName)
            throw error
        }

        try await client.setFileDirParams(
            volumeID: volumeID,
            directoryID: directoryID,
            path: remoteName,
            finderInfo: file.finderInfo.forNewItem,
            creationDate: file.creationDate,
            modificationDate: file.modificationDate
        )

        if file.isProtected {
            let lockBits: AFPFileInfo.FileAttributes = [.writeInhibit, .renameInhibit, .deleteInhibit]
            try await client.setAttributes(
                volumeID: volumeID,
                directoryID: directoryID,
                path: remoteName,
                isDirectory: false,
                attributes: lockBits,
                set: true
            )
        }
    }


    nonisolated static func readCompleteFork(
        client: AFPClient,
        volumeID: UInt16,
        directoryID: UInt32,
        item: AFPFileInfo,
        resourceFork: Bool,
        maxBytes: Int64 = Int64(Int32.max),
        onBytes: (@Sendable (Int64) -> Void)? = nil
    ) async throws -> Data {
        let forkLen = resourceFork ? item.resourceForkLength : item.dataForkLength
        var result = Data()
        result.reserveCapacity(ForkLengths.initialCapacity(for: forkLen))
        try await readFork(
            client: client, volumeID: volumeID, directoryID: directoryID, item: item, resourceFork: resourceFork,
            maxBytes: maxBytes
        ) { _, chunk in
            result.append(chunk)
            onBytes?(Int64(result.count))
        }
        return result
    }

    /// Read one fork from start to end, passing each chunk to `consume` with its offset.
    ///
    /// The length is taken from the open fork (`FPGetForkParms`, *Inside AppleTalk, 2nd Ed.*, Ch. 13),
    /// because the file may have changed since the folder was listed. Receiving fewer bytes than that
    /// is an error, never a short success.
    nonisolated static func readFork(
        client: AFPClient,
        volumeID: UInt16,
        directoryID: UInt32,
        item: AFPFileInfo,
        resourceFork: Bool,
        chunkSize: Int32 = 65536,
        maxBytes: Int64 = Int64(Int32.max),
        consume: (Int32, Data) async throws -> Void
    ) async throws {
        var listedLength = resourceFork ? item.resourceForkLength : item.dataForkLength
        if listedLength == 0 {
            // Another Mac may have been saving the file when the folder was listed.
            let current = try await client.getFileDirParams(volumeID: volumeID, directoryID: directoryID, path: item.name)
            listedLength = resourceFork ? current.resourceForkLength : current.dataForkLength
        }
        guard listedLength > 0 else { return }
        let forkRef = try await client.openFork(
            volumeID: volumeID,
            directoryID: directoryID,
            path: item.name,
            resourceFork: resourceFork,
            accessMode: .readOnly
        )
        do {
            // Fall back to the listed length for servers that do not answer FPGetForkParms.
            let length = (try? await client.getForkLength(forkRef, resourceFork: resourceFork)) ?? listedLength
            guard length >= 0, length <= Int64(Int32.max) else {
                throw BrowserTransferError.fileTooLarge(length)
            }
            guard length <= maxBytes else { throw BrowserTransferError.tooLargeToOpen(item.name) }
            let totalSize = Int32(length)
            var offset: Int32 = 0
            while offset < totalSize {
                try Task.checkCancellation()
                let chunk = try await client.read(
                    forkRefNum: forkRef, offset: offset, length: min(chunkSize, totalSize - offset)
                )
                guard !chunk.isEmpty else {
                    throw BrowserTransferError.incompleteTransfer(
                        name: item.name, expected: length, received: Int64(offset)
                    )
                }
                try await consume(offset, chunk)
                offset += Int32(chunk.count)
            }
            try? await client.closeFork(forkRef)
        } catch {
            try? await client.closeFork(forkRef)
            throw error
        }
    }

    /// Creates a file. The request runs to its end even when the transfer is cancelled, so that a
    /// file the server did create is always known and removed again.
    nonisolated static func createFile(
        client: AFPClient, volumeID: UInt16, directoryID: UInt32, name: String
    ) async throws {
        try await finishAfterCancel {
            try await client.createFile(volumeID: volumeID, directoryID: directoryID, name: name)
        } late: {
            try? await client.delete(volumeID: volumeID, directoryID: directoryID, path: name)
        }
    }

    /// Delete a file this app created but could not finish. Runs in its own task because the
    /// transfer's task is already cancelled when the user presses Stop.
    nonisolated static func removePartialFile(
        client: AFPClient, volumeID: UInt16, directoryID: UInt32, name: String
    ) async {
        try? await finishAfterCancel {
            func fileID() async throws -> UInt32 {
                try await client.getFileDirParams(volumeID: volumeID, directoryID: directoryID, path: name).nodeID
            }
            var busyFile: UInt32?
            for _ in 0..<10 {
                do {
                    // Someone else may have given the name to another file by now.
                    if let busyFile, try await fileID() != busyFile { return }
                    return try await client.delete(volumeID: volumeID, directoryID: directoryID, path: name)
                } catch AFPError.afpError(let code, _) where code == AFPResultCode.fileBusy.rawValue {
                    // The server opened the file only now, after the transfer had stopped waiting. It is closed next.
                    if busyFile == nil { busyFile = try await fileID() }
                    try await Task.sleep(for: .seconds(1))
                }
            }
        }
    }

    /// Bytes an upload of `urls` will send. Links are followed exactly as the upload follows them.
    /// - Parameter enclosing: resolved paths of the folders being measured, to stop at link loops.
    nonisolated private static func measureLocalURLs(_ urls: [URL], enclosing: Set<String>) -> Int64 {
        guard enclosing.count < maxRecursionDepth else { return 0 }
        var total: Int64 = 0
        let fm = FileManager.default
        for url in urls {
            let resolved = url.resolvingSymlinksInPath()
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: resolved.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                if !enclosing.contains(resolved.path), let children = try? fm.contentsOfDirectory(
                    at: resolved, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
                ) {
                    total += measureLocalURLs(children, enclosing: enclosing.union([resolved.path]))
                }
            } else {
                let size = (try? fm.attributesOfItem(atPath: resolved.path)).flatMap(Self.fileSizeAttribute) ?? 0
                let resSize = PlatformBridge.readXattr(resolved.path, name: "com.apple.ResourceFork")?.count ?? 0
                total += size + Int64(resSize)
            }
        }
        return total
    }

    nonisolated private static func uploadURLRecursive(
        client: AFPClient,
        volumeID: UInt16,
        directoryID: UInt32,
        localURL linkURL: URL,
        enclosing: Set<String>,
        autoDecodeArchives: Bool,
        longNames: Bool,
        usedLowercasedNames: inout Set<String>,
        totalBytes: Int64,
        doneBytes: inout Int64,
        onStatus: @escaping @Sendable (String, Int64, Int64) -> Void,
        onLayerSummary: (@Sendable (String) -> Void)? = nil,
        onUnpackFinished: (@Sendable (UnpackSummaryNotice) -> Void)? = nil
    ) async throws {
        guard enclosing.count < maxRecursionDepth else {
            throw BrowserTransferError.maxDepthExceeded
        }
        try Task.checkCancellation()

        // A link's own size and metadata are not the target's, so everything below uses the target
        // and only the name comes from the link.
        let name = linkURL.lastPathComponent
        let localURL = linkURL.resolvingSymlinksInPath()
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: localURL.path, isDirectory: &isDir) else { return }

        if isDir.boolValue {
            let resolvedURL = localURL
            guard !enclosing.contains(resolvedURL.path) else {
                throw BrowserTransferError.linkLoop(name)
            }
            let remoteDirName = Self.uniqueRemoteName(
                base: name, usedLowercased: &usedLowercasedNames, longNames: longNames
            )
            onStatus(remoteDirName, doneBytes, totalBytes)
            let remoteDirID = try await client.createDirectory(
                volumeID: volumeID,
                directoryID: directoryID,
                name: remoteDirName
            )
            let children = try FileManager.default.contentsOfDirectory(
                at: localURL, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
            )
            var childUsedNames: Set<String> = []
            for child in children {
                try await uploadURLRecursive(
                    client: client, volumeID: volumeID,
                    directoryID: remoteDirID, localURL: child, enclosing: enclosing.union([resolvedURL.path]),
                    autoDecodeArchives: autoDecodeArchives, longNames: longNames,
                    usedLowercasedNames: &childUsedNames,
                    totalBytes: totalBytes, doneBytes: &doneBytes,
                    onStatus: onStatus,
                    onLayerSummary: onLayerSummary,
                    onUnpackFinished: onUnpackFinished
                )
            }
            // Last, because each new item changes the folder's modification date.
            await copyLocalMetadata(
                of: localURL, isDirectory: true, to: remoteDirName,
                client: client, volumeID: volumeID, directoryID: directoryID
            )
            return
        }

        if autoDecodeArchives, let unpacked = await Self.tryUnpackLocalArchiveForUpload(localURL) {
            let chain = unpacked.layerChainSummary(separator: " -> ")
            onLayerSummary?(chain)
            let baseDone = doneBytes
            let effectiveTotal = max(totalBytes, baseDone + unpacked.totalBytes)
            let writeSummary = try await ClassicMacAFPUnpackUploader.upload(
                unpacked,
                client: client,
                volumeID: volumeID,
                directoryID: directoryID,
                existingLowercasedNames: usedLowercasedNames,
                wrapMultipleRoots: true,
                onProgress: { itemName, written, _ in
                    onStatus(itemName, baseDone + written, effectiveTotal)
                }
            )
            for rootName in writeSummary.rootNames {
                usedLowercasedNames.insert(rootName.lowercased())
            }
            doneBytes = baseDone + writeSummary.totalBytes
            onUnpackFinished?(UnpackSummaryNotice(
                sourceName: name,
                layerChain: chain,
                filesWritten: writeSummary.filesWritten,
                directoriesCreated: writeSummary.directoriesCreated,
                totalBytes: writeSummary.totalBytes,
                warnings: unpacked.warnings
            ))
            return
        }

        let remoteFileName = Self.uniqueRemoteName(
            base: name, usedLowercased: &usedLowercasedNames, longNames: longNames
        )

        let attrs = try FileManager.default.attributesOfItem(atPath: localURL.path)
        let fileSize64 = Self.fileSizeAttribute(attrs) ?? 0
        guard fileSize64 >= 0, fileSize64 <= Int64(Int32.max) else {
            throw BrowserTransferError.fileTooLarge(fileSize64)
        }

        let localPath = localURL.path
        let resData: Data? = {
            guard let data = PlatformBridge.readXattr(localPath, name: "com.apple.ResourceFork"),
                  data.count <= Int(Int32.max) else { return nil }
            return data
        }()

        let totalSize = Int32(fileSize64)
        let chunkSize = max(1, await client.maximumWriteSize)
        let fileHandle = try FileHandle(forReadingFrom: localURL)
        defer { try? fileHandle.close() }

        try await Self.createFile(client: client, volumeID: volumeID, directoryID: directoryID, name: remoteFileName)
        do {
            let forkRef = try await client.openFork(
                volumeID: volumeID, directoryID: directoryID, path: remoteFileName,
                resourceFork: false, accessMode: .write
            )
            do {
                var offset: Int32 = 0
                while offset < totalSize {
                    try Task.checkCancellation()
                    guard let chunk = try fileHandle.read(upToCount: min(chunkSize, Int(totalSize - offset))),
                          !chunk.isEmpty else {
                        throw BrowserTransferError.incompleteTransfer(
                            name: name, expected: fileSize64, received: Int64(offset)
                        )
                    }
                    _ = try await client.write(forkRefNum: forkRef, offset: offset, data: chunk)
                    offset += Int32(chunk.count)
                    doneBytes += Int64(chunk.count)
                    onStatus(remoteFileName, doneBytes, totalBytes)
                }
                try await client.flushFork(forkRef)
                try? await client.closeFork(forkRef)
            } catch {
                try? await client.closeFork(forkRef)
                throw error
            }

            if let resData = resData, !resData.isEmpty {
                let resForkRef = try await client.openFork(
                    volumeID: volumeID, directoryID: directoryID, path: remoteFileName,
                    resourceFork: true, accessMode: .write
                )
                do {
                    var resOffset: Int32 = 0
                    let resTotalSize = Int32(resData.count)
                    while resOffset < resTotalSize {
                        try Task.checkCancellation()
                        let end = min(Int(resOffset) + chunkSize, resData.count)
                        let chunk = resData.subdata(in: Int(resOffset)..<end)
                        _ = try await client.write(forkRefNum: resForkRef, offset: resOffset, data: chunk)
                        resOffset += Int32(chunk.count)
                        doneBytes += Int64(chunk.count)
                        onStatus(remoteFileName, doneBytes, totalBytes)
                    }
                    try await client.flushFork(resForkRef)
                    try? await client.closeFork(resForkRef)
                } catch {
                    try? await client.closeFork(resForkRef)
                    throw error
                }
            }
        } catch {
            await Self.removePartialFile(
                client: client, volumeID: volumeID, directoryID: directoryID, name: remoteFileName
            )
            throw error
        }

        await copyLocalMetadata(
            of: localURL, isDirectory: false, to: remoteFileName,
            client: client, volumeID: volumeID, directoryID: directoryID
        )
    }

    /// Gives an uploaded item the Finder info and dates of the local one. The contents are safely on
    /// the server by then, so a server that refuses these does not fail the upload.
    nonisolated private static func copyLocalMetadata(
        of localURL: URL, isDirectory: Bool, to name: String,
        client: AFPClient, volumeID: UInt16, directoryID: UInt32
    ) async {
        let finderInfo = PlatformBridge.readXattr(localURL.path, name: ClassicMacMetadata.finderInfo)
            .flatMap { $0.count == 32 ? FinderInfo(data: $0, isDirectory: isDirectory) : nil }
        let attributes = try? FileManager.default.attributesOfItem(atPath: localURL.path)
        let modified = attributes?[.modificationDate] as? Date
        let created = localCreationDate(attributes?[.creationDate] as? Date, modified: modified)
        guard finderInfo != nil || modified != nil || created != nil else { return }
        try? await client.setFileDirParams(
            volumeID: volumeID, directoryID: directoryID, path: name, finderInfo: finderInfo,
            creationDate: created, modificationDate: modified
        )
    }

    /// The creation date to give the copy of a local item.
    nonisolated static func localCreationDate(_ created: Date?, modified: Date?) -> Date? {
        #if canImport(Darwin)
        return created ?? modified
        #else
        // Linux cannot set a creation date: it is when this copy of the file was made, which for an
        // unpacked or downloaded file is long after the last change.
        return [created, modified].compactMap { $0 }.min()
        #endif
    }

    nonisolated static let maxRecursionDepth = 64

    nonisolated private static func measureDirectoryBytes(
        client: AFPClient,
        volumeID: UInt16,
        directoryID: UInt32,
        depth: Int,
        visited: inout Set<UInt32>,
        limit: inout AFPTreeLimit
    ) async throws -> Int64 {
        guard depth < maxRecursionDepth else {
            throw BrowserTransferError.maxDepthExceeded
        }
        try Task.checkCancellation()
        let contents = try await client.enumerate(volumeID: volumeID, directoryID: directoryID)
        try limit.count(items: contents.count)
        var total: Int64 = 0
        for item in contents {
            if item.isDirectory {
                guard visited.insert(item.nodeID).inserted else { continue }
                let folderBytes = try await measureDirectoryBytes(
                    client: client, volumeID: volumeID,
                    directoryID: item.nodeID, depth: depth + 1, visited: &visited, limit: &limit
                )
                total = ForkLengths.sum(total, folderBytes)
            } else {
                total = ForkLengths.sum(total, item.totalForkLength)
            }
        }
        return total
    }

    /// Downloads a folder with everything in it. Nothing may exist at `localURL` yet, but its parent must.
    nonisolated static func downloadFolder(
        client: AFPClient, volumeID: UInt16, folder: AFPFileInfo, to localURL: URL
    ) async throws {
        var visited: Set<UInt32> = [folder.nodeID]
        var limit = AFPTreeLimit()
        var doneBytes: Int64 = 0
        try await downloadDirectoryRecursive(
            client: client, volumeID: volumeID, folder: folder,
            canonicalRoot: localURL.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath().path,
            to: localURL, depth: 0, visited: &visited, limit: &limit, totalBytes: 0, doneBytes: &doneBytes,
            onStatus: { _, _, _ in }
        )
    }

    nonisolated private static func downloadDirectoryRecursive(
        client: AFPClient,
        volumeID: UInt16,
        folder: AFPFileInfo,
        canonicalRoot: String,
        to localURL: URL,
        depth: Int,
        visited: inout Set<UInt32>,
        limit: inout AFPTreeLimit,
        totalBytes: Int64,
        doneBytes: inout Int64,
        onStatus: @escaping @Sendable (String, Int64, Int64) -> Void
    ) async throws {
        guard depth < maxRecursionDepth else {
            throw BrowserTransferError.maxDepthExceeded
        }
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: localURL, withIntermediateDirectories: true)

        let directoryID = folder.nodeID
        let contents = try await client.enumerate(volumeID: volumeID, directoryID: directoryID)
        try limit.count(items: contents.count)
        for item in contents {
            try Task.checkCancellation()
            let itemURL = try newDownloadURL(
                canonicalRootPath: canonicalRoot,
                parentURL: localURL,
                remoteName: item.name,
                isDirectory: item.isDirectory
            )
            if item.isDirectory {
                guard visited.insert(item.nodeID).inserted else { continue }
                try await downloadDirectoryRecursive(
                    client: client, volumeID: volumeID,
                    folder: item, canonicalRoot: canonicalRoot,
                    to: itemURL, depth: depth + 1, visited: &visited, limit: &limit,
                    totalBytes: totalBytes, doneBytes: &doneBytes,
                    onStatus: onStatus
                )
            } else {
                let baseDone = doneBytes
                let itemName = item.name
                onStatus(itemName, doneBytes, totalBytes)
                try await downloadSingleFile(
                    client: client, volumeID: volumeID,
                    directoryID: directoryID, item: item,
                    to: itemURL,
                    onBytes: { fileBytes in
                        onStatus(itemName, ForkLengths.sum(baseDone, fileBytes), totalBytes)
                    }
                )
                doneBytes = ForkLengths.sum(doneBytes, item.totalForkLength)
                onStatus(itemName, doneBytes, totalBytes)
            }
        }
        // Last, because each new item changes the folder's modification date.
        do {
            try DiskImageSession.writeLocalMetadata(
                resourceFork: Data(), finderInfo: folder.finderInfo?.data, to: localURL
            )
        } catch {
            throw BrowserTransferError.metadataNotSaved(folder.name)
        }
        DiskImageSession.applyLocalDates(
            creationDate: folder.creationDate, modificationDate: folder.modificationDate, to: localURL
        )
    }

}
