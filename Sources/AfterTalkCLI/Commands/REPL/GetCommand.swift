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
            guard let name = await Self.sanitizeLocalComponent(state.session.currentVolumeName ?? "") else {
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
        guard let safeRootName = Self.sanitizeLocalComponent(rootName).map(MacZipEntry.component(named:)) else {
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
        let export = MacZipExport(writer: writer)
        if info.isDirectory {
            try await export.addFolder(info, named: safeRootName, state: state)
        } else {
            try await export.addFile(remotePath, info: info, named: safeRootName, state: state)
        }
        try writer.finish()

        print("Exported Mac .zip: \(localPath) (\(export.summary))")
        let skipped = export.skipped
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
        try writeDownloadedFile(result: result, localPath: localPath, serverFiles: [])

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

    /// How far the download of a folder has come.
    private struct TreeDownloadProgress {
        let totalFiles: Int
        let totalBytes: Int64
        let startTime = Date()
        var bytes: Int64 = 0
        var files = 0
        var errors = 0

        /// Shows the file that is being downloaded and the progress of the whole folder.
        ///
        /// - Parameter currentBytes: How much of this file has arrived.
        func show(_ file: FileEntry, number: Int, currentBytes: Int64 = 0) {
            let elapsed = Date().timeIntervalSince(startTime)
            TerminalProgress.showCurrentFile(name: file.relativePath)
            TerminalProgress.showProgressBar(
                currentFile: number,
                totalFiles: totalFiles,
                currentBytes: bytes.saturatingAdd(currentBytes),
                totalBytes: totalBytes,
                speed: elapsed > 0 ? Double(bytes) / elapsed : 0
            )
        }
    }

    /// Download a directory using scan-then-download approach
    private func getDirectoryWithScan(state: CLIState, remotePath: AFPPath, localPath: String) async throws {
        let dirName = remotePath.filename
        let startTime = Date()
        let isInteractive = REPLHelpers.isInteractiveMode()

        let scan = try await scanTree(state: state, remotePath: remotePath, localPath: localPath, isInteractive: isInteractive)
        reportSkippedDirectories(scan.skippedDirs, isInteractive: isInteractive)
        if isInteractive {
            TerminalProgress.showDirectoryStart(name: dirName)
        }

        // Create all directories upfront
        for dir in scan.directories {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        }

        // Sort files by directory path for efficient navigation
        let sortedFiles = scan.files.sorted { $0.dirPath.joined() < $1.dirPath.joined() }
        var progress = TreeDownloadProgress(totalFiles: scan.fileCount, totalBytes: scan.totalBytes)
        try await downloadFiles(
            sortedFiles, state: state, remotePath: remotePath, isInteractive: isInteractive, progress: &progress
        )

        let totalErrors = progress.errors + scan.skippedDirs.count
        reportTreeDownload(
            progress, dirCount: scan.dirCount, errors: totalErrors,
            duration: Date().timeIntervalSince(startTime), isInteractive: isInteractive
        )
        // Makes `aft afp connect --command "get ..."` exit with a failure status.
        if totalErrors > 0 {
            throw CLIError.commandFailed("The download of '\(dirName.sanitizedForDisplay())' is incomplete.")
        }
    }

    /// Lists everything in a remote folder and decides where each item goes on this computer.
    private func scanTree(
        state: CLIState,
        remotePath: AFPPath,
        localPath: String,
        isInteractive: Bool
    ) async throws -> DirectoryScan {
        let dirName = remotePath.filename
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
        return scan
    }

    private func reportSkippedDirectories(_ skippedDirs: [String], isInteractive: Bool) {
        guard !skippedDirs.isEmpty else { return }
        if isInteractive {
            print("\(TerminalProgress.colorYellow)\(TerminalProgress.iconWarning)\(TerminalProgress.colorReset) Skipped \(skippedDirs.count) inaccessible directories:")
            for dir in skippedDirs {
                print("  \(TerminalProgress.colorDim)\(dir.sanitizedForDisplay())\(TerminalProgress.colorReset)")
            }
        } else {
            print("Skipped \(skippedDirs.count) inaccessible directories:")
            for dir in skippedDirs {
                print("  \(dir.sanitizedForDisplay())")
            }
        }
    }

    /// Downloads the scanned files one after the other, going into each one's folder first.
    private func downloadFiles(
        _ files: [FileEntry],
        state: CLIState,
        remotePath: AFPPath,
        isInteractive: Bool,
        progress: inout TreeDownloadProgress
    ) async throws {
        var currentDirPath: [String] = []
        var skipDirPath: [String]? = nil  // If set, skip files in this directory (navigation failed)
        /// Where the server's own files go.
        let serverFiles = Set(files.map { URL(fileURLWithPath: $0.localPath).path })

        // Navigate into the root download directory
        try await state.changeDirectory(remotePath)

        for (index, file) in files.enumerated() {
            // Skip files in directories we couldn't navigate to
            if let skipPath = skipDirPath {
                if file.dirPath.starts(with: skipPath) {
                    progress.errors += 1
                    continue
                }
                // We've moved past the skipped directory
                skipDirPath = nil
            }

            if file.dirPath != currentDirPath,
               await !changeDirectory(to: file.dirPath, from: &currentDirPath, state: state) {
                reportError("can't access directory", at: file.dirPath.joined(separator: "/"), isInteractive: isInteractive)
                skipDirPath = file.dirPath
                progress.errors += 1
                continue
            }

            if isInteractive { progress.show(file, number: index + 1) }
            do {
                progress.bytes += try await downloadTreeFile(
                    file, number: index + 1, state: state, serverFiles: serverFiles,
                    isInteractive: isInteractive, progress: progress
                )
                progress.files += 1
            } catch {
                reportError("\(error)", at: file.relativePath, isInteractive: isInteractive)
                progress.errors += 1
            }
        }

        // Clean up progress display
        if isInteractive {
            TerminalProgress.finishProgressDisplay()
        }

        // Navigate back to original directory
        await leaveDirectories(&currentDirPath, state: state)
        try? await state.changeDirectory(AFPPath(".."))
    }

    /// Goes back to the folder that is being downloaded, as far as the server lets it.
    private func leaveDirectories(_ currentDirPath: inout [String], state: CLIState) async {
        for _ in currentDirPath {
            try? await state.changeDirectory(AFPPath(".."))
        }
        currentDirPath = []
    }

    /// Goes from one folder inside the downloaded one to another.
    ///
    /// - Returns: `false` when the server refuses. The current folder is then the downloaded one.
    private func changeDirectory(
        to dirPath: [String],
        from currentDirPath: inout [String],
        state: CLIState
    ) async -> Bool {
        await leaveDirectories(&currentDirPath, state: state)
        for component in dirPath {
            do {
                try await state.changeDirectory(AFPPath(components: [component]))
                currentDirPath.append(component)
            } catch {
                await leaveDirectories(&currentDirPath, state: state)
                return false
            }
        }
        return true
    }

    /// Downloads one file of a folder into its place on this computer.
    ///
    /// - Returns: The size of both forks.
    private func downloadTreeFile(
        _ file: FileEntry,
        number: Int,
        state: CLIState,
        serverFiles: Set<String>,
        isInteractive: Bool,
        progress: TreeDownloadProgress
    ) async throws -> Int64 {
        // Download with per-file progress for large files
        let result: (data: Data, resourceFork: Data, finderInfo: FinderInfo?)

        if isInteractive && file.totalSize >= TerminalProgress.progressBarThreshold {
            result = try await state.downloadFileWithProgress(AFPPath(components: [file.fileName])) { current, _, isResourceFork in
                let combinedCurrent = isResourceFork ? file.dataSize.saturatingAdd(current) : current
                progress.show(file, number: number, currentBytes: combinedCurrent)
            }
        } else {
            result = try await state.downloadFile(AFPPath(components: [file.fileName]))
        }

        // Write file
        try writeDownloadedFile(result: result, localPath: file.localPath, serverFiles: serverFiles)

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
        return Int64(result.data.count) + Int64(result.resourceFork.count)
    }

    private func reportError(_ message: String, at path: String, isInteractive: Bool) {
        if isInteractive {
            TerminalProgress.showFileError(name: path, error: message)
        } else {
            print("Error: \(path.sanitizedForDisplay()): \(message)")
        }
    }

    private func reportTreeDownload(
        _ progress: TreeDownloadProgress,
        dirCount: Int,
        errors totalErrors: Int,
        duration: TimeInterval,
        isInteractive: Bool
    ) {
        if isInteractive {
            TerminalProgress.showSummary(
                totalFiles: progress.files,
                totalDirs: dirCount,
                totalBytes: progress.bytes,
                errors: totalErrors,
                duration: duration
            )
        } else {
            print("")
            print("Downloaded \(progress.files) files, \(dirCount) directories (\(REPLHelpers.formatSize(progress.bytes))) in \(String(format: "%.1fs", duration))")
            if totalErrors > 0 {
                print("\(totalErrors) item(s) failed")
            }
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
                guard let safeLocalName = Self.sanitizeLocalComponent(AFPPath(components: [item.name]).localName) else {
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

    static func sanitizeLocalComponent(_ name: String) -> String? {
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
    /// have a file of that name. Only one of the two fits here, and the server's file is the one that is kept.
    /// - Parameter serverFiles: The local paths of all files that this download saves.
    private func writeDownloadedFile(
        result: (data: Data, resourceFork: Data, finderInfo: FinderInfo?),
        localPath: String,
        serverFiles: Set<String>
    ) throws {
        let url = URL(fileURLWithPath: localPath)
        try result.data.write(to: url, options: .atomic)
        url.markAsDownloaded()
        #if !os(macOS)
        let sidecar = MetadataPreserver.appleDoubleURL(for: url.path)
        guard !serverFiles.contains(sidecar.path) else {
            if !result.resourceFork.isEmpty || result.finderInfo?.data.contains(where: { $0 != 0 }) == true {
                throw CLIError.commandFailed(
                    "saved without its resource fork and file type, because the server has a file '\(sidecar.lastPathComponent)' too"
                )
            }
            return
        }
        // On macOS the resource fork went with the file that was replaced. Here it is in a file of its own.
        try MetadataPreserver.removeSidecar(at: url.path)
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
