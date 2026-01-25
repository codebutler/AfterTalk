// GetCommand.swift
// ClassicShareCLI
//
// Download file or directory command

import ArgumentParser
import Foundation
import AFPProtocol
import Utilities

struct Get: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "get", abstract: "Download file or directory")
    @Argument(help: "Remote path") var remotePath: String
    @Argument(help: "Local destination") var localPath: String?

    /// Entry in the file tree for download planning
    private struct FileEntry {
        let fileName: String        // Just the filename
        let dirPath: [String]       // Path components from root to parent directory
        let localPath: String       // Full local destination path
        let dataSize: Int64
        let rsrcSize: Int64
        var totalSize: Int64 { dataSize + rsrcSize }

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

        // Strip trailing slash (added by tab completion for directories)
        let cleanPath = remotePath.hasSuffix("/") ? String(remotePath.dropLast()) : remotePath

        // Convert Mac filename to local: replace / with : (macOS swaps these)
        let localName = cleanPath.replacingOccurrences(of: "/", with: ":")
        let targetPath = localPath ?? localName

        // Check if it's a directory
        let info = try await state.getFileInfo(cleanPath)

        if info.isDirectory {
            try await getDirectoryWithScan(state: state, remotePath: cleanPath, localPath: targetPath)
        } else {
            try await getSingleFile(state: state, remotePath: cleanPath, localPath: targetPath)
        }
    }

    /// Download a single file (not part of a directory scan)
    private func getSingleFile(state: CLIState, remotePath: String, localPath: String) async throws {
        let fileName = (remotePath as NSString).lastPathComponent

        // Check if we should show progress (interactive mode + large file)
        let sizes = try await state.getFileSizes(remotePath)
        let totalSize = sizes.dataFork + sizes.resourceFork
        let isInteractive = isatty(STDOUT_FILENO) != 0
        let showProgress = isInteractive && totalSize >= TerminalProgress.progressBarThreshold

        let result: (data: Data, resourceFork: Data, finderInfo: FinderInfo?)

        if showProgress {
            result = try await state.downloadFileWithProgress(remotePath) { current, _, isResourceFork in
                let combinedCurrent = isResourceFork ? sizes.dataFork + current : current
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
                print("Downloading: \(remotePath)")
            }
            result = try await state.downloadFile(remotePath)
        }

        // Write file
        try writeDownloadedFile(result: result, localPath: localPath)

        // Show completion
        let typeCreator = result.finderInfo.map { "\($0.fileType.stringValue)/\($0.creator.stringValue)" }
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
                print("Downloaded: \(fileName) (\(tc)) [\(REPLHelpers.formatSize(Int64(result.data.count)))\(rsrcInfo)]")
            } else {
                print("Downloaded: \(fileName) [\(REPLHelpers.formatSize(Int64(result.data.count)))\(rsrcInfo)]")
            }
        }
    }

    /// Download a directory using scan-then-download approach
    private func getDirectoryWithScan(state: CLIState, remotePath: String, localPath: String) async throws {
        let dirName = (remotePath as NSString).lastPathComponent
        let startTime = Date()
        let isInteractive = isatty(STDOUT_FILENO) != 0

        // Phase 1: Scan directory tree
        var scan = DirectoryScan()
        if isInteractive {
            TerminalProgress.showScanning(name: dirName, fileCount: 0, totalBytes: 0)
        } else {
            print("Scanning: \(dirName)/")
        }

        try await scanDirectory(
            state: state,
            remotePath: remotePath,
            localPath: localPath,
            currentDirPath: [],
            scan: &scan
        ) { fileCount, totalBytes in
            if isInteractive {
                TerminalProgress.showScanning(name: dirName, fileCount: fileCount, totalBytes: totalBytes)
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
                    print("  \(TerminalProgress.colorDim)\(dir)\(TerminalProgress.colorReset)")
                }
            } else {
                print("Skipped \(scan.skippedDirs.count) inaccessible directories:")
                for dir in scan.skippedDirs {
                    print("  \(dir)")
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
                    try? await state.changeDirectory("..")
                }
                currentDirPath = []

                // Navigate to new directory
                var navigationFailed = false
                for component in file.dirPath {
                    do {
                        try await state.changeDirectory(component)
                        currentDirPath.append(component)
                    } catch {
                        // Navigation failed - go back to root and skip this directory tree
                        for _ in currentDirPath {
                            try? await state.changeDirectory("..")
                        }
                        currentDirPath = []

                        let dirPathStr = file.dirPath.joined(separator: "/")
                        if isInteractive {
                            TerminalProgress.showFileError(
                                name: dirPathStr,
                                error: "can't access directory"
                            )
                        } else {
                            print("Error: \(dirPathStr): can't access directory")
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
                    result = try await state.downloadFileWithProgress(file.fileName) { current, _, isResourceFork in
                        let combinedCurrent = isResourceFork ? file.dataSize + current : current

                        // Update display with overall speed
                        TerminalProgress.showCurrentFile(name: file.relativePath)
                        TerminalProgress.showProgressBar(
                            currentFile: index + 1,
                            totalFiles: scan.fileCount,
                            currentBytes: downloadedBytes + combinedCurrent,
                            totalBytes: scan.totalBytes,
                            speed: currentSpeed()
                        )
                    }
                } else {
                    result = try await state.downloadFile(file.fileName)
                }

                // Write file
                try writeDownloadedFile(result: result, localPath: file.localPath)

                let fileBytes = Int64(result.data.count) + Int64(result.resourceFork.count)
                downloadedBytes += fileBytes
                downloadedFiles += 1

                // Show file completion
                let typeCreator = result.finderInfo.map { "\($0.fileType.stringValue)/\($0.creator.stringValue)" }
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
                        print("  \(file.relativePath) (\(tc)) [\(REPLHelpers.formatSize(Int64(result.data.count)))\(rsrcInfo)]")
                    } else {
                        print("  \(file.relativePath) [\(REPLHelpers.formatSize(Int64(result.data.count)))\(rsrcInfo)]")
                    }
                }

            } catch {
                if isInteractive {
                    TerminalProgress.showFileError(name: file.relativePath, error: "\(error)")
                } else {
                    print("Error: \(file.relativePath): \(error)")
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
            try? await state.changeDirectory("..")
        }
        try? await state.changeDirectory("..")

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
    }

    /// Recursively scan a directory tree to build file list
    private func scanDirectory(
        state: CLIState,
        remotePath: String,
        localPath: String,
        currentDirPath: [String],
        scan: inout DirectoryScan,
        updateStatus: (Int, Int64) -> Void
    ) async throws {
        // Record this directory
        scan.directories.append(localPath)

        // Navigate into directory
        try await state.changeDirectory(remotePath)

        // List contents - wrap in do/catch to ensure we navigate back on error
        do {
            let result = try await state.listDirectory()

            for item in result.items {
                let localItemName = item.name.replacingOccurrences(of: "/", with: ":")
                let localItemPath = (localPath as NSString).appendingPathComponent(localItemName)

                if item.isDirectory {
                    do {
                        try await scanDirectory(
                            state: state,
                            remotePath: item.name,
                            localPath: localItemPath,
                            currentDirPath: currentDirPath + [item.name],
                            scan: &scan,
                            updateStatus: updateStatus
                        )
                    } catch {
                        // Skip inaccessible directories - scanDirectory handles its own navigation
                        let fullPath = (currentDirPath + [item.name]).joined(separator: "/")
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
                    scan.totalBytes += entry.totalSize
                    updateStatus(scan.fileCount, scan.totalBytes)
                }
            }

            // Navigate back up after successful scan
            try await state.changeDirectory("..")
        } catch {
            // Ensure we navigate back up even on error
            try? await state.changeDirectory("..")
            throw error
        }
    }

    /// Write downloaded file data to disk
    private func writeDownloadedFile(
        result: (data: Data, resourceFork: Data, finderInfo: FinderInfo?),
        localPath: String
    ) throws {
        let url = URL(fileURLWithPath: localPath)
        try result.data.write(to: url)

        // Write resource fork if present
        if !result.resourceFork.isEmpty {
            let rsrcPath = localPath + "/..namedfork/rsrc"
            try result.resourceFork.write(to: URL(fileURLWithPath: rsrcPath))
        }

        // Save FinderInfo as extended attribute
        if let finderInfo = result.finderInfo {
            MetadataPreserver.setFinderInfo(finderInfo, at: url.path)
        }
    }
}
