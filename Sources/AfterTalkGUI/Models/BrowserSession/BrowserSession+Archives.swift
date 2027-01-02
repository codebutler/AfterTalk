// BrowserSession+Archives.swift
// AfterTalkGUI
//
// Classic Mac archive decoding (MacBinary/BinHex/StuffIt), export, and HFS disk image actions.

import Foundation
import AfterTalkClient
import CImGui
import SwiftImGui
import AFPProtocol
import ClassicMacArchives
import ClassicMacFormats
import Utilities

extension BrowserSession {
    // MARK: - Classic Mac Archive & Disk Image Actions

    /// Decode a remote `.bin` (MacBinary) or `.hqx` (BinHex 4.0) file.
    /// If the volume is writable and `toLocalDirectory` is nil, writes the decoded file directly
    /// onto the AFP server (preserving data fork, resource fork, and FinderInfo).
    func decodeArchiveItem(_ item: AFPFileInfo, toLocalDirectory: URL? = nil) {
        guard !item.isDirectory, !isTransferring else { return }
        let maxBytes = 64 * 1024 * 1024
        guard item.dataForkLength > 0, item.dataForkLength <= Int64(maxBytes) else {
            onError?("Archive file is empty or exceeds the 64 MB in-memory decode limit.")
            return
        }

        let client = self.client
        let volumeID = self.volumeID
        // Unpacked next to the archive, which can be inside an expanded List View folder.
        let folderID = directoryID(for: item)
        let writeToServer = !isReadOnly && toLocalDirectory == nil

        startTransfer("Unpacking Archive...", fileName: item.name, totalBytes: item.dataForkLength, refreshWhenCancelled: writeToServer) { [weak self] onStatus in
            let rawData = try await Self.readCompleteFork(
                client: client, volumeID: volumeID, directoryID: folderID,
                item: item, resourceFork: false, onBytes: { done in
                    onStatus(item.name, done, item.dataForkLength)
                }
            )
            try Task.checkCancellation()

            let decoded: ClassicMacFile
            if BinHex4.isBinHex(rawData) || item.name.lowercased().hasSuffix(".hqx") {
                decoded = try BinHex4.decode(rawData)
            } else {
                decoded = try MacBinary.decode(rawData)
            }

            if writeToServer {
                var used = try await Self.remoteNames(client: client, volumeID: volumeID, directoryID: folderID)
                let destName = Self.uniqueRemoteName(base: decoded.filename, usedLowercased: &used)
                let totalOut = Int64(decoded.dataFork.count + decoded.resourceFork.count)
                var doneOut: Int64 = 0
                try await ClassicMacAFPUnpackUploader.uploadFile(
                    decoded, remoteName: destName, client: client, volumeID: volumeID, directoryID: folderID,
                    totalBytes: totalOut, doneBytes: &doneOut, onProgress: onStatus
                )
                Task { @MainActor [weak self] in self?.refresh() }
            } else if let localDir = toLocalDirectory {
                try FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: true)
                let canonicalRoot = localDir.standardizedFileURL.resolvingSymlinksInPath().path
                let safeName = LocalNaming.uniqueName(
                    for: DiskImageSession.safeLocalName(decoded.filename), in: localDir
                )
                let outURL = try DiskImageSession.resolveSafeExtractionURL(
                    canonicalRootPath: canonicalRoot,
                    parentURL: localDir,
                    componentName: safeName,
                    isDirectory: false
                )
                try DiskImageSession.writeClassicMacFileLocally(decoded, to: outURL)
                outURL.markAsDownloaded()
                PlatformBridge.finalizeExportDirectory(at: localDir)
            }
        }
    }

    /// Export any AFP file (data fork + resource fork + FinderInfo + dates) cleanly as MacBinary III (`.bin`).
    func exportAsMacBinary(_ item: AFPFileInfo, to localURL: URL) {
        guard !item.isDirectory, !isTransferring else { return }
        let total = item.totalForkLength

        let client = self.client
        let volumeID = self.volumeID
        let dirID = directoryID(for: item)

        startTransfer("Exporting MacBinary...", fileName: item.name, totalBytes: total) { onStatus in
            let onBytes: @Sendable (Int64) -> Void = { onStatus(item.name, $0, total) }
            let dataFork = try await Self.readCompleteFork(
                client: client, volumeID: volumeID, directoryID: dirID,
                item: item, resourceFork: false, onBytes: onBytes
            )
            let baseDone = Int64(dataFork.count)
            let rsrcFork = try await Self.readCompleteFork(
                client: client, volumeID: volumeID, directoryID: dirID,
                item: item, resourceFork: true, onBytes: { done in onBytes(baseDone + done) }
            )

            let fi = item.finderInfo ?? FinderInfo(isDirectory: false)
            let macFile = ClassicMacFile(
                filename: item.name,
                fileType: fi.fileType,
                creator: fi.creator,
                finderFlags: fi.finderFlags,
                location: fi.location,
                folderID: fi.reservedFolder,
                isProtected: item.attributes.contains(.writeInhibit),
                scriptCode: fi.scriptCode,
                extendedFlags: fi.extendedFlags,
                creationDate: item.creationDate,
                modificationDate: item.modificationDate,
                dataFork: dataFork,
                resourceFork: rsrcFork
            )
            let encoded = MacBinary.encode(macFile, version: .v3)
            try PlatformBridge.writeExportFile(data: encoded, to: localURL)
        }
    }

    /// Export one or more AFP files and/or folders into a lossless macOS `.zip` (`__MACOSX` AppleDouble v2)
    /// archive preserving data forks, resource forks, 32-byte FinderInfo, and timestamps.
    ///
    /// Works identically on macOS, Linux, and WASI `/demo/` (triggering a browser `.zip` download
    /// via `PlatformBridge.writeExportFile`) so macOS Finder unzips exported Classic Mac apps and
    /// documents directly with full resource forks and Type/Creator metadata intact.
    func exportAsMacZip(_ targetItems: [AFPFileInfo], to localURL: URL) {
        guard !targetItems.isEmpty, !isTransferring else { return }

        let client = self.client
        let volumeID = self.volumeID
        let pairs: [(item: AFPFileInfo, parentDirID: UInt32)] = operationItems(targetItems).map {
            ($0, $0.parentDirectoryID)
        }

        startTransfer("Exporting Mac .zip...", fileName: targetItems.first?.name ?? "", totalBytes: 0) { onStatus in
            var measureLimit = AFPTreeLimit()
            func measureItem(_ item: AFPFileInfo, depth: Int, visited: inout Set<UInt32>) async throws -> Int64 {
                guard depth < Self.maxRecursionDepth else {
                    throw BrowserTransferError.maxDepthExceeded
                }
                try Task.checkCancellation()
                if item.isDirectory {
                    guard visited.insert(item.nodeID).inserted else { return 0 }
                    let children = try await client.enumerate(volumeID: volumeID, directoryID: item.nodeID)
                    try measureLimit.count(items: children.count)
                    var sum: Int64 = 0
                    for child in children {
                        let childBytes = try await measureItem(child, depth: depth + 1, visited: &visited)
                        sum = ForkLengths.sum(sum, childBytes)
                    }
                    return sum
                }
                return item.totalForkLength
            }

            // The archive's directory, with all paths, stays in memory until the end.
            var collectLimit = AFPTreeLimit()
            func collectEntries(
                item: AFPFileInfo,
                parentDirID: UInt32,
                prefix: [String],
                depth: Int,
                visited: inout Set<UInt32>,
                takenPaths: inout Set<String>,
                append: (MacZipEntry) throws -> Void,
                totalBytes: Int64,
                doneBytes: inout Int64
            ) async throws {
                guard depth < Self.maxRecursionDepth else {
                    throw BrowserTransferError.maxDepthExceeded
                }
                try Task.checkCancellation()
                if item.isDirectory, !visited.insert(item.nodeID).inserted { return }
                let components = LocalNaming.uniquePath(
                    for: DiskImageSession.safeLocalName(item.name), in: prefix, taken: &takenPaths
                )
                try collectLimit.count(path: components.joined(separator: "/"))

                if item.isDirectory {
                    try append(MacZipEntry(
                        pathComponents: components,
                        isDirectory: true,
                        finderInfo: item.finderInfo,
                        creationDate: item.creationDate,
                        modificationDate: item.modificationDate
                    ))
                    let children = try await client.enumerate(volumeID: volumeID, directoryID: item.nodeID)
                    try collectLimit.count(items: children.count)
                    for child in children {
                        try await collectEntries(
                            item: child,
                            parentDirID: item.nodeID,
                            prefix: components,
                            depth: depth + 1,
                            visited: &visited,
                            takenPaths: &takenPaths,
                            append: append,
                            totalBytes: totalBytes,
                            doneBytes: &doneBytes
                        )
                    }
                } else {
                    let baseDone = doneBytes
                    let itemName = item.name
                    onStatus(itemName, doneBytes, totalBytes)
                    let dataFork = try await Self.readCompleteFork(
                        client: client, volumeID: volumeID, directoryID: parentDirID,
                        item: item, resourceFork: false,
                        onBytes: { bytes in onStatus(itemName, baseDone + bytes, totalBytes) }
                    )
                    let afterDataDone = baseDone + Int64(dataFork.count)
                    let rsrcFork = try await Self.readCompleteFork(
                        client: client, volumeID: volumeID, directoryID: parentDirID,
                        item: item, resourceFork: true,
                        onBytes: { bytes in onStatus(itemName, afterDataDone + bytes, totalBytes) }
                    )
                    doneBytes = afterDataDone + Int64(rsrcFork.count)
                    onStatus(itemName, doneBytes, totalBytes)

                    try append(MacZipEntry(
                        pathComponents: components,
                        isDirectory: false,
                        dataFork: dataFork,
                        resourceFork: rsrcFork,
                        finderInfo: item.finderInfo,
                        creationDate: item.creationDate,
                        modificationDate: item.modificationDate
                    ))
                }
            }

            var totalBytes: Int64 = 0
            var measureVisited: Set<UInt32> = []
            for pair in pairs {
                let itemBytes = try await measureItem(pair.item, depth: 0, visited: &measureVisited)
                totalBytes = ForkLengths.sum(totalBytes, itemBytes)
            }

            // One entry at a time goes to disk, so an export is not limited by memory. The browser
            // hands its download over as one piece and has to collect it first.
            #if os(WASI)
            var archive = Data()
            var writer = MacZipWriter { archive.append($0) }
            #else
            let writer = try MacZipFileWriter(destination: localURL)
            #endif
            var collectVisited: Set<UInt32> = []
            var takenPaths: Set<String> = []
            var doneBytes: Int64 = 0
            for pair in pairs {
                try await collectEntries(
                    item: pair.item,
                    parentDirID: pair.parentDirID,
                    prefix: [],
                    depth: 0,
                    visited: &collectVisited,
                    takenPaths: &takenPaths,
                    append: { try writer.append($0) },
                    totalBytes: max(1, totalBytes),
                    doneBytes: &doneBytes
                )
            }

            try Task.checkCancellation()
            try writer.finish()
            #if os(WASI)
            try PlatformBridge.writeExportFile(data: archive, to: localURL)
            #endif
        }
    }

    /// Download remote `.dsk`/`.img`/`.smi` disk images and open each in a read-only Platinum Disk Image browser window.
    func openDiskImages(_ items: [AFPFileInfo], appState: AppState) {
        guard !refuseIfTransferring() else { return }
        let maxBytes: Int64 = 128 * 1024 * 1024
        let images = items.filter {
            $0.dataForkLength > 0 && $0.dataForkLength <= maxBytes && $0.resourceForkLength <= maxBytes
        }
        if images.count < items.count {
            onError?("Disk image is empty or exceeds the 128 MB in-memory browsing limit.")
        }
        guard !images.isEmpty else { return }

        let client = self.client
        let volumeID = self.volumeID
        let directoryIDs = images.map { directoryID(for: $0) }
        let srcLocation = serverName.isEmpty ? hfsPath : "\(serverName) — \(hfsPath)"
        let total = images.reduce(Int64(0)) { $0 + $1.dataForkLength }

        startTransfer("Opening Disk Image...", fileName: images[0].name, totalBytes: total) { onStatus in
            var done: Int64 = 0
            for (item, dirID) in zip(images, directoryIDs) {
                let before = done
                let dataFork = try await Self.readCompleteFork(
                    client: client, volumeID: volumeID, directoryID: dirID,
                    item: item, resourceFork: false, maxBytes: maxBytes,
                    onBytes: { onStatus(item.name, before + $0, total) }
                )
                // The chunk map of a Disk Copy 6 (NDIF) image is in the resource fork
                // (docs/reverse-engineering/08-archives-media.md, section 3.2).
                let resourceFork = try await Self.readCompleteFork(
                    client: client, volumeID: volumeID, directoryID: dirID,
                    item: item, resourceFork: true, maxBytes: maxBytes, onBytes: { _ in }
                )
                try Task.checkCancellation()
                let volume = try HFSVolume.parse(dataFork: dataFork, resourceFork: resourceFork)
                Task { @MainActor in
                    appState.openDiskImage(
                        volume: volume, sourceName: item.name, sourceLocation: srcLocation, isFromServer: true
                    )
                }
                done += item.dataForkLength
            }
        }
    }

    /// Copy items from an open read-only HFS Disk Image directly into this writable AFP folder.
    func uploadHFSItems(_ hfsItems: [HFSCatalogItem], from volume: HFSVolume) {
        guard !hfsItems.isEmpty, !refuseIfReadOnly(), !refuseIfTransferring() else { return }

        let client = self.client
        let volumeID = self.volumeID
        let rootDirID = self.currentDirectoryID
        let existingNames = Set(allItems.map { $0.name.lowercased() })

        startTransfer("Copying from Disk Image...", fileName: hfsItems.first?.name ?? "", totalBytes: 0, refreshWhenCancelled: true) { [weak self] onStatus in
            // The upload goes through the same items, so this also ends one that would be far too large.
            var allowance = volume.extractionAllowance
            func measureHFS(_ list: [HFSCatalogItem], depth: Int) throws -> Int64 {
                guard depth < 64 else { throw BrowserTransferError.maxDepthExceeded }
                var sum: Int64 = 0
                for it in list {
                    try allowance.charge(it)
                    if it.isDirectory {
                        sum = ForkLengths.sum(
                            sum, try measureHFS(volume.contents(ofDirectoryID: it.nodeID), depth: depth + 1)
                        )
                    } else {
                        sum = ForkLengths.sum(sum, ForkLengths.sum(it.dataForkLength, it.resourceForkLength))
                    }
                }
                return sum
            }

            func uploadHFSRecursive(
                _ item: HFSCatalogItem,
                into dirID: UInt32,
                used: inout Set<String>,
                total: Int64,
                done: inout Int64,
                depth: Int
            ) async throws {
                guard depth < 64 else { throw BrowserTransferError.maxDepthExceeded }
                try Task.checkCancellation()
                let remoteName = Self.uniqueRemoteName(base: item.name, usedLowercased: &used)
                if item.isDirectory {
                    let newDirID = try await client.createDirectory(
                        volumeID: volumeID, directoryID: dirID, name: remoteName
                    )
                    var childUsed: Set<String> = []
                    for child in volume.contents(ofDirectoryID: item.nodeID) {
                        try await uploadHFSRecursive(
                            child, into: newDirID, used: &childUsed,
                            total: total, done: &done, depth: depth + 1
                        )
                    }
                    // Restore folder FinderInfo and timestamps AFTER writing children so child creation
                    // does not overwrite the folder's modification date.
                    try await client.setFileDirParams(
                        volumeID: volumeID,
                        directoryID: dirID,
                        path: remoteName,
                        finderInfo: item.finderInfo.forNewItem,
                        creationDate: item.creationDate,
                        modificationDate: item.modificationDate
                    )
                } else {
                    let macFile = try volume.extractFile(item)
                    try await ClassicMacAFPUnpackUploader.uploadFile(
                        macFile, remoteName: remoteName, client: client, volumeID: volumeID, directoryID: dirID,
                        totalBytes: max(1, total), doneBytes: &done, onProgress: onStatus
                    )
                }
            }

            let total = try measureHFS(hfsItems, depth: 0)
            var done: Int64 = 0
            var used = existingNames
            for hfsItem in hfsItems {
                try await uploadHFSRecursive(
                    hfsItem, into: rootDirID, used: &used, total: total, done: &done, depth: 0
                )
            }
            Task { @MainActor [weak self] in self?.refresh() }
        }
    }

    // MARK: - Recursive Multi-Layer Unpack (Local Upload-and-Unpack & Remote)

    /// Unpack a local Classic Mac archive (`.hqx`, `.bin`, `.sit`, `.dsk`, `.img`, `.smi`, `.zip`)
    /// through all nested layers on the host CPU and upload the extracted files/folders directly
    /// onto this writable AFP volume (preserving data forks, resource forks, 32-byte FinderInfo,
    /// lock bits, and creation/modification timestamps).
    func unpackLocalArchive(at localURL: URL) {
        guard !isReadOnly, !isTransferring else { return }

        let client = self.client
        let volumeID = self.volumeID
        let targetDirID = self.currentDirectoryID
        let existingNames = Set(allItems.map { $0.name.lowercased() })
        let sourceName = localURL.lastPathComponent

        startTransfer("Unpacking Archive...", fileName: localURL.lastPathComponent, totalBytes: 0, refreshWhenCancelled: true) { [weak self] onStatus in
            let maxLocalBytes: Int64 = 128 * 1024 * 1024
            let (dataFork, resourceFork) = try await PlatformBridge.readLocalFileForksAsync(
                at: localURL,
                maxBytes: maxLocalBytes
            )
            try Task.checkCancellation()

            let unpacked = try ClassicMacUnpacker.unpack(
                dataFork: dataFork,
                resourceFork: resourceFork,
                filename: sourceName
            )
            try Task.checkCancellation()

            let asciiChain = unpacked.layerChainSummary(separator: " -> ")
            Task { @MainActor [weak self] in
                self?.transferStatusLabel = "Uploading Unpacked Files..."
                self?.transferDetailText = asciiChain.isEmpty ? "" : "Layers: \(asciiChain)"
                self?.transferBytesTotal = unpacked.totalBytes
            }

            let writeSummary = try await ClassicMacAFPUnpackUploader.upload(
                unpacked,
                client: client,
                volumeID: volumeID,
                directoryID: targetDirID,
                existingLowercasedNames: existingNames,
                wrapMultipleRoots: true,
                onProgress: onStatus
            )

            let notice = UnpackSummaryNotice(
                sourceName: sourceName,
                layerChain: asciiChain,
                filesWritten: writeSummary.filesWritten,
                directoriesCreated: writeSummary.directoriesCreated,
                totalBytes: writeSummary.totalBytes,
                warnings: unpacked.warnings
            )
            Task { @MainActor [weak self] in
                self?.unpackSummary = notice
                self?.refresh()
            }
        }
    }

    /// Unpacks an archive or disk image on the server, next to itself or into `toLocalDirectory`.
    ///
    /// - Parameter allLayers: Whether archives inside it are unpacked too. Otherwise only the StuffIt or ZIP archive is,
    ///   together with a BinHex or MacBinary file around it, and a summary appears only when something was left out.
    func unpackRemoteItem(_ item: AFPFileInfo, allLayers: Bool, toLocalDirectory: URL? = nil) {
        guard !item.isDirectory, !isTransferring else { return }
        let maxBytes: Int64 = 128 * 1024 * 1024
        let combinedRemoteLen = item.totalForkLength
        guard combinedRemoteLen > 0, combinedRemoteLen <= maxBytes else {
            onError?("Archive is empty or exceeds the 128 MB in-memory unpack limit.")
            return
        }

        let client = self.client
        let volumeID = self.volumeID
        // Unpacked next to the archive, which can be inside an expanded List View folder.
        let folderID = directoryID(for: item)
        let writeToServer = !isReadOnly && toLocalDirectory == nil

        startTransfer("Downloading Archive...", fileName: item.name, totalBytes: combinedRemoteLen, refreshWhenCancelled: writeToServer) { [weak self] onStatus in
            let dataFork = try await Self.readCompleteFork(
                client: client, volumeID: volumeID, directoryID: folderID,
                item: item, resourceFork: false, onBytes: { done in
                    onStatus(item.name, done, combinedRemoteLen)
                }
            )
            try Task.checkCancellation()

            let rsrcFork: Data
            if item.resourceForkLength > 0 {
                let dataCount = Int64(dataFork.count)
                rsrcFork = try await Self.readCompleteFork(
                    client: client, volumeID: volumeID, directoryID: folderID,
                    item: item, resourceFork: true, onBytes: { done in
                        onStatus(item.name, dataCount + done, combinedRemoteLen)
                    }
                )
            } else {
                rsrcFork = Data()
            }
            try Task.checkCancellation()

            Task { @MainActor [weak self] in
                self?.transferStatusLabel = allLayers ? "Unpacking Layers..." : "Unpacking Archive..."
            }

            let unpacked = allLayers
                ? try ClassicMacUnpacker.unpack(
                    dataFork: dataFork, resourceFork: rsrcFork.isEmpty ? nil : rsrcFork, filename: item.name
                )
                : try ClassicMacUnpacker.unpack(
                    dataFork: Self.withoutTransportEncoding(dataFork), filename: item.name, options: .outerArchiveOnly
                )
            let showsSummary = allLayers || unpacked.skippedEntryCount > 0
            try Task.checkCancellation()

            let asciiChain = unpacked.layerChainSummary(separator: " -> ")

            if writeToServer {
                Task { @MainActor [weak self] in
                    self?.transferStatusLabel = "Uploading Unpacked Files..."
                    self?.transferDetailText = asciiChain.isEmpty ? "" : "Layers: \(asciiChain)"
                    self?.transferBytesDone = 0
                    self?.transferBytesTotal = unpacked.totalBytes
                    self?.transferProgress = 0
                }

                let writeSummary = try await ClassicMacAFPUnpackUploader.upload(
                    unpacked,
                    client: client,
                    volumeID: volumeID,
                    directoryID: folderID,
                    existingLowercasedNames: try await Self.remoteNames(
                        client: client, volumeID: volumeID, directoryID: folderID
                    ),
                    wrapMultipleRoots: true,
                    onProgress: onStatus
                )

                let notice = UnpackSummaryNotice(
                    sourceName: item.name,
                    layerChain: asciiChain,
                    filesWritten: writeSummary.filesWritten,
                    directoriesCreated: writeSummary.directoriesCreated,
                    totalBytes: writeSummary.totalBytes,
                    warnings: unpacked.warnings
                )
                Task { @MainActor [weak self] in
                    if showsSummary { self?.unpackSummary = notice }
                    self?.refresh()
                }
            } else if let localParent = toLocalDirectory {
                Task { @MainActor [weak self] in
                    self?.transferStatusLabel = "Writing Unpacked Files..."
                    self?.transferDetailText = asciiChain.isEmpty ? "" : "Layers: \(asciiChain)"
                    self?.transferBytesDone = 0
                    self?.transferBytesTotal = unpacked.totalBytes
                    self?.transferProgress = 0
                }

                let (filesWritten, dirsCreated, bytesWritten) = try Self.writeUnpackedResultLocally(
                    unpacked,
                    to: localParent,
                    onStatus: onStatus
                )
                PlatformBridge.finalizeExportDirectory(at: localParent)

                let notice = UnpackSummaryNotice(
                    sourceName: item.name,
                    layerChain: asciiChain,
                    filesWritten: filesWritten,
                    directoriesCreated: dirsCreated,
                    totalBytes: bytesWritten,
                    warnings: unpacked.warnings
                )
                Task { @MainActor [weak self] in
                    if showsSummary { self?.unpackSummary = notice }
                }
            }
        }
    }

    /// The contents of a BinHex or MacBinary file, in which an archive often comes (`.sit.hqx`, `.sit.bin`), or `data`
    /// itself when it is neither.
    nonisolated private static func withoutTransportEncoding(_ data: Data) -> Data {
        if BinHex4.isBinHex(data), let decoded = try? BinHex4.decode(data) { return decoded.dataFork }
        if MacBinary.detectVersion(data) != nil, let decoded = try? MacBinary.decode(data) { return decoded.dataFork }
        return data
    }

    /// Write a ``ClassicMacUnpackResult`` tree into a local directory using `DiskImageSession`'s
    /// cross-platform (macOS/Linux/WASI) safe path resolver and fork/FinderInfo writers.
    nonisolated static func writeUnpackedResultLocally(
        _ result: ClassicMacUnpackResult,
        to localParent: URL,
        onStatus: @escaping @Sendable (String, Int64, Int64) -> Void
    ) throws -> (filesWritten: Int, directoriesCreated: Int, bytesWritten: Int64) {
        try FileManager.default.createDirectory(at: localParent, withIntermediateDirectories: true)
        let canonicalParent = localParent.standardizedFileURL.resolvingSymlinksInPath().path

        var filesWritten = 0
        var dirsCreated = 0
        var doneBytes: Int64 = 0
        let totalBytes = max(Int64(1), result.totalBytes)

        let extractionRoot: URL
        if result.nodes.count > 1 {
            extractionRoot = try DiskImageSession.resolveSafeExtractionURL(
                canonicalRootPath: canonicalParent,
                parentURL: localParent,
                componentName: LocalNaming.uniqueName(
                    for: DiskImageSession.safeLocalName(result.suggestedWrapperFolderName), in: localParent,
                    withMetadata: true
                ),
                isDirectory: true
            )
            try FileManager.default.createDirectory(at: extractionRoot, withIntermediateDirectories: true)
            dirsCreated += 1
        } else {
            extractionRoot = localParent
        }

        let canonicalRoot = extractionRoot.standardizedFileURL.resolvingSymlinksInPath().path

        func writeNode(_ node: ClassicMacUnpackedNode, parentURL: URL) throws {
            try Task.checkCancellation()
            switch node {
            case .file(let macFile):
                let fileURL = try DiskImageSession.resolveSafeExtractionURL(
                    canonicalRootPath: canonicalRoot,
                    parentURL: parentURL,
                    componentName: LocalNaming.uniqueName(
                        for: DiskImageSession.safeLocalName(macFile.filename), in: parentURL, withMetadata: true
                    ),
                    isDirectory: false
                )
                try DiskImageSession.writeClassicMacFileLocally(macFile, to: fileURL)
                fileURL.markAsDownloaded()
                filesWritten += 1
                doneBytes += Int64(macFile.dataFork.count + macFile.resourceFork.count)
                onStatus(macFile.filename, doneBytes, totalBytes)

            case .directory(let dir):
                let dirURL = try DiskImageSession.resolveSafeExtractionURL(
                    canonicalRootPath: canonicalRoot,
                    parentURL: parentURL,
                    componentName: LocalNaming.uniqueName(
                        for: DiskImageSession.safeLocalName(dir.name), in: parentURL, withMetadata: true
                    ),
                    isDirectory: true
                )
                try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
                dirsCreated += 1
                for child in dir.children {
                    try writeNode(child, parentURL: dirURL)
                }
                // Restore folder FinderInfo & dates after children are written.
                DiskImageSession.applyLocalDirectoryMetadata(
                    at: dirURL,
                    finderInfo: dir.finderInfo,
                    creationDate: dir.creationDate,
                    modificationDate: dir.modificationDate
                )
            }
        }

        for node in result.nodes {
            try writeNode(node, parentURL: extractionRoot)
        }
        return (filesWritten, dirsCreated, doneBytes)
    }

}
