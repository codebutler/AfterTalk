// GetCommand.swift
// AfterTalkCLI
//
// Download file or directory command

import ArgumentParser
import Dispatch
import Foundation
import AFPProtocol
import ClassicMacArchives
import Shared
import Utilities
import AFPSession

struct Get: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "get", abstract: "Download file or directory")
    @Flag(name: .long, help: "Export as a lossless macOS .zip (__MACOSX AppleDouble) archive")
    var zip: Bool = false
    @Argument(help: "Remote path") var remotePath: String
    @Argument(help: "Local destination") var localPath: String?

    /// Entry in the file tree for download planning
    private struct FileEntry {
        let fileName: String        // Just the filename
        let dirPath: [String]       // Path components from root to parent directory
        let localPath: String       // Full local destination path
        let dataSize: Int64
        let rsrcSize: Int64
        var totalSize: Int64 { dataSize.saturatingAdd(rsrcSize) }

        /// Full relative path from download root (e.g., "Interfaces/AIncludes/ADSP.a")
        var relativePath: String {
            if dirPath.isEmpty {
                return fileName
            }
            return dirPath.joined(separator: "/") + "/" + fileName
        }
    }

    /// Result of directory tree scan
    private struct DirectoryScan {
        var files: [FileEntry] = []
        var directories: [String] = []  // Local paths for creating dirs
        var totalBytes: Int64 = 0
        var skippedDirs: [String] = []  // Directories that couldn't be accessed
        var fileCount: Int { files.count }
        var dirCount: Int { directories.count }
    }

    func run() async throws {
        let state = REPLCommands.state

        // Normalize path (strips trailing slashes, etc.)
        var afpPath = await state.withoutParentRefs(AFPPath(remotePath))
        // ".", the current folder, gets its path too, because the download goes in and out of the folder.
        if afpPath.isEmpty { afpPath = afpPath.resolved(against: await state.session.directoryPath) }

        // Convert Mac filename to local filesystem name
        var localName = afpPath.localName
        if afpPath.isEmpty, zip || localPath == nil {
            // The whole volume. The server chose this name, so it must not lead to another folder.
            guard let name = await sanitizeLocalComponent(state.session.currentVolumeName ?? "") else {
                throw ValidationError(
                    "The volume's name cannot be used on this computer." + (zip ? "" : " Add a local path.")
                )
            }
            localName = name
        }
        let targetPath = localPath ?? (zip ? "\(localName).zip" : localName)

        // Check if it's a directory
        let info = try await state.getFileInfo(afpPath)

        if zip {
            try await exportAsMacZip(state: state, remotePath: afpPath, rootName: localName, info: info, localPath: targetPath)
            return
        }

        if info.isDirectory {
            try await state.inParent(of: afpPath) { folder in
                try await getDirectoryWithScan(state: state, remotePath: folder, localPath: targetPath)
            }
        } else {
            try await getSingleFile(state: state, remotePath: afpPath, localPath: targetPath)
        }
    }

    /// Export a remote AFP file or directory tree into a lossless macOS `.zip` (`__MACOSX` AppleDouble v2) archive.
    private func exportAsMacZip(
        state: CLIState,
        remotePath: AFPPath,
        rootName: String,
        info: AFPFileInfo,
        localPath: String
    ) async throws {
        guard let safeRootName = sanitizeLocalComponent(rootName).map(MacZipEntry.component(named:)) else {
            throw ValidationError("Invalid remote name '\(remotePath.string)'")
        }

        // Entries go to disk one at a time, so a large folder does not have to fit in memory.
        let outURL = URL(fileURLWithPath: localPath)
        try FileManager.default.createDirectory(
            at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let writer = try MacZipFileWriter(destination: outURL)
        // Ctrl-C ends the process without running `deinit`, so the partial archive is removed here.
        // The exit status is 128 + SIGINT, the same as without a handler.
        signal(SIGINT, SIG_IGN)
        let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global(qos: .userInitiated))
        interrupt.setEventHandler { [partial = writer.partial] in
            try? FileManager.default.removeItem(at: partial)
            Foundation.exit(130)
        }
        interrupt.resume()
        defer {
            interrupt.cancel()
            signal(SIGINT, SIG_DFL)
        }
        var sidecarCount = 0
        func append(_ entry: MacZipEntry) throws {
            try writer.append(entry)
            if entry.needsAppleDoubleSidecar { sidecarCount += 1 }
        }
        var totalDataBytes: Int64 = 0
        var totalRsrcBytes: Int64 = 0
        var fileCount = 0
        var dirCount = 0
        // Items that are not in the archive: folders nested too deep, and names no file can have.
        var skipped: [String] = []

        if !info.isDirectory {
            let result = try await state.downloadFile(remotePath)
            let entry = MacZipEntry(
                pathComponents: [safeRootName],
                isDirectory: false,
                dataFork: result.data,
                resourceFork: result.resourceFork,
                finderInfo: result.finderInfo ?? info.finderInfo,
                creationDate: info.creationDate,
                modificationDate: info.modificationDate
            )
            try append(entry)
            totalDataBytes = Int64(result.data.count)
            totalRsrcBytes = Int64(result.resourceFork.count)
            fileCount = 1
        } else {
            let client = await state.afpClient
            guard let volumeID = await state.currentVolumeID else {
                throw ValidationError("No AFP volume is currently open.")
            }

            func readFork(
                directoryID: UInt32,
                item: AFPFileInfo,
                resourceFork: Bool
            ) async throws -> Data {
                try await AFPSession.readWholeFork(
                    client: client,
                    volumeID: volumeID,
                    directoryID: directoryID,
                    path: item.name,
                    resourceFork: resourceFork,
                    size: resourceFork ? item.resourceForkLength : item.dataForkLength
                )
            }

            var visited: Set<UInt32> = [info.nodeID]
            var limit = AFPTreeLimit()
            try append(MacZipEntry(
                pathComponents: [safeRootName],
                isDirectory: true,
                finderInfo: info.finderInfo,
                creationDate: info.creationDate,
                modificationDate: info.modificationDate
            ))
            dirCount += 1

            func collectDirectory(directoryID: UInt32, prefix: [String], depth: Int) async throws {
                guard depth < 64 else {
                    skipped.append(prefix.joined(separator: "/") + "/…")
                    return
                }
                let children = try await client.enumerate(volumeID: volumeID, directoryID: directoryID)
                try limit.count(items: children.count)
                var folderNames: Set<String> = []
                for child in children {
                    guard var safeComp = sanitizeLocalComponent(AFPPath(components: [child.name]).localName)
                        .map(MacZipEntry.component(named:)) else {
                        skipped.append((prefix + [child.name]).joined(separator: "/"))
                        continue
                    }
                    if child.isDirectory { safeComp = MacZipEntry.folderComponent(safeComp, taken: &folderNames) }
                    let components = prefix + [safeComp]
                    // The archive's directory, with all paths, stays in memory until the end.
                    try limit.count(path: components.joined(separator: "/"))
                    if child.isDirectory {
                        guard visited.insert(child.nodeID).inserted else { continue }
                        try append(MacZipEntry(
                            pathComponents: components,
                            isDirectory: true,
                            finderInfo: child.finderInfo,
                            creationDate: child.creationDate,
                            modificationDate: child.modificationDate
                        ))
                        dirCount += 1
                        try await collectDirectory(directoryID: child.nodeID, prefix: components, depth: depth + 1)
                    } else {
                        let dataFork = try await readFork(directoryID: directoryID, item: child, resourceFork: false)
                        let rsrcFork = try await readFork(directoryID: directoryID, item: child, resourceFork: true)
                        try append(MacZipEntry(
                            pathComponents: components,
                            isDirectory: false,
                            dataFork: dataFork,
                            resourceFork: rsrcFork,
                            finderInfo: child.finderInfo,
                            creationDate: child.creationDate,
                            modificationDate: child.modificationDate
                        ))
                        totalDataBytes += Int64(dataFork.count)
                        totalRsrcBytes += Int64(rsrcFork.count)
                        fileCount += 1
                    }
                }
            }

            try await collectDirectory(directoryID: info.nodeID, prefix: [safeRootName], depth: 0)
        }

        try writer.finish()

        let rsrcInfo = totalRsrcBytes > 0 ? " +\(REPLHelpers.formatSize(totalRsrcBytes)) rsrc" : ""
        let adNote = sidecarCount > 0 ? ", \(sidecarCount) __MACOSX sidecar\(sidecarCount == 1 ? "" : "s")" : ""
        print("Exported Mac .zip: \(localPath) (\(fileCount) file\(fileCount == 1 ? "" : "s"), \(dirCount) folder\(dirCount == 1 ? "" : "s"), \(REPLHelpers.formatSize(totalDataBytes))\(rsrcInfo) -> \(REPLHelpers.formatSize(writer.bytesWritten))\(adNote))")
        if !skipped.isEmpty {
            let names = skipped.prefix(10).map { $0.sanitizedForDisplay() }.joined(separator: ", ")
            throw CLIError.incompleteArchive(count: skipped.count, names: names)
        }
    }

    /// Download a single file (not part of a directory scan)
    private func getSingleFile(state: CLIState, remotePath: AFPPath, localPath: String) async throws {
        let fileName = remotePath.filename

        // Check if we should show progress (interactive mode + large file)
        let sizes = try await state.getFileSizes(remotePath)
        let totalSize = sizes.dataFork.saturatingAdd(sizes.resourceFork)
        let isInteractive = REPLHelpers.isInteractiveMode()
        let showProgress = isInteractive && totalSize >= TerminalProgress.progressBarThreshold

        let result: (data: Data, resourceFork: Data, finderInfo: FinderInfo?)

        if showProgress {
            result = try await state.downloadFileWithProgress(remotePath) { current, _, isResourceFork in
                let combinedCurrent = isResourceFork ? sizes.dataFork.saturatingAdd(current) : current
                TerminalProgress.showFileProgress(
                    name: fileName,
                    current: combinedCurrent,
                    total: totalSize,
                    isResourceFork: isResourceFork
                )
            }
        } else {
            if isInteractive {
                TerminalProgress.showFileStart(name: fileName)
            } else {
                print("Downloading: \(remotePath.string.sanitizedForDisplay())")
            }
            result = try await state.downloadFile(remotePath)
        }

        // Write file
        var written: Set<String> = []
        try writeDownloadedFile(result: result, localPath: localPath, written: &written)

        // Show completion
        let typeCreator = result.finderInfo.map { "\($0.fileType.stringValue)/\($0.creator.stringValue)".sanitizedForDisplay() }
        if isInteractive {
            TerminalProgress.showFileComplete(
                name: fileName,
                typeCreator: typeCreator,
                dataSize: Int64(result.data.count),
                rsrcSize: Int64(result.resourceFork.count)
            )
        } else {
            let rsrcInfo = result.resourceFork.isEmpty ? "" : " +\(REPLHelpers.formatSize(Int64(result.resourceFork.count))) rsrc"
            if let tc = typeCreator {
                print("Downloaded: \(fileName.sanitizedForDisplay()) (\(tc)) [\(REPLHelpers.formatSize(Int64(result.data.count)))\(rsrcInfo)]")
            } else {
                print("Downloaded: \(fileName.sanitizedForDisplay()) [\(REPLHelpers.formatSize(Int64(result.data.count)))\(rsrcInfo)]")
            }
        }
    }

    /// Download a directory using scan-then-download approach
    private func getDirectoryWithScan(state: CLIState, remotePath: AFPPath, localPath: String) async throws {
        let dirName = remotePath.filename
        let startTime = Date()
        let isInteractive = REPLHelpers.isInteractiveMode()

        // Phase 1: Scan directory tree with traversal containment and cycle/depth protection
        let rootDestination = URL(fileURLWithPath: localPath).standardizedFileURL
        var scan = DirectoryScan()
        var visitedDirIDs: Set<UInt32> = []
        var limit = AFPTreeLimit()
        if isInteractive {
            TerminalProgress.showScanning(name: dirName.sanitizedForDisplay(), fileCount: 0, totalBytes: 0)
        } else {
            print("Scanning: \(dirName.sanitizedForDisplay())/")
        }

        try await scanDirectory(
            state: state,
            remotePath: remotePath,
            localPath: rootDestination.path,
            rootDestinationPath: rootDestination.path,
            currentDirPath: [],
            depth: 0,
            visitedDirIDs: &visitedDirIDs,
            limit: &limit,
            scan: &scan
        ) { fileCount, totalBytes in
            if isInteractive {
                TerminalProgress.showScanning(name: dirName.sanitizedForDisplay(), fileCount: fileCount, totalBytes: totalBytes)
            }
        }

        if isInteractive {
            TerminalProgress.finishLine()
        } else {
            print("Found \(scan.fileCount) files (\(REPLHelpers.formatSize(scan.totalBytes)))")
        }

        // Show scan summary
        if !scan.skippedDirs.isEmpty {
            if isInteractive {
                print("\(TerminalProgress.colorYellow)\(TerminalProgress.iconWarning)\(TerminalProgress.colorReset) Skipped \(scan.skippedDirs.count) inaccessible directories:")
                for dir in scan.skippedDirs {
                    print("  \(TerminalProgress.colorDim)\(dir.sanitizedForDisplay())\(TerminalProgress.colorReset)")
                }
            } else {
                print("Skipped \(scan.skippedDirs.count) inaccessible directories:")
                for dir in scan.skippedDirs {
                    print("  \(dir.sanitizedForDisplay())")
                }
            }
        }

        // Show directory name
        if isInteractive {
            TerminalProgress.showDirectoryStart(name: dirName)
        }

        // Create all directories upfront
        for dir in scan.directories {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        }

        // Phase 2: Download files with two-level progress
        // Sort files by directory path for efficient navigation
        let sortedFiles = scan.files.sorted { $0.dirPath.joined() < $1.dirPath.joined() }

        var downloadedBytes: Int64 = 0
        var downloadedFiles = 0
        var downloadErrors = 0
        var currentDirPath: [String] = []
        var skipDirPath: [String]? = nil  // If set, skip files in this directory (navigation failed)

        // Speed tracking
        let downloadStartTime = Date()
        func currentSpeed() -> Double {
            let elapsed = Date().timeIntervalSince(downloadStartTime)
            return elapsed > 0 ? Double(downloadedBytes) / elapsed : 0
        }

        /// The local files that this download wrote.
        var written: Set<String> = []

        // Navigate into the root download directory
        try await state.changeDirectory(remotePath)

        for (index, file) in sortedFiles.enumerated() {
            // Skip files in directories we couldn't navigate to
            if let skipPath = skipDirPath {
                if file.dirPath.starts(with: skipPath) {
                    downloadErrors += 1
                    continue
                }
                // We've moved past the skipped directory
                skipDirPath = nil
            }

            // Navigate to the file's directory if different from current
            if file.dirPath != currentDirPath {
                // Go back to root first (ignore errors - best effort)
                for _ in currentDirPath {
                    try? await state.changeDirectory(AFPPath(".."))
                }
                currentDirPath = []

                // Navigate to new directory
                var navigationFailed = false
                for component in file.dirPath {
                    do {
                        try await state.changeDirectory(AFPPath(components: [component]))
                        currentDirPath.append(component)
                    } catch {
                        // Navigation failed - go back to root and skip this directory tree
                        for _ in currentDirPath {
                            try? await state.changeDirectory(AFPPath(".."))
                        }
                        currentDirPath = []

                        let dirPathStr = file.dirPath.joined(separator: "/")
                        if isInteractive {
                            TerminalProgress.showFileError(
                                name: dirPathStr,
                                error: "can't access directory"
                            )
                        } else {
                            print("Error: \(dirPathStr.sanitizedForDisplay()): can't access directory")
                        }
                        skipDirPath = file.dirPath
                        downloadErrors += 1
                        navigationFailed = true
                        break
                    }
                }

                if navigationFailed {
                    continue
                }
            }

            // Show current file with spinner and progress bar (interactive only)
            if isInteractive {
                TerminalProgress.showCurrentFile(name: file.relativePath)
                TerminalProgress.showProgressBar(
                    currentFile: index + 1,
                    totalFiles: scan.fileCount,
                    currentBytes: downloadedBytes,
                    totalBytes: scan.totalBytes,
                    speed: currentSpeed()
                )
            }

            do {
                // Download with per-file progress for large files
                let result: (data: Data, resourceFork: Data, finderInfo: FinderInfo?)

                if isInteractive && file.totalSize >= TerminalProgress.progressBarThreshold {
                    result = try await state.downloadFileWithProgress(AFPPath(components: [file.fileName])) { current, _, isResourceFork in
                        let combinedCurrent = isResourceFork ? file.dataSize.saturatingAdd(current) : current

                        // Update display with overall speed
                        TerminalProgress.showCurrentFile(name: file.relativePath)
                        TerminalProgress.showProgressBar(
                            currentFile: index + 1,
                            totalFiles: scan.fileCount,
                            currentBytes: downloadedBytes.saturatingAdd(combinedCurrent),
                            totalBytes: scan.totalBytes,
                            speed: currentSpeed()
                        )
                    }
                } else {
                    result = try await state.downloadFile(AFPPath(components: [file.fileName]))
                }

                // Write file
                try writeDownloadedFile(result: result, localPath: file.localPath, written: &written)

                let fileBytes = Int64(result.data.count) + Int64(result.resourceFork.count)
                downloadedBytes += fileBytes
                downloadedFiles += 1

                // Show file completion
                let typeCreator = result.finderInfo.map { "\($0.fileType.stringValue)/\($0.creator.stringValue)".sanitizedForDisplay() }
                if isInteractive {
                    TerminalProgress.showFileCompleted(
                        name: file.relativePath,
                        typeCreator: typeCreator,
                        dataSize: Int64(result.data.count),
                        rsrcSize: Int64(result.resourceFork.count)
                    )
                } else {
                    let rsrcInfo = result.resourceFork.isEmpty ? "" : " +\(REPLHelpers.formatSize(Int64(result.resourceFork.count))) rsrc"
                    if let tc = typeCreator {
                        print("  \(file.relativePath.sanitizedForDisplay()) (\(tc)) [\(REPLHelpers.formatSize(Int64(result.data.count)))\(rsrcInfo)]")
                    } else {
                        print("  \(file.relativePath.sanitizedForDisplay()) [\(REPLHelpers.formatSize(Int64(result.data.count)))\(rsrcInfo)]")
                    }
                }

            } catch {
                if isInteractive {
                    TerminalProgress.showFileError(name: file.relativePath, error: "\(error)")
                } else {
                    print("Error: \(file.relativePath.sanitizedForDisplay()): \(error)")
                }
                downloadErrors += 1
            }
        }

        // Clean up progress display
        if isInteractive {
            TerminalProgress.finishProgressDisplay()
        }

        // Navigate back to original directory
        for _ in currentDirPath {
            try? await state.changeDirectory(AFPPath(".."))
        }
        try? await state.changeDirectory(AFPPath(".."))

        // Show summary
        let duration = Date().timeIntervalSince(startTime)
        if isInteractive {
            TerminalProgress.showSummary(
                totalFiles: downloadedFiles,
                totalDirs: scan.dirCount,
                totalBytes: downloadedBytes,
                errors: downloadErrors + scan.skippedDirs.count,
                duration: duration
            )
        } else {
            let totalErrors = downloadErrors + scan.skippedDirs.count
            print("")
            print("Downloaded \(downloadedFiles) files, \(scan.dirCount) directories (\(REPLHelpers.formatSize(downloadedBytes))) in \(String(format: "%.1fs", duration))")
            if totalErrors > 0 {
                print("\(totalErrors) item(s) failed")
            }
        }
        // Makes `aft afp connect --command "get ..."` exit with a failure status.
        if downloadErrors + scan.skippedDirs.count > 0 {
            throw CLIError.commandFailed("The download of '\(dirName.sanitizedForDisplay())' is incomplete.")
        }
    }

    /// Recursively scan a directory tree to build file list with path containment and cycle/depth protection
    private func scanDirectory(
        state: CLIState,
        remotePath: AFPPath,
        localPath: String,
        rootDestinationPath: String,
        currentDirPath: [String],
        depth: Int,
        visitedDirIDs: inout Set<UInt32>,
        limit: inout AFPTreeLimit,
        scan: inout DirectoryScan,
        updateStatus: (Int, Int64) -> Void
    ) async throws {
        guard depth < 64 else {
            scan.skippedDirs.append(currentDirPath.joined(separator: "/"))
            return
        }

        // Record this directory
        scan.directories.append(localPath)

        // Navigate into directory
        try await state.changeDirectory(remotePath)

        let enteredDirID = await state.currentDirectoryID
        if visitedDirIDs.contains(enteredDirID) {
            try? await state.changeDirectory(AFPPath(".."))
            return
        }
        visitedDirIDs.insert(enteredDirID)

        // List contents - wrap in do/catch to ensure we navigate back on error
        do {
            let result = try await state.listDirectory()
            try limit.count(items: result.items.count)

            for item in result.items {
                guard let safeLocalName = sanitizeLocalComponent(AFPPath(components: [item.name]).localName) else {
                    scan.skippedDirs.append((currentDirPath + [item.name.sanitizedForDisplay()]).joined(separator: "/"))
                    continue
                }
                let candidateURL = URL(fileURLWithPath: localPath).appendingPathComponent(safeLocalName).standardizedFileURL
                let rootPrefix = rootDestinationPath == "/" ? "/" : rootDestinationPath + "/"
                guard candidateURL.path == rootDestinationPath || candidateURL.path.hasPrefix(rootPrefix) else {
                    scan.skippedDirs.append((currentDirPath + [item.name.sanitizedForDisplay()]).joined(separator: "/"))
                    continue
                }
                let localItemPath = candidateURL.path
                try limit.count(path: localItemPath, names: item.isDirectory ? currentDirPath.count + 1 : 0)

                if item.isDirectory {
                    do {
                        try await scanDirectory(
                            state: state,
                            remotePath: AFPPath(components: [item.name]),
                            localPath: localItemPath,
                            rootDestinationPath: rootDestinationPath,
                            currentDirPath: currentDirPath + [item.name],
                            depth: depth + 1,
                            visitedDirIDs: &visitedDirIDs,
                            limit: &limit,
                            scan: &scan,
                            updateStatus: updateStatus
                        )
                    } catch let error as AFPTreeLimit.Exceeded {
                        throw error
                    } catch {
                        // Skip inaccessible directories - scanDirectory handles its own navigation
                        let fullPath = (currentDirPath + [item.name.sanitizedForDisplay()]).joined(separator: "/")
                        scan.skippedDirs.append(fullPath)
                    }
                } else {
                    let entry = FileEntry(
                        fileName: item.name,
                        dirPath: currentDirPath,
                        localPath: localItemPath,
                        dataSize: item.dataForkLength,
                        rsrcSize: item.resourceForkLength
                    )
                    scan.files.append(entry)
                    scan.totalBytes = scan.totalBytes.saturatingAdd(entry.totalSize)
                    updateStatus(scan.fileCount, scan.totalBytes)
                }
            }

            // Navigate back up after successful scan
            try await state.changeDirectory(AFPPath(".."))
        } catch {
            // Ensure we navigate back up even on error
            try? await state.changeDirectory(AFPPath(".."))
            throw error
        }
    }

    private func sanitizeLocalComponent(_ name: String) -> String? {
        let cleaned = name
            .replacingScalars { $0 == "/" ? ":" : $0 == "\0" ? nil : $0 }
        guard !cleaned.isEmpty, cleaned != ".", cleaned != ".." else {
            return nil
        }
        return cleaned
    }

    /// Write downloaded file data to disk atomically (with cleanup on error)
    ///
    /// Outside macOS the resource fork and the Finder information of "Name" go to "._Name". A server can also
    /// have a file of that name, and only one of the two fits here.
    /// - Parameter written: The files that this download wrote already. None of them is replaced.
    private func writeDownloadedFile(
        result: (data: Data, resourceFork: Data, finderInfo: FinderInfo?),
        localPath: String,
        written: inout Set<String>
    ) throws {
        let url = URL(fileURLWithPath: localPath)
        #if !os(macOS)
        let sidecar = MetadataPreserver.appleDoubleURL(for: url.path).path
        guard !written.contains(url.path) else {
            throw CLIError.commandFailed("not saved, because the resource fork or file type of another file is there")
        }
        #endif
        try result.data.write(to: url, options: .atomic)
        written.insert(url.path)
        url.markAsDownloaded()
        #if !os(macOS)
        guard !written.contains(sidecar) else {
            // The server's own "._Name" was saved first.
            if !result.resourceFork.isEmpty || result.finderInfo?.data.contains(where: { $0 != 0 }) == true {
                throw CLIError.commandFailed(
                    "saved without its resource fork and file type, because the server has a file '\(URL(fileURLWithPath: sidecar).lastPathComponent)' too"
                )
            }
            return
        }
        // On macOS the resource fork went with the file that was replaced. Here it is in a file of its own.
        try MetadataPreserver.removeSidecar(at: url.path)
        defer {
            if FileManager.default.fileExists(atPath: sidecar) { written.insert(sidecar) }
        }
        #endif

        // Write resource fork if present
        if !result.resourceFork.isEmpty {
            #if os(macOS)
            let rsrcPath = REPLHelpers.resourceForkPath(for: localPath)
            try result.resourceFork.write(to: URL(fileURLWithPath: rsrcPath))
            #else
            try MetadataPreserver.writeResourceFork(result.resourceFork, at: url.path, finderInfo: result.finderInfo)
            return
            #endif
        }

        // Save FinderInfo as extended attribute
        if let finderInfo = result.finderInfo, !MetadataPreserver.setFinderInfo(finderInfo, at: url.path) {
            print("Could not save the file type of: \(url.lastPathComponent)")
        }
    }
}
