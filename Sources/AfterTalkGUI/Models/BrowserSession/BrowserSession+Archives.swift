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

        isTransferring = true
        operationError = ""
        transferStatusLabel = "Decoding Archive..."
        transferFileName = item.name
        transferProgress = 0
        transferBytesDone = 0
        transferBytesTotal = item.dataForkLength
        transferRateBytesPerSec = 0

        let client = self.client
        let volumeID = self.volumeID
        let sourceDirID = directoryID(for: item)
        let targetDirID = currentDirectoryID
        let writeToServer = !isReadOnly && toLocalDirectory == nil
        let existingNames = Set(allItems.map { $0.name.lowercased() })
        let startTime = Date()

        let onStatus: @Sendable (String, Int64, Int64) -> Void = { [weak self] name, done, total in
            let elapsed = max(0.05, Date().timeIntervalSince(startTime))
            let rate = Double(done) / elapsed
            let frac = total > 0 ? min(1.0, Float(done) / Float(total)) : 1.0
            Task { @MainActor in
                self?.transferFileName = name
                self?.transferBytesDone = done
                self?.transferBytesTotal = total
                self?.transferRateBytesPerSec = rate
                self?.transferProgress = frac
            }
        }

        transferTask = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let rawData = try await Self.readCompleteFork(
                    client: client, volumeID: volumeID, directoryID: sourceDirID,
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
                    var used = existingNames
                    let destName = Self.uniqueRemoteName(base: decoded.filename, usedLowercased: &used)
                    let totalOut = Int64(decoded.dataFork.count + decoded.resourceFork.count)
                    var doneOut: Int64 = 0
                    try await Self.uploadClassicMacFile(
                        client: client, volumeID: volumeID, directoryID: targetDirID,
                        file: decoded, remoteName: destName,
                        totalBytes: totalOut, doneBytes: &doneOut, onStatus: onStatus
                    )
                    await MainActor.run { [weak self] in self?.refresh() }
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
                    PlatformBridge.finalizeExportDirectory(at: localDir)
                }
            } catch is CancellationError {
                // Cancelled by user
            } catch {
                await MainActor.run { [weak self] in
                    self?.operationError = error.localizedDescription
                    self?.onError?(error.localizedDescription)
                }
            }
            await MainActor.run { [weak self] in
                self?.isTransferring = false
                self?.transferTask = nil
            }
        }
    }

    /// Extract a remote StuffIt (`.sit`) archive with full data fork, resource fork, and FinderInfo preservation.
    func extractStuffItItem(_ item: AFPFileInfo, toLocalDirectory: URL? = nil) {
        guard !item.isDirectory, !isTransferring else { return }
        let maxBytes = 64 * 1024 * 1024
        guard item.dataForkLength > 0, item.dataForkLength <= Int64(maxBytes) else {
            onError?("StuffIt archive is empty or exceeds the 64 MB in-memory extraction limit.")
            return
        }

        isTransferring = true
        operationError = ""
        transferStatusLabel = "Extracting StuffIt Archive..."
        transferFileName = item.name
        transferProgress = 0
        transferBytesDone = 0
        transferBytesTotal = item.dataForkLength
        transferRateBytesPerSec = 0

        let client = self.client
        let volumeID = self.volumeID
        let sourceDirID = directoryID(for: item)
        let targetDirID = currentDirectoryID
        let writeToServer = !isReadOnly && toLocalDirectory == nil
        let existingNames = Set(allItems.map { $0.name.lowercased() })
        let startTime = Date()

        let onStatus: @Sendable (String, Int64, Int64) -> Void = { [weak self] name, done, total in
            let elapsed = max(0.05, Date().timeIntervalSince(startTime))
            let rate = Double(done) / elapsed
            let frac = total > 0 ? min(1.0, Float(done) / Float(total)) : 1.0
            Task { @MainActor in
                self?.transferFileName = name
                self?.transferBytesDone = done
                self?.transferBytesTotal = total
                self?.transferRateBytesPerSec = rate
                self?.transferProgress = frac
            }
        }

        transferTask = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let rawData = try await Self.readCompleteFork(
                    client: client, volumeID: volumeID, directoryID: sourceDirID,
                    item: item, resourceFork: false, onBytes: { done in
                        onStatus(item.name, done, item.dataForkLength)
                    }
                )
                try Task.checkCancellation()

                // Unwrap MacBinary / BinHex wrapper transparently if needed (e.g., .sit.bin / .sit.hqx)
                let sitData: Data
                if BinHex4.isBinHex(rawData), let decoded = try? BinHex4.decode(rawData) {
                    sitData = decoded.dataFork
                } else if MacBinary.detectVersion(rawData) != nil, let decoded = try? MacBinary.decode(rawData) {
                    sitData = decoded.dataFork
                } else {
                    sitData = rawData
                }

                let archive = try StuffItArchive.parse(sitData)
                let baseFolderName: String = {
                    let stem = (item.name as NSString).deletingPathExtension
                    return (stem.isEmpty ? item.name : stem) + " Folder"
                }()

                let totalExtractBytes = archive.entries.reduce(Int64(0)) {
                    $0 + Int64($1.dataUncompressedLength + $1.resourceUncompressedLength)
                }
                var doneExtract: Int64 = 0

                if writeToServer {
                    var usedRoot = existingNames
                    let folderName = Self.uniqueRemoteName(base: baseFolderName, usedLowercased: &usedRoot)
                    let rootFolderID = try await client.createDirectory(
                        volumeID: volumeID, directoryID: targetDirID, name: folderName
                    )
                    var dirIDMap: [[String]: UInt32] = [[]: rootFolderID]
                    var dirRecordMap: [[String]: (parentID: UInt32, name: String)] = [:]
                    var usedPerDir: [UInt32: Set<String>] = [rootFolderID: []]
                    var dirMetadataToRestore: [(components: [String], finderInfo: FinderInfo, creationDate: Date?, modificationDate: Date?)] = []

                    func ensureRemoteDir(_ components: [String]) async throws -> UInt32 {
                        if let existing = dirIDMap[components] { return existing }
                        let parentComps = Array(components.dropLast())
                        let parentID = try await ensureRemoteDir(parentComps)
                        let rawSeg = components.last ?? "Folder"
                        var used = usedPerDir[parentID] ?? []
                        let cleanName = Self.uniqueRemoteName(base: rawSeg, usedLowercased: &used)
                        usedPerDir[parentID] = used
                        let newID = try await client.createDirectory(
                            volumeID: volumeID, directoryID: parentID, name: cleanName
                        )
                        dirIDMap[components] = newID
                        dirRecordMap[components] = (parentID: parentID, name: cleanName)
                        usedPerDir[newID] = []
                        return newID
                    }

                    for entry in archive.entries {
                        try Task.checkCancellation()
                        if entry.isDirectory {
                            _ = try await ensureRemoteDir(entry.pathComponents)
                            var dirFI = FinderInfo(isDirectory: true)
                            dirFI.finderFlags = entry.finderFlags
                            dirMetadataToRestore.append((
                                components: entry.pathComponents,
                                finderInfo: dirFI,
                                creationDate: entry.creationDate,
                                modificationDate: entry.modificationDate
                            ))
                        } else {
                            let extracted = try archive.extract(entry)
                            let parentID = try await ensureRemoteDir(Array(entry.pathComponents.dropLast()))
                            var used = usedPerDir[parentID] ?? []
                            let remoteName = Self.uniqueRemoteName(base: extracted.filename, usedLowercased: &used)
                            usedPerDir[parentID] = used
                            try await Self.uploadClassicMacFile(
                                client: client, volumeID: volumeID, directoryID: parentID,
                                file: extracted, remoteName: remoteName,
                                totalBytes: max(1, totalExtractBytes), doneBytes: &doneExtract,
                                onStatus: onStatus
                            )
                        }
                    }

                    // Restore directory FinderInfo and timestamps deepest-first AFTER writing all descendants
                    // so creating child items does not overwrite parent folder modification dates.
                    for dirMeta in dirMetadataToRestore.sorted(by: { $0.components.count > $1.components.count }) {
                        guard let record = dirRecordMap[dirMeta.components] else { continue }
                        try await client.setFileDirParams(
                            volumeID: volumeID,
                            directoryID: record.parentID,
                            path: record.name,
                            finderInfo: dirMeta.finderInfo,
                            creationDate: dirMeta.creationDate,
                            modificationDate: dirMeta.modificationDate
                        )
                    }
                    await MainActor.run { [weak self] in self?.refresh() }
                } else if let localParent = toLocalDirectory {
                    try FileManager.default.createDirectory(at: localParent, withIntermediateDirectories: true)
                    let canonicalParent = localParent.standardizedFileURL.resolvingSymlinksInPath().path
                    let rootURL = try DiskImageSession.resolveSafeExtractionURL(
                        canonicalRootPath: canonicalParent,
                        parentURL: localParent,
                        componentName: LocalNaming.uniqueName(
                            for: DiskImageSession.safeLocalName(baseFolderName), in: localParent
                        ),
                        isDirectory: true
                    )
                    try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
                    let canonicalRoot = rootURL.standardizedFileURL.resolvingSymlinksInPath().path
                    var localDirMeta: [(url: URL, depth: Int, finderInfo: FinderInfo, creationDate: Date?, modificationDate: Date?)] = []

                    func resolvePathComponents(_ components: [String], isDirectory: Bool) throws -> URL {
                        var currentURL = rootURL
                        for (idx, comp) in components.enumerated() {
                            let safe = DiskImageSession.safeLocalName(comp)
                            let isLast = (idx == components.count - 1)
                            currentURL = try DiskImageSession.resolveSafeExtractionURL(
                                canonicalRootPath: canonicalRoot,
                                parentURL: currentURL,
                                componentName: safe,
                                isDirectory: isLast ? isDirectory : true
                            )
                            if !isLast {
                                try FileManager.default.createDirectory(at: currentURL, withIntermediateDirectories: true)
                            }
                        }
                        return currentURL
                    }

                    for entry in archive.entries {
                        try Task.checkCancellation()
                        let url = try resolvePathComponents(entry.pathComponents, isDirectory: entry.isDirectory)
                        if entry.isDirectory {
                            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                            var dirFI = FinderInfo(isDirectory: true)
                            dirFI.finderFlags = entry.finderFlags
                            localDirMeta.append((
                                url: url,
                                depth: entry.pathComponents.count,
                                finderInfo: dirFI,
                                creationDate: entry.creationDate,
                                modificationDate: entry.modificationDate
                            ))
                        } else {
                            let extracted = try archive.extract(entry)
                            try DiskImageSession.writeClassicMacFileLocally(extracted, to: url)
                            doneExtract += Int64(extracted.dataFork.count + extracted.resourceFork.count)
                            onStatus(extracted.filename, doneExtract, max(1, totalExtractBytes))
                        }
                    }

                    // Restore directory FinderInfo and timestamps deepest-first after writing all descendants.
                    for dirMeta in localDirMeta.sorted(by: { $0.depth > $1.depth }) {
                        DiskImageSession.applyLocalDirectoryMetadata(
                            at: dirMeta.url,
                            finderInfo: dirMeta.finderInfo,
                            creationDate: dirMeta.creationDate,
                            modificationDate: dirMeta.modificationDate
                        )
                    }
                    PlatformBridge.finalizeExportDirectory(at: localParent)
                }
            } catch is CancellationError {
                // Cancelled
            } catch {
                await MainActor.run { [weak self] in
                    self?.operationError = error.localizedDescription
                    self?.onError?(error.localizedDescription)
                }
            }
            await MainActor.run { [weak self] in
                self?.isTransferring = false
                self?.transferTask = nil
            }
        }
    }

    /// Export any AFP file (data fork + resource fork + FinderInfo + dates) cleanly as MacBinary III (`.bin`).
    func exportAsMacBinary(_ item: AFPFileInfo, to localURL: URL) {
        guard !item.isDirectory, !isTransferring else { return }
        let total = item.totalForkLength

        isTransferring = true
        operationError = ""
        transferStatusLabel = "Exporting MacBinary..."
        transferFileName = item.name
        transferProgress = 0
        transferBytesDone = 0
        transferBytesTotal = total
        transferRateBytesPerSec = 0

        let client = self.client
        let volumeID = self.volumeID
        let dirID = directoryID(for: item)
        let startTime = Date()

        let onStatus: @Sendable (Int64) -> Void = { [weak self] done in
            let elapsed = max(0.05, Date().timeIntervalSince(startTime))
            let rate = Double(done) / elapsed
            let frac = total > 0 ? min(1.0, Float(done) / Float(total)) : 1.0
            Task { @MainActor in
                self?.transferBytesDone = done
                self?.transferRateBytesPerSec = rate
                self?.transferProgress = frac
            }
        }

        transferTask = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let dataFork = try await Self.readCompleteFork(
                    client: client, volumeID: volumeID, directoryID: dirID,
                    item: item, resourceFork: false, onBytes: { done in onStatus(done) }
                )
                let baseDone = Int64(dataFork.count)
                let rsrcFork = try await Self.readCompleteFork(
                    client: client, volumeID: volumeID, directoryID: dirID,
                    item: item, resourceFork: true, onBytes: { done in onStatus(baseDone + done) }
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
            } catch is CancellationError {
                // Cancelled
            } catch {
                await MainActor.run { [weak self] in
                    self?.operationError = error.localizedDescription
                    self?.onError?(error.localizedDescription)
                }
            }
            await MainActor.run { [weak self] in
                self?.isTransferring = false
                self?.transferTask = nil
            }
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

        isTransferring = true
        operationError = ""
        transferStatusLabel = "Exporting Mac .zip..."
        transferFileName = targetItems.first?.name ?? ""
        transferProgress = 0
        transferBytesDone = 0
        transferBytesTotal = 0
        transferRateBytesPerSec = 0

        let client = self.client
        let volumeID = self.volumeID
        let pairs: [(item: AFPFileInfo, parentDirID: UInt32)] = operationItems(targetItems).map {
            ($0, $0.parentDirectoryID)
        }
        let startTime = Date()

        let onStatus: @Sendable (String, Int64, Int64) -> Void = { [weak self] name, done, total in
            let elapsed = max(0.05, Date().timeIntervalSince(startTime))
            let rate = Double(done) / elapsed
            let frac = total > 0 ? min(1.0, Float(done) / Float(total)) : 1.0
            Task { @MainActor in
                self?.transferFileName = name
                self?.transferBytesDone = done
                self?.transferBytesTotal = total
                self?.transferRateBytesPerSec = rate
                self?.transferProgress = frac
            }
        }

        transferTask = Task.detached(priority: .userInitiated) { [weak self] in
            func measureItem(_ item: AFPFileInfo, depth: Int, visited: inout Set<UInt32>) async throws -> Int64 {
                guard depth < Self.maxRecursionDepth else {
                    throw BrowserTransferError.maxDepthExceeded
                }
                try Task.checkCancellation()
                if item.isDirectory {
                    guard visited.insert(item.nodeID).inserted else { return 0 }
                    let children = try await client.enumerate(volumeID: volumeID, directoryID: item.nodeID)
                    var sum: Int64 = 0
                    for child in children {
                        let childBytes = try await measureItem(child, depth: depth + 1, visited: &visited)
                        sum = ForkLengths.sum(sum, childBytes)
                    }
                    return sum
                }
                return item.totalForkLength
            }

            func collectEntries(
                item: AFPFileInfo,
                parentDirID: UInt32,
                prefix: [String],
                depth: Int,
                visited: inout Set<UInt32>,
                append: (MacZipEntry) throws -> Void,
                totalBytes: Int64,
                doneBytes: inout Int64
            ) async throws {
                guard depth < Self.maxRecursionDepth else {
                    throw BrowserTransferError.maxDepthExceeded
                }
                try Task.checkCancellation()
                let safeName = DiskImageSession.safeLocalName(item.name)
                let components = prefix + [safeName]

                if item.isDirectory {
                    guard visited.insert(item.nodeID).inserted else { return }
                    try append(MacZipEntry(
                        pathComponents: components,
                        isDirectory: true,
                        finderInfo: item.finderInfo,
                        creationDate: item.creationDate,
                        modificationDate: item.modificationDate
                    ))
                    let children = try await client.enumerate(volumeID: volumeID, directoryID: item.nodeID)
                    for child in children {
                        try await collectEntries(
                            item: child,
                            parentDirID: item.nodeID,
                            prefix: components,
                            depth: depth + 1,
                            visited: &visited,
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

            do {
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
                var doneBytes: Int64 = 0
                for pair in pairs {
                    try await collectEntries(
                        item: pair.item,
                        parentDirID: pair.parentDirID,
                        prefix: [],
                        depth: 0,
                        visited: &collectVisited,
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
            } catch is CancellationError {
                // Cancelled
            } catch {
                await MainActor.run { [weak self] in
                    self?.operationError = error.localizedDescription
                    self?.onError?(error.localizedDescription)
                }
            }
            await MainActor.run { [weak self] in
                self?.isTransferring = false
                self?.transferTask = nil
            }
        }
    }

    /// Unpack a remote macOS `.zip` archive (reassembling `__MACOSX` AppleDouble resource forks,
    /// 32-byte FinderInfo, and timestamps) directly onto the AFP volume or into a local directory.
    func unpackMacZipItem(_ item: AFPFileInfo, toLocalDirectory: URL? = nil) {
        guard !item.isDirectory, !isTransferring else { return }
        let maxBytes = 64 * 1024 * 1024
        guard item.dataForkLength > 0, item.dataForkLength <= Int64(maxBytes) else {
            onError?("ZIP archive is empty or exceeds the 64 MB in-memory unpack limit.")
            return
        }

        isTransferring = true
        operationError = ""
        transferStatusLabel = "Unpacking Mac .zip..."
        transferFileName = item.name
        transferProgress = 0
        transferBytesDone = 0
        transferBytesTotal = item.dataForkLength
        transferRateBytesPerSec = 0

        let client = self.client
        let volumeID = self.volumeID
        let sourceDirID = directoryID(for: item)
        let targetDirID = currentDirectoryID
        let writeToServer = !isReadOnly && toLocalDirectory == nil
        let existingNames = Set(allItems.map { $0.name.lowercased() })
        let startTime = Date()

        let onStatus: @Sendable (String, Int64, Int64) -> Void = { [weak self] name, done, total in
            let elapsed = max(0.05, Date().timeIntervalSince(startTime))
            let rate = Double(done) / elapsed
            let frac = total > 0 ? min(1.0, Float(done) / Float(total)) : 1.0
            Task { @MainActor in
                self?.transferFileName = name
                self?.transferBytesDone = done
                self?.transferBytesTotal = total
                self?.transferRateBytesPerSec = rate
                self?.transferProgress = frac
            }
        }

        transferTask = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let rawData = try await Self.readCompleteFork(
                    client: client, volumeID: volumeID, directoryID: sourceDirID,
                    item: item, resourceFork: false, onBytes: { done in
                        onStatus(item.name, done, item.dataForkLength)
                    }
                )
                try Task.checkCancellation()

                let archive = try MacZipArchive.parse(rawData)
                let stem = (item.name as NSString).deletingPathExtension
                let fallbackFolderName = (stem.isEmpty ? item.name : stem) + " Folder"

                let totalExtractBytes = archive.entries.reduce(Int64(0)) {
                    $0 + Int64($1.dataFork.count + $1.resourceFork.count)
                }
                var doneExtract: Int64 = 0

                if writeToServer {
                    var usedRoot = existingNames
                    try await Self.uploadMacZipArchive(
                        archive,
                        multiRootWrapperFolderName: fallbackFolderName,
                        client: client,
                        volumeID: volumeID,
                        directoryID: targetDirID,
                        usedRootNames: &usedRoot,
                        totalBytes: max(1, totalExtractBytes),
                        doneBytes: &doneExtract,
                        onStatus: onStatus
                    )
                    await MainActor.run { [weak self] in self?.refresh() }
                } else if let localParent = toLocalDirectory {
                    try Self.writeMacZipArchiveLocally(
                        archive,
                        multiRootWrapperFolderName: fallbackFolderName,
                        to: localParent,
                        totalBytes: max(1, totalExtractBytes),
                        onStatus: onStatus
                    )
                    PlatformBridge.finalizeExportDirectory(at: localParent)
                }
            } catch is CancellationError {
                // Cancelled
            } catch {
                await MainActor.run { [weak self] in
                    self?.operationError = error.localizedDescription
                    self?.onError?(error.localizedDescription)
                }
            }
            await MainActor.run { [weak self] in
                self?.isTransferring = false
                self?.transferTask = nil
            }
        }
    }

    /// Write all entries of a parsed ``MacZipArchive`` into `localParent`, never over an existing
    /// item: an archive with several top-level items gets a new folder, a single item a free name.
    nonisolated static func writeMacZipArchiveLocally(
        _ archive: MacZipArchive,
        multiRootWrapperFolderName: String,
        to localParent: URL,
        totalBytes: Int64,
        onStatus: @escaping @Sendable (String, Int64, Int64) -> Void
    ) throws {
        try FileManager.default.createDirectory(at: localParent, withIntermediateDirectories: true)
        let canonicalParent = localParent.standardizedFileURL.resolvingSymlinksInPath().path
        let rootComponents = Set(archive.entries.compactMap(\.pathComponents.first))
        let wrapInFolder = rootComponents.count > 1
        let extractionRoot: URL
        if wrapInFolder {
            extractionRoot = try DiskImageSession.resolveSafeExtractionURL(
                canonicalRootPath: canonicalParent,
                parentURL: localParent,
                componentName: LocalNaming.uniqueName(
                    for: DiskImageSession.safeLocalName(multiRootWrapperFolderName), in: localParent, withMetadata: true
                ),
                isDirectory: true
            )
            try FileManager.default.createDirectory(at: extractionRoot, withIntermediateDirectories: true)
        } else {
            extractionRoot = localParent
        }
        // An archive with one top-level item goes straight into the chosen folder, where a file of
        // that name may exist. The free name is chosen once, before anything is written, so that
        // everything inside a top-level folder lands in the same one.
        let singleRootName = wrapInFolder ? nil : rootComponents.first.map {
            LocalNaming.uniqueName(for: DiskImageSession.safeLocalName($0), in: localParent, withMetadata: true)
        }
        let canonicalRoot = extractionRoot.standardizedFileURL.resolvingSymlinksInPath().path
        var doneExtract: Int64 = 0
        var localDirMeta: [(url: URL, depth: Int, finderInfo: FinderInfo?, creationDate: Date?, modificationDate: Date?)] = []

        func resolvePathComponents(_ components: [String], isDirectory: Bool) throws -> URL {
            var currentURL = extractionRoot
            for (idx, comp) in components.enumerated() {
                let safe = idx == 0 ? singleRootName ?? DiskImageSession.safeLocalName(comp) : DiskImageSession.safeLocalName(comp)
                let isLast = (idx == components.count - 1)
                currentURL = try DiskImageSession.resolveSafeExtractionURL(
                    canonicalRootPath: canonicalRoot,
                    parentURL: currentURL,
                    componentName: safe,
                    isDirectory: isLast ? isDirectory : true
                )
                if !isLast {
                    try FileManager.default.createDirectory(at: currentURL, withIntermediateDirectories: true)
                }
            }
            return currentURL
        }

        for entry in archive.entries {
            try Task.checkCancellation()
            let url = try resolvePathComponents(entry.pathComponents, isDirectory: entry.isDirectory)
            if entry.isDirectory {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                localDirMeta.append((
                    url: url,
                    depth: entry.pathComponents.count,
                    finderInfo: entry.finderInfo,
                    creationDate: entry.creationDate,
                    modificationDate: entry.modificationDate
                ))
            } else {
                let macFile = entry.toClassicMacFile()
                try DiskImageSession.writeClassicMacFileLocally(macFile, to: url)
                doneExtract += Int64(macFile.dataFork.count + macFile.resourceFork.count)
                onStatus(macFile.filename, doneExtract, totalBytes)
            }
        }

        for dirMeta in localDirMeta.sorted(by: { $0.depth > $1.depth }) {
            DiskImageSession.applyLocalDirectoryMetadata(
                at: dirMeta.url,
                finderInfo: dirMeta.finderInfo,
                creationDate: dirMeta.creationDate,
                modificationDate: dirMeta.modificationDate
            )
        }
    }

    /// Upload all entries of a parsed ``MacZipArchive`` directly onto an AFP volume, preserving
    /// data forks, resource forks, 32-byte FinderInfo, folder hierarchy, and timestamps.
    nonisolated static func uploadMacZipArchive(
        _ archive: MacZipArchive,
        multiRootWrapperFolderName: String?,
        client: AFPClient,
        volumeID: UInt16,
        directoryID: UInt32,
        usedRootNames: inout Set<String>,
        totalBytes: Int64,
        doneBytes: inout Int64,
        onStatus: @escaping @Sendable (String, Int64, Int64) -> Void
    ) async throws {
        guard !archive.entries.isEmpty else { return }

        let distinctRoots = Set(archive.entries.compactMap(\.pathComponents.first))
        let baseDirID: UInt32
        var usedPerDir: [UInt32: Set<String>] = [:]

        if distinctRoots.count > 1, let wrapperBase = multiRootWrapperFolderName {
            let folderName = Self.uniqueRemoteName(base: wrapperBase, usedLowercased: &usedRootNames)
            baseDirID = try await client.createDirectory(
                volumeID: volumeID, directoryID: directoryID, name: folderName
            )
            usedPerDir[baseDirID] = []
        } else {
            baseDirID = directoryID
            usedPerDir[baseDirID] = usedRootNames
        }

        var dirIDMap: [[String]: UInt32] = [[]: baseDirID]
        var dirRecordMap: [[String]: (parentID: UInt32, name: String)] = [:]
        var dirMetadataToRestore: [(components: [String], finderInfo: FinderInfo?, creationDate: Date?, modificationDate: Date?)] = []

        func ensureRemoteDir(_ components: [String]) async throws -> UInt32 {
            if let existing = dirIDMap[components] { return existing }
            let parentComps = Array(components.dropLast())
            let parentID = try await ensureRemoteDir(parentComps)
            let rawSeg = components.last ?? "Folder"
            var used = usedPerDir[parentID] ?? []
            let cleanName = Self.uniqueRemoteName(base: rawSeg, usedLowercased: &used)
            usedPerDir[parentID] = used
            let newID = try await client.createDirectory(
                volumeID: volumeID, directoryID: parentID, name: cleanName
            )
            dirIDMap[components] = newID
            dirRecordMap[components] = (parentID: parentID, name: cleanName)
            usedPerDir[newID] = []
            return newID
        }

        for entry in archive.entries {
            try Task.checkCancellation()
            if entry.isDirectory {
                _ = try await ensureRemoteDir(entry.pathComponents)
                if entry.finderInfo != nil || entry.creationDate != nil || entry.modificationDate != nil {
                    dirMetadataToRestore.append((
                        components: entry.pathComponents,
                        finderInfo: entry.finderInfo,
                        creationDate: entry.creationDate,
                        modificationDate: entry.modificationDate
                    ))
                }
            } else {
                let macFile = entry.toClassicMacFile()
                let parentID = try await ensureRemoteDir(Array(entry.pathComponents.dropLast()))
                var used = usedPerDir[parentID] ?? []
                let remoteName = Self.uniqueRemoteName(base: macFile.filename, usedLowercased: &used)
                usedPerDir[parentID] = used
                try await Self.uploadClassicMacFile(
                    client: client,
                    volumeID: volumeID,
                    directoryID: parentID,
                    file: macFile,
                    remoteName: remoteName,
                    totalBytes: max(1, totalBytes),
                    doneBytes: &doneBytes,
                    onStatus: onStatus
                )
            }
        }

        // Keep caller's root name set updated when uploading directly into `directoryID`.
        if baseDirID == directoryID, let updatedRoot = usedPerDir[directoryID] {
            usedRootNames = updatedRoot
        }

        // Restore directory FinderInfo and timestamps deepest-first AFTER writing all descendants
        // so creating child items never clobbers parent folder modification dates.
        for dirMeta in dirMetadataToRestore.sorted(by: { $0.components.count > $1.components.count }) {
            guard let record = dirRecordMap[dirMeta.components] else { continue }
            try await client.setFileDirParams(
                volumeID: volumeID,
                directoryID: record.parentID,
                path: record.name,
                finderInfo: dirMeta.finderInfo,
                creationDate: dirMeta.creationDate,
                modificationDate: dirMeta.modificationDate
            )
        }
    }

    /// Download and open a remote `.dsk`/`.img`/`.smi` disk image in a read-only Platinum Disk Image browser window.
    func openDiskImageItem(_ item: AFPFileInfo, appState: AppState) {
        guard !item.isDirectory, !isTransferring else { return }
        let maxBytes: Int64 = 128 * 1024 * 1024
        guard item.dataForkLength > 0, item.dataForkLength <= maxBytes else {
            onError?("Disk image is empty or exceeds the 128 MB in-memory browsing limit.")
            return
        }

        isTransferring = true
        operationError = ""
        transferStatusLabel = "Opening Disk Image..."
        transferFileName = item.name
        transferProgress = 0
        transferBytesDone = 0
        transferBytesTotal = item.dataForkLength
        transferRateBytesPerSec = 0

        let client = self.client
        let volumeID = self.volumeID
        let dirID = directoryID(for: item)
        let srcLocation = serverName.isEmpty ? hfsPath : "\(serverName) — \(hfsPath)"
        let startTime = Date()

        let onStatus: @Sendable (Int64) -> Void = { [weak self] done in
            let elapsed = max(0.05, Date().timeIntervalSince(startTime))
            let rate = Double(done) / elapsed
            let frac = item.dataForkLength > 0 ? min(1.0, Float(done) / Float(item.dataForkLength)) : 1.0
            Task { @MainActor in
                self?.transferBytesDone = done
                self?.transferRateBytesPerSec = rate
                self?.transferProgress = frac
            }
        }

        transferTask = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let rawData = try await Self.readCompleteFork(
                    client: client, volumeID: volumeID, directoryID: dirID,
                    item: item, resourceFork: false, onBytes: onStatus
                )
                try Task.checkCancellation()
                let volume = try HFSVolume.parse(rawData)
                await MainActor.run {
                    appState.openDiskImage(volume: volume, sourceName: item.name, sourceLocation: srcLocation)
                }
            } catch is CancellationError {
                // Cancelled
            } catch {
                await MainActor.run { [weak self] in
                    self?.operationError = error.localizedDescription
                    self?.onError?(error.localizedDescription)
                }
            }
            await MainActor.run { [weak self] in
                self?.isTransferring = false
                self?.transferTask = nil
            }
        }
    }

    /// Copy items from an open read-only HFS Disk Image directly into this writable AFP folder.
    func uploadHFSItems(_ hfsItems: [HFSCatalogItem], from volume: HFSVolume) {
        guard !hfsItems.isEmpty, !isTransferring, !refuseIfReadOnly() else { return }

        isTransferring = true
        operationError = ""
        transferStatusLabel = "Copying from Disk Image..."
        transferFileName = hfsItems.first?.name ?? ""
        transferProgress = 0
        transferBytesDone = 0
        transferBytesTotal = 0
        transferRateBytesPerSec = 0

        let client = self.client
        let volumeID = self.volumeID
        let rootDirID = self.currentDirectoryID
        let existingNames = Set(allItems.map { $0.name.lowercased() })
        let startTime = Date()

        let onStatus: @Sendable (String, Int64, Int64) -> Void = { [weak self] name, done, total in
            let elapsed = max(0.05, Date().timeIntervalSince(startTime))
            let rate = Double(done) / elapsed
            let frac = total > 0 ? min(1.0, Float(done) / Float(total)) : 1.0
            Task { @MainActor in
                self?.transferFileName = name
                self?.transferBytesDone = done
                self?.transferBytesTotal = total
                self?.transferRateBytesPerSec = rate
                self?.transferProgress = frac
            }
        }

        transferTask = Task.detached(priority: .userInitiated) { [weak self] in
            func measureHFS(_ list: [HFSCatalogItem], depth: Int) -> Int64 {
                guard depth < 64 else { return 0 }
                var sum: Int64 = 0
                for it in list {
                    if it.isDirectory {
                        sum = ForkLengths.sum(sum, measureHFS(volume.contents(ofDirectoryID: it.nodeID), depth: depth + 1))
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
                        finderInfo: item.finderInfo,
                        creationDate: item.creationDate,
                        modificationDate: item.modificationDate
                    )
                } else {
                    let macFile = try volume.extractFile(item)
                    try await Self.uploadClassicMacFile(
                        client: client, volumeID: volumeID, directoryID: dirID,
                        file: macFile, remoteName: remoteName,
                        totalBytes: max(1, total), doneBytes: &done, onStatus: onStatus
                    )
                }
            }

            do {
                let total = measureHFS(hfsItems, depth: 0)
                var done: Int64 = 0
                var used = existingNames
                for hfsItem in hfsItems {
                    try await uploadHFSRecursive(
                        hfsItem, into: rootDirID, used: &used, total: total, done: &done, depth: 0
                    )
                }
                await MainActor.run { [weak self] in self?.refresh() }
            } catch is CancellationError {
                await MainActor.run { [weak self] in self?.refresh() }
            } catch {
                await MainActor.run { [weak self] in
                    self?.operationError = error.localizedDescription
                    self?.onError?(error.localizedDescription)
                }
            }
            await MainActor.run { [weak self] in
                self?.isTransferring = false
                self?.transferTask = nil
            }
        }
    }

    // MARK: - Recursive Multi-Layer Unpack (Local Upload-and-Unpack & Remote)

    /// Unpack a local Classic Mac archive (`.hqx`, `.bin`, `.sit`, `.dsk`, `.img`, `.smi`, `.zip`)
    /// through all nested layers on the host CPU and upload the extracted files/folders directly
    /// onto this writable AFP volume (preserving data forks, resource forks, 32-byte FinderInfo,
    /// lock bits, and creation/modification timestamps).
    func unpackLocalArchive(at localURL: URL) {
        guard !isReadOnly, !isTransferring else { return }

        isTransferring = true
        operationError = ""
        transferStatusLabel = "Unpacking Archive..."
        transferFileName = localURL.lastPathComponent
        transferDetailText = ""
        transferProgress = 0
        transferBytesDone = 0
        transferBytesTotal = 0
        transferRateBytesPerSec = 0

        let client = self.client
        let volumeID = self.volumeID
        let targetDirID = self.currentDirectoryID
        let existingNames = Set(allItems.map { $0.name.lowercased() })
        let startTime = Date()
        let sourceName = localURL.lastPathComponent

        let onStatus: @Sendable (String, Int64, Int64) -> Void = { [weak self] name, done, total in
            let elapsed = max(0.05, Date().timeIntervalSince(startTime))
            let rate = Double(done) / elapsed
            let frac = total > 0 ? min(1.0, Float(done) / Float(total)) : 1.0
            Task { @MainActor in
                self?.transferFileName = name
                self?.transferBytesDone = done
                self?.transferBytesTotal = total
                self?.transferRateBytesPerSec = rate
                self?.transferProgress = frac
            }
        }

        transferTask = Task.detached(priority: .userInitiated) { [weak self] in
            do {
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
                await MainActor.run { [weak self] in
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
                await MainActor.run { [weak self] in
                    self?.unpackSummary = notice
                    self?.refresh()
                }
            } catch is CancellationError {
                await MainActor.run { [weak self] in self?.refresh() }
            } catch {
                await MainActor.run { [weak self] in
                    self?.operationError = error.localizedDescription
                    self?.onError?(error.localizedDescription)
                }
            }
            await MainActor.run { [weak self] in
                self?.isTransferring = false
                self?.transferDetailText = ""
                self?.transferTask = nil
            }
        }
    }

    /// Recursively unpack all nested Classic Mac layers of a remote AFP archive or disk image
    /// (`.hqx`, `.bin`, `.sit`, `.dsk`, `.img`, `.smi`, `.zip`).
    ///
    /// Downloads both data and resource forks (so remote Disk Copy 6.x NDIF `.img`/`.smi` files
    /// retain their `'bcem'` resource chunk map), peels all layers via ``ClassicMacUnpacker``,
    /// and writes the resulting Classic Mac tree either directly onto this writable AFP volume
    /// or into `toLocalDirectory` when read-only.
    func unpackAllLayersRemoteItem(_ item: AFPFileInfo, toLocalDirectory: URL? = nil) {
        guard !item.isDirectory, !isTransferring else { return }
        let maxBytes: Int64 = 128 * 1024 * 1024
        let combinedRemoteLen = item.totalForkLength
        guard combinedRemoteLen > 0, combinedRemoteLen <= maxBytes else {
            onError?("Archive is empty or exceeds the 128 MB in-memory unpack limit.")
            return
        }

        isTransferring = true
        operationError = ""
        transferStatusLabel = "Downloading Archive..."
        transferFileName = item.name
        transferDetailText = ""
        transferProgress = 0
        transferBytesDone = 0
        transferBytesTotal = combinedRemoteLen
        transferRateBytesPerSec = 0

        let client = self.client
        let volumeID = self.volumeID
        let sourceDirID = directoryID(for: item)
        let targetDirID = currentDirectoryID
        let writeToServer = !isReadOnly && toLocalDirectory == nil
        let existingNames = Set(allItems.map { $0.name.lowercased() })
        let startTime = Date()

        let onStatus: @Sendable (String, Int64, Int64) -> Void = { [weak self] name, done, total in
            let elapsed = max(0.05, Date().timeIntervalSince(startTime))
            let rate = Double(done) / elapsed
            let frac = total > 0 ? min(1.0, Float(done) / Float(total)) : 1.0
            Task { @MainActor in
                self?.transferFileName = name
                self?.transferBytesDone = done
                self?.transferBytesTotal = total
                self?.transferRateBytesPerSec = rate
                self?.transferProgress = frac
            }
        }

        transferTask = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let dataFork = try await Self.readCompleteFork(
                    client: client, volumeID: volumeID, directoryID: sourceDirID,
                    item: item, resourceFork: false, onBytes: { done in
                        onStatus(item.name, done, combinedRemoteLen)
                    }
                )
                try Task.checkCancellation()

                let rsrcFork: Data
                if item.resourceForkLength > 0 {
                    let dataCount = Int64(dataFork.count)
                    rsrcFork = try await Self.readCompleteFork(
                        client: client, volumeID: volumeID, directoryID: sourceDirID,
                        item: item, resourceFork: true, onBytes: { done in
                            onStatus(item.name, dataCount + done, combinedRemoteLen)
                        }
                    )
                } else {
                    rsrcFork = Data()
                }
                try Task.checkCancellation()

                await MainActor.run { [weak self] in
                    self?.transferStatusLabel = "Unpacking Layers..."
                }

                let unpacked = try ClassicMacUnpacker.unpack(
                    dataFork: dataFork,
                    resourceFork: rsrcFork.isEmpty ? nil : rsrcFork,
                    filename: item.name
                )
                try Task.checkCancellation()

                let asciiChain = unpacked.layerChainSummary(separator: " -> ")

                if writeToServer {
                    await MainActor.run { [weak self] in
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
                        directoryID: targetDirID,
                        existingLowercasedNames: existingNames,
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
                    await MainActor.run { [weak self] in
                        self?.unpackSummary = notice
                        self?.refresh()
                    }
                } else if let localParent = toLocalDirectory {
                    await MainActor.run { [weak self] in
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
                    await MainActor.run { [weak self] in
                        self?.unpackSummary = notice
                    }
                }
            } catch is CancellationError {
                await MainActor.run { [weak self] in self?.refresh() }
            } catch {
                await MainActor.run { [weak self] in
                    self?.operationError = error.localizedDescription
                    self?.onError?(error.localizedDescription)
                }
            }
            await MainActor.run { [weak self] in
                self?.isTransferring = false
                self?.transferDetailText = ""
                self?.transferTask = nil
            }
        }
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
                    for: DiskImageSession.safeLocalName(result.suggestedWrapperFolderName), in: localParent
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
                        for: DiskImageSession.safeLocalName(macFile.filename), in: parentURL
                    ),
                    isDirectory: false
                )
                try DiskImageSession.writeClassicMacFileLocally(macFile, to: fileURL)
                filesWritten += 1
                doneBytes += Int64(macFile.dataFork.count + macFile.resourceFork.count)
                onStatus(macFile.filename, doneBytes, totalBytes)

            case .directory(let dir):
                let dirURL = try DiskImageSession.resolveSafeExtractionURL(
                    canonicalRootPath: canonicalRoot,
                    parentURL: parentURL,
                    componentName: LocalNaming.uniqueName(
                        for: DiskImageSession.safeLocalName(dir.name), in: parentURL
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
