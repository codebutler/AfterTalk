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
import Utilities

extension BrowserSession {
    // MARK: - Safe Local Path Resolution

    nonisolated private static func resolveSafeDownloadURL(
        canonicalRootPath: String,
        parentURL: URL,
        remoteName: String
    ) throws -> URL {
        guard !remoteName.isEmpty,
              remoteName != ".",
              remoteName != "..",
              !remoteName.contains("\0"),
              !remoteName.contains("/"),
              !remoteName.contains("\\") else {
            throw BrowserTransferError.invalidRemoteName(remoteName)
        }

        let candidate = parentURL.appendingPathComponent(remoteName, isDirectory: false)
        let resolvedPath = candidate.standardizedFileURL.resolvingSymlinksInPath().path
        let requiredPrefix = canonicalRootPath.hasSuffix("/") ? canonicalRootPath : canonicalRootPath + "/"
        guard resolvedPath.hasPrefix(requiredPrefix) else {
            throw BrowserTransferError.pathEscape(remoteName)
        }
        return candidate
    }

    // MARK: - Streaming Transfers (Multi-file, Folders, Telemetry, Cancellation)

    func downloadItem(_ item: AFPFileInfo, to localURL: URL) {
        guard !item.isDirectory, !isTransferring else { return }
        let total = max(0, item.dataForkLength) + max(0, item.resourceForkLength)
        isTransferring = true
        operationError = ""
        transferStatusLabel = "Downloading..."
        transferFileName = item.name
        transferProgress = 0
        transferBytesDone = 0
        transferBytesTotal = total
        transferRateBytesPerSec = 0

        let client = self.client
        let volumeID = self.volumeID
        let dirID = directoryID(for: item)
        let startTime = Date()
        let onBytes: @Sendable (Int64) -> Void = { [weak self] done in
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
                try await Self.downloadSingleFile(
                    client: client,
                    volumeID: volumeID,
                    directoryID: dirID,
                    item: item,
                    to: localURL,
                    onBytes: onBytes
                )
                PlatformBridge.finalizeExportFile(at: localURL)
            } catch is CancellationError {
                // User cancelled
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

    /// Download one or more files and/or folders into a chosen local destination directory
    func downloadItems(_ targetItems: [AFPFileInfo], to destinationDirectoryURL: URL) {
        guard !targetItems.isEmpty, !isTransferring else { return }
        isTransferring = true
        operationError = ""
        transferStatusLabel = "Downloading..."
        transferFileName = targetItems.first?.name ?? ""
        transferProgress = 0
        transferBytesDone = 0
        transferBytesTotal = 0
        transferRateBytesPerSec = 0

        let client = self.client
        let volumeID = self.volumeID
        let pairs: [(item: AFPFileInfo, parentDirID: UInt32)] = targetItems.map {
            ($0, directoryID(for: $0))
        }
        let startTime = Date()

        let onStatus: @Sendable (String, Int64, Int64) -> Void = { [weak self] name, done, total in
            let elapsed = max(0.05, Date().timeIntervalSince(startTime))
            let rate = Double(done) / elapsed
            let frac = total > 0 ? min(1.0, Float(done) / Float(total)) : 0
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
                try FileManager.default.createDirectory(at: destinationDirectoryURL, withIntermediateDirectories: true)
                let canonicalRoot = destinationDirectoryURL.standardizedFileURL.resolvingSymlinksInPath().path

                var totalBytes: Int64 = 0
                var countVisited: Set<UInt32> = []
                for pair in pairs {
                    if pair.item.isDirectory {
                        countVisited.insert(pair.item.nodeID)
                        totalBytes += try await Self.measureDirectoryBytes(
                            client: client, volumeID: volumeID,
                            directoryID: pair.item.nodeID, depth: 0, visited: &countVisited
                        )
                    } else {
                        totalBytes += max(0, pair.item.dataForkLength) + max(0, pair.item.resourceForkLength)
                    }
                }

                let finalTotalBytes = totalBytes
                var doneBytes: Int64 = 0
                var dlVisited: Set<UInt32> = []
                for pair in pairs {
                    try Task.checkCancellation()
                    let targetURL = try Self.resolveSafeDownloadURL(
                        canonicalRootPath: canonicalRoot,
                        parentURL: destinationDirectoryURL,
                        remoteName: pair.item.name
                    )
                    if pair.item.isDirectory {
                        dlVisited.insert(pair.item.nodeID)
                        try await Self.downloadDirectoryRecursive(
                            client: client, volumeID: volumeID,
                            directoryID: pair.item.nodeID,
                            canonicalRoot: canonicalRoot,
                            to: targetURL,
                            depth: 0,
                            visited: &dlVisited,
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
                                onStatus(itemName, baseDone + fileBytes, finalTotalBytes)
                            }
                        )
                        doneBytes += max(0, pair.item.dataForkLength) + max(0, pair.item.resourceForkLength)
                        onStatus(itemName, doneBytes, finalTotalBytes)
                    }
                }
                PlatformBridge.finalizeExportDirectory(at: destinationDirectoryURL)
            } catch is CancellationError {
                // User cancelled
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

    func downloadDirectory(_ item: AFPFileInfo, to localURL: URL) {
        downloadItems([item], to: localURL.deletingLastPathComponent())
    }

    nonisolated private static func downloadSingleFile(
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

        let totalSize = Int32(item.dataForkLength)
        let resTotalSize = Int32(item.resourceForkLength)
        let chunkSize: Int32 = 65536

        let tempURL = localURL.deletingLastPathComponent()
            .appendingPathComponent(".\(localURL.lastPathComponent).afttmp.\(UUID().uuidString)")
        _ = FileManager.default.createFile(atPath: tempURL.path, contents: nil)
        defer {
            try? FileManager.default.removeItem(at: tempURL)
        }

        let fileHandle = try FileHandle(forWritingTo: tempURL)
        do {
            let forkRef = try await client.openFork(
                volumeID: volumeID,
                directoryID: directoryID,
                path: item.name,
                resourceFork: false,
                accessMode: .readOnly
            )
            do {
                var offset: Int32 = 0
                while offset < totalSize {
                    try Task.checkCancellation()
                    let toRead = min(chunkSize, totalSize - offset)
                    let chunk = try await client.read(
                        forkRefNum: forkRef,
                        offset: offset,
                        length: toRead
                    )
                    if chunk.isEmpty { break }
                    try fileHandle.write(contentsOf: chunk)
                    offset += Int32(chunk.count)
                    onBytes?(Int64(offset))
                }
                try? await client.closeFork(forkRef)
            } catch {
                try? await client.closeFork(forkRef)
                throw error
            }
            try fileHandle.close()
        } catch {
            try? fileHandle.close()
            throw error
        }

        // Download resource fork if present
        if resTotalSize > 0 {
            let resForkRef = try await client.openFork(
                volumeID: volumeID,
                directoryID: directoryID,
                path: item.name,
                resourceFork: true,
                accessMode: .readOnly
            )
            var resData = Data()
            resData.reserveCapacity(Int(resTotalSize))
            do {
                var resOffset: Int32 = 0
                while resOffset < resTotalSize {
                    try Task.checkCancellation()
                    let toRead = min(chunkSize, resTotalSize - resOffset)
                    let chunk = try await client.read(
                        forkRefNum: resForkRef,
                        offset: resOffset,
                        length: toRead
                    )
                    if chunk.isEmpty { break }
                    resData.append(chunk)
                    resOffset += Int32(chunk.count)
                    onBytes?(Int64(totalSize) + Int64(resOffset))
                }
                try? await client.closeFork(resForkRef)
            } catch {
                try? await client.closeFork(resForkRef)
                throw error
            }

            if !resData.isEmpty {
                PlatformBridge.writeXattr(tempURL.path, name: "com.apple.ResourceFork", data: resData)
            }
        }

        // Save FinderInfo as xattr
        if let finderInfo = item.finderInfo {
            let fiData = finderInfo.data
            if fiData.count == 32 {
                PlatformBridge.writeXattr(tempURL.path, name: "com.apple.FinderInfo", data: fiData)
            }
        }

        if FileManager.default.fileExists(atPath: localURL.path) {
            try FileManager.default.removeItem(at: localURL)
        }
        try FileManager.default.moveItem(at: tempURL, to: localURL)
    }

    /// Upload one or more local files and/or directories recursively into `currentDirectoryID`
    func uploadURLs(_ urls: [URL], autoDecodeArchives: Bool = false) {
        guard !urls.isEmpty, !isTransferring else { return }
        isTransferring = true
        operationError = ""
        transferStatusLabel = "Uploading..."
        transferFileName = urls.first?.lastPathComponent ?? ""
        transferDetailText = ""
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

        transferTask = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let totalBytes = Self.measureLocalURLs(urls, depth: 0)
                var doneBytes: Int64 = 0
                var usedNames = existingNames
                for url in urls {
                    try Task.checkCancellation()
                    try await Self.uploadURLRecursive(
                        client: client, volumeID: volumeID,
                        directoryID: rootDirID, localURL: url, depth: 0,
                        autoDecodeArchives: autoDecodeArchives,
                        usedLowercasedNames: &usedNames,
                        totalBytes: totalBytes, doneBytes: &doneBytes,
                        onStatus: onStatus,
                        onLayerSummary: onLayerSummary,
                        onUnpackFinished: onUnpackFinished
                    )
                }
                await MainActor.run { [weak self] in
                    self?.refresh()
                }
            } catch is CancellationError {
                await MainActor.run { [weak self] in
                    self?.refresh()
                }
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

    nonisolated static func uniqueRemoteName(base: String, usedLowercased: inout Set<String>) -> String {
        let sanitized = MacRomanCodec.sanitizeFilename(base, forHFSPlus: false)
        if !usedLowercased.contains(sanitized.lowercased()) {
            usedLowercased.insert(sanitized.lowercased())
            return sanitized
        }
        var n = 2
        while n < 10_000 {
            let suffix = " \(n)"
            let trimmed = String(sanitized.prefix(max(1, 31 - suffix.count)))
            let candidate = trimmed + suffix
            if !usedLowercased.contains(candidate.lowercased()) {
                usedLowercased.insert(candidate.lowercased())
                return candidate
            }
            n += 1
        }
        let fallback = "File \(UUID().uuidString.prefix(4))"
        usedLowercased.insert(fallback.lowercased())
        return fallback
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

        try await client.createFile(volumeID: volumeID, directoryID: directoryID, name: remoteName)
        let chunkSize = max(1, await client.maximumWriteSize)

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

        try await client.setFileDirParams(
            volumeID: volumeID,
            directoryID: directoryID,
            path: remoteName,
            finderInfo: file.finderInfo,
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
        onBytes: (@Sendable (Int64) -> Void)? = nil
    ) async throws -> Data {
        let forkLen = resourceFork ? item.resourceForkLength : item.dataForkLength
        guard forkLen > 0 else { return Data() }
        guard forkLen <= Int64(Int32.max) else {
            throw BrowserTransferError.fileTooLarge(forkLen)
        }
        let totalSize = Int32(forkLen)
        let chunkSize: Int32 = 65536
        let forkRef = try await client.openFork(
            volumeID: volumeID,
            directoryID: directoryID,
            path: item.name,
            resourceFork: resourceFork,
            accessMode: .readOnly
        )
        do {
            var result = Data()
            result.reserveCapacity(Int(totalSize))
            var offset: Int32 = 0
            while offset < totalSize {
                try Task.checkCancellation()
                let toRead = min(chunkSize, totalSize - offset)
                let chunk = try await client.read(forkRefNum: forkRef, offset: offset, length: toRead)
                if chunk.isEmpty { break }
                result.append(chunk)
                offset += Int32(chunk.count)
                onBytes?(Int64(offset))
            }
            try? await client.closeFork(forkRef)
            return result
        } catch {
            try? await client.closeFork(forkRef)
            throw error
        }
    }

    nonisolated private static func measureLocalURLs(_ urls: [URL], depth: Int) -> Int64 {
        guard depth < maxRecursionDepth else { return 0 }
        var total: Int64 = 0
        let fm = FileManager.default
        for url in urls {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                if let children = try? fm.contentsOfDirectory(
                    at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
                ) {
                    total += measureLocalURLs(children, depth: depth + 1)
                }
            } else {
                let size = (try? fm.attributesOfItem(atPath: url.path)).flatMap(Self.fileSizeAttribute) ?? 0
                let resSize = PlatformBridge.readXattr(url.path, name: "com.apple.ResourceFork")?.count ?? 0
                total += size + Int64(resSize)
            }
        }
        return total
    }

    nonisolated private static func uploadURLRecursive(
        client: AFPClient,
        volumeID: UInt16,
        directoryID: UInt32,
        localURL: URL,
        depth: Int,
        autoDecodeArchives: Bool,
        usedLowercasedNames: inout Set<String>,
        totalBytes: Int64,
        doneBytes: inout Int64,
        onStatus: @escaping @Sendable (String, Int64, Int64) -> Void,
        onLayerSummary: (@Sendable (String) -> Void)? = nil,
        onUnpackFinished: (@Sendable (UnpackSummaryNotice) -> Void)? = nil
    ) async throws {
        guard depth < maxRecursionDepth else {
            throw BrowserTransferError.maxDepthExceeded
        }
        try Task.checkCancellation()

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: localURL.path, isDirectory: &isDir) else { return }
        let name = localURL.lastPathComponent

        if isDir.boolValue {
            let remoteDirName = usedLowercasedNames.contains(name.lowercased())
                ? Self.uniqueRemoteName(base: name, usedLowercased: &usedLowercasedNames)
                : { usedLowercasedNames.insert(name.lowercased()); return name }()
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
                    directoryID: remoteDirID, localURL: child, depth: depth + 1,
                    autoDecodeArchives: autoDecodeArchives,
                    usedLowercasedNames: &childUsedNames,
                    totalBytes: totalBytes, doneBytes: &doneBytes,
                    onStatus: onStatus,
                    onLayerSummary: onLayerSummary,
                    onUnpackFinished: onUnpackFinished
                )
            }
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

        let remoteFileName = usedLowercasedNames.contains(name.lowercased())
            ? Self.uniqueRemoteName(base: name, usedLowercased: &usedLowercasedNames)
            : { usedLowercasedNames.insert(name.lowercased()); return name }()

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

        try await client.createFile(volumeID: volumeID, directoryID: directoryID, name: remoteFileName)

        let totalSize = Int32(fileSize64)
        let chunkSize = max(1, await client.maximumWriteSize)
        let fileHandle = try FileHandle(forReadingFrom: localURL)
        defer { try? fileHandle.close() }

        let forkRef = try await client.openFork(
            volumeID: volumeID, directoryID: directoryID, path: remoteFileName,
            resourceFork: false, accessMode: .write
        )
        do {
            var offset: Int32 = 0
            while offset < totalSize {
                try Task.checkCancellation()
                guard let chunk = try fileHandle.read(upToCount: chunkSize), !chunk.isEmpty else { break }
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

        if let fiBuffer = PlatformBridge.readXattr(localPath, name: "com.apple.FinderInfo"),
           fiBuffer.count == 32 {
            let finderInfo = FinderInfo(data: fiBuffer)
            try? await client.setFileDirParams(
                volumeID: volumeID, directoryID: directoryID, path: remoteFileName, finderInfo: finderInfo
            )
        }
    }

    nonisolated static let maxRecursionDepth = 64

    nonisolated private static func measureDirectoryBytes(
        client: AFPClient,
        volumeID: UInt16,
        directoryID: UInt32,
        depth: Int,
        visited: inout Set<UInt32>
    ) async throws -> Int64 {
        guard depth < maxRecursionDepth else {
            throw BrowserTransferError.maxDepthExceeded
        }
        try Task.checkCancellation()
        let contents = try await client.enumerate(volumeID: volumeID, directoryID: directoryID)
        var total: Int64 = 0
        for item in contents {
            if item.isDirectory {
                guard visited.insert(item.nodeID).inserted else { continue }
                total += try await measureDirectoryBytes(
                    client: client, volumeID: volumeID,
                    directoryID: item.nodeID, depth: depth + 1, visited: &visited
                )
            } else {
                total += max(0, item.dataForkLength) + max(0, item.resourceForkLength)
            }
        }
        return total
    }

    nonisolated private static func downloadDirectoryRecursive(
        client: AFPClient,
        volumeID: UInt16,
        directoryID: UInt32,
        canonicalRoot: String,
        to localURL: URL,
        depth: Int,
        visited: inout Set<UInt32>,
        totalBytes: Int64,
        doneBytes: inout Int64,
        onStatus: @escaping @Sendable (String, Int64, Int64) -> Void
    ) async throws {
        guard depth < maxRecursionDepth else {
            throw BrowserTransferError.maxDepthExceeded
        }
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: localURL, withIntermediateDirectories: true)

        let contents = try await client.enumerate(volumeID: volumeID, directoryID: directoryID)
        for item in contents {
            try Task.checkCancellation()
            let itemURL = try resolveSafeDownloadURL(
                canonicalRootPath: canonicalRoot,
                parentURL: localURL,
                remoteName: item.name
            )
            if item.isDirectory {
                guard visited.insert(item.nodeID).inserted else { continue }
                try await downloadDirectoryRecursive(
                    client: client, volumeID: volumeID,
                    directoryID: item.nodeID, canonicalRoot: canonicalRoot,
                    to: itemURL, depth: depth + 1, visited: &visited,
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
                        onStatus(itemName, baseDone + fileBytes, totalBytes)
                    }
                )
                doneBytes += max(0, item.dataForkLength) + max(0, item.resourceForkLength)
                onStatus(itemName, doneBytes, totalBytes)
            }
        }
    }

}
