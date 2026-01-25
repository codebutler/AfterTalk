// REPLImplementations.swift
// ClassicShareCLI
//
// Command implementations for the AFP REPL

import Foundation
import AFPProtocol
import Utilities

enum REPLImplementations {

    // MARK: - ls

    static func ls(state: CLIState, path: String?, iconSize: REPLCommands.IconSize = .small, showAll: Bool = false, longFormat: Bool = false) async throws {
        let result = try await state.listDirectory(path: path)
        let items = result.items
        let listingDirectoryID = result.directoryID  // The directory we're actually listing

        // Filter invisible files unless showAll is set
        let visibleItems: [AFPFileInfo]
        if showAll {
            visibleItems = items
        } else {
            visibleItems = items.filter { item in
                !item.attributes.contains(.invisible) &&
                !(item.finderInfo?.finderFlags.contains(.isInvisible) ?? false)
            }
        }

        if visibleItems.isEmpty {
            print("(empty directory)")
            return
        }

        // Sort: directories first, then by name
        let sorted = visibleItems.sorted { a, b in
            if a.isDirectory != b.isDirectory {
                return a.isDirectory
            }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }

        // Simple format (default): multi-column with icons, like lsd
        if !longFormat {
            // Check Kitty support once (for custom icons from resource forks)
            let kittySupported = KittyGraphics.isSupported()

            // Build display entries with fallback icons first
            var formattedItems: [FormattedItem] = sorted.map { item in
                let icon = IconDisplay.getFallbackIcon(for: item)
                let isInvisible = item.attributes.contains(.invisible) ||
                    (item.finderInfo?.finderFlags.contains(.isInvisible) ?? false)
                return FormattedItem(
                    type: "",
                    creator: "",
                    size: "",
                    created: "",
                    modified: "",
                    name: item.name + (item.isDirectory ? "/" : ""),
                    icon: icon,
                    isInvisible: isInvisible
                )
            }

            // Fetch custom icons for files/folders that have them (in parallel)
            if kittySupported, let volumeID = state.currentVolumeID {
                await IconDisplay.fetchAndRenderIcons(
                    items: sorted,
                    formattedItems: &formattedItems,
                    client: state.afpClient,
                    volumeID: volumeID,
                    directoryID: listingDirectoryID,  // Use the directory we actually enumerated
                    useLargeIcons: false  // Always use small icons in simple mode
                )
            }

            // Get terminal width
            let terminalWidth = getTerminalWidth()

            // Icon area is 3 cells: 2 for icon + 1 space
            let iconAreaWidth = 3

            // Find max entry width (icon area + name)
            let maxWidth = formattedItems.map { iconAreaWidth + $0.name.count }.max() ?? 20

            // Calculate columns (minimum 2 chars gap between columns)
            let columnWidth = maxWidth + 2
            let numColumns = max(1, terminalWidth / columnWidth)

            // Print in columns
            var column = 0
            for item in formattedItems {
                let dimStart = item.isInvisible ? TerminalProgress.colorDim : ""
                let dimEnd = item.isInvisible ? TerminalProgress.colorReset : ""

                // All icons get same width: 3 cells (icon takes 2, then 1 space)
                // For Kitty graphics: image is 2 cells + 1 space
                // For Nerd Font: icon is 1-2 cells, pad to 2 + 1 space
                let iconPart: String
                if item.icon.hasPrefix("\u{1b}_G") {
                    // Kitty graphics (2 cells) + space
                    iconPart = "\(item.icon) "
                } else {
                    // Nerd Font icon + space to make 3 cells total
                    iconPart = "\(item.icon)  "
                }

                // Visual width: icon area (3) + name
                let visualWidth = 3 + item.name.count
                let padding = String(repeating: " ", count: max(0, columnWidth - visualWidth))

                print("\(dimStart)\(iconPart)\(item.name)\(dimEnd)\(padding)", terminator: "")

                column += 1
                if column >= numColumns {
                    print("")  // newline
                    column = 0
                }
            }

            // Final newline if we didn't just print one
            if column > 0 {
                print("")
            }
            return
        }

        // Long format (-l): detailed listing with type, creator, size, dates, icons
        let useLargeIcons = iconSize == .large

        // Check Kitty support once (for custom icons from resource forks)
        let kittySupported = KittyGraphics.isSupported()

        // First pass: calculate column widths and collect items
        var maxSizeWidth = 4  // minimum for "Size" header
        var formattedItems: [FormattedItem] = []

        for item in sorted {
            let typeStr: String
            let creatorStr: String
            let sizeStr: String

            if item.isDirectory {
                typeStr = "<dir>"
                creatorStr = ""
                sizeStr = "-"
            } else {
                if let finderInfo = item.finderInfo {
                    typeStr = finderInfo.fileType.stringValue
                    creatorStr = finderInfo.creator.stringValue
                } else {
                    typeStr = "????"
                    creatorStr = "????"
                }
                // Show resource fork size if non-zero
                if item.resourceForkLength > 0 {
                    sizeStr = "\(formatSize(item.dataForkLength))+\(formatSize(item.resourceForkLength))"
                } else {
                    sizeStr = formatSize(item.dataForkLength)
                }
            }

            let createdStr = item.creationDate.map { formatDateCompact($0) } ?? "-"
            let modifiedStr = item.modificationDate.map { formatDateCompact($0) } ?? "-"

            // Get icon (Nerd Font fallback)
            let iconStr = IconDisplay.getFallbackIcon(for: item)

            // Check if file is invisible (only relevant when showAll=true)
            let isInvisible = item.attributes.contains(.invisible) ||
                (item.finderInfo?.finderFlags.contains(.isInvisible) ?? false)

            maxSizeWidth = max(maxSizeWidth, sizeStr.count)
            formattedItems.append(FormattedItem(
                type: typeStr,
                creator: creatorStr,
                size: sizeStr,
                created: createdStr,
                modified: modifiedStr,
                name: item.name,
                icon: iconStr,
                isInvisible: isInvisible
            ))
        }

        // Fetch custom icons for files/folders that have them (in parallel)
        // Only attempt Kitty graphics if terminal supports it
        if kittySupported, let volumeID = state.currentVolumeID {
            await IconDisplay.fetchAndRenderIcons(
                items: sorted,
                formattedItems: &formattedItems,
                client: state.afpClient,
                volumeID: volumeID,
                directoryID: listingDirectoryID,  // Use the directory we actually enumerated
                useLargeIcons: useLargeIcons
            )
        }

        // Print header with dynamic size column width
        // Icon column (before Name): small = 3 chars (2 icon + 1 space), large = 5 chars (4 icon + 1 space)
        let iconColWidth = useLargeIcons ? 5 : 3
        let iconHeader = String(repeating: " ", count: iconColWidth)
        let sizeHeader = "Size".leftPadding(toLength: maxSizeWidth, withPad: " ")
        let sizeDashes = String(repeating: "-", count: 4).leftPadding(toLength: maxSizeWidth, withPad: " ")
        print("Type     Creator  \(sizeHeader)  Created           Modified          \(iconHeader)Name")
        print("----     -------  \(sizeDashes)  -------           --------          \(iconHeader)----")

        // Second pass: print items
        for item in formattedItems {
            // Kitty graphics: small = 2 cols, large = 4 cols
            // Nerd Font icons are ~1-2 cols
            // Add spaces to reach iconColWidth
            let iconPart: String
            if item.icon.hasPrefix("\u{1b}_G") {
                // Kitty graphics - add single space after
                iconPart = "\(item.icon) "
            } else {
                // Nerd Font icon - pad to column width (icon + spaces)
                let padding = String(repeating: " ", count: iconColWidth - 1)
                iconPart = "\(item.icon)\(padding)"
            }
            let typePad = item.type.padding(toLength: 8, withPad: " ", startingAt: 0)
            let creatorPad = item.creator.padding(toLength: 8, withPad: " ", startingAt: 0)
            let sizePad = item.size.leftPadding(toLength: maxSizeWidth, withPad: " ")
            let createdPad = item.created.padding(toLength: 16, withPad: " ", startingAt: 0)
            let modifiedPad = item.modified.padding(toLength: 16, withPad: " ", startingAt: 0)

            // Dim invisible files when shown with -a
            let dimStart = item.isInvisible ? TerminalProgress.colorDim : ""
            let dimEnd = item.isInvisible ? TerminalProgress.colorReset : ""
            print("\(dimStart)\(typePad) \(creatorPad) \(sizePad)  \(createdPad)  \(modifiedPad)  \(iconPart)\(item.name)\(dimEnd)")

            // Add blank line after each row for large icons (2x2 takes 2 rows)
            if useLargeIcons {
                print("")
            }
        }
    }

    // MARK: - cd

    static func cd(state: CLIState, path: String) async throws {
        try await state.changeDirectory(path)
    }

    // MARK: - cat

    static func cat(state: CLIState, path: String) async throws {
        let result = try await state.downloadFile(path)

        // Print file contents as text
        if let text = String(data: result.data, encoding: .utf8) {
            print(text, terminator: text.hasSuffix("\n") ? "" : "\n")
        } else if let text = String(data: result.data, encoding: .macOSRoman) {
            // Try MacRoman encoding for Classic Mac files
            print(text, terminator: text.hasSuffix("\n") ? "" : "\n")
        } else {
            print("(binary file, \(result.data.count) bytes)")
        }
    }

    // MARK: - get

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

    static func get(state: CLIState, remotePath: String, localPath: String?) async throws {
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
    private static func getSingleFile(state: CLIState, remotePath: String, localPath: String) async throws {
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
            let rsrcInfo = result.resourceFork.isEmpty ? "" : " +\(formatSize(Int64(result.resourceFork.count))) rsrc"
            if let tc = typeCreator {
                print("Downloaded: \(fileName) (\(tc)) [\(formatSize(Int64(result.data.count)))\(rsrcInfo)]")
            } else {
                print("Downloaded: \(fileName) [\(formatSize(Int64(result.data.count)))\(rsrcInfo)]")
            }
        }
    }

    /// Download a directory using scan-then-download approach
    private static func getDirectoryWithScan(state: CLIState, remotePath: String, localPath: String) async throws {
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
            print("Found \(scan.fileCount) files (\(formatSize(scan.totalBytes)))")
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
                    let rsrcInfo = result.resourceFork.isEmpty ? "" : " +\(formatSize(Int64(result.resourceFork.count))) rsrc"
                    if let tc = typeCreator {
                        print("  \(file.relativePath) (\(tc)) [\(formatSize(Int64(result.data.count)))\(rsrcInfo)]")
                    } else {
                        print("  \(file.relativePath) [\(formatSize(Int64(result.data.count)))\(rsrcInfo)]")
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
            print("Downloaded \(downloadedFiles) files, \(scan.dirCount) directories (\(formatSize(downloadedBytes))) in \(String(format: "%.1fs", duration))")
            if totalErrors > 0 {
                print("\(totalErrors) item(s) failed")
            }
        }
    }

    /// Recursively scan a directory tree to build file list
    private static func scanDirectory(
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
    private static func writeDownloadedFile(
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

    // MARK: - put

    static func put(state: CLIState, localPath: String, remotePath: String?) async throws {
        let url = URL(fileURLWithPath: localPath)
        // Convert local filename to Mac: replace : with / (macOS swaps these)
        let remoteName = url.lastPathComponent.replacingOccurrences(of: ":", with: "/")
        let targetName = remotePath ?? remoteName

        // Validate file exists
        guard FileManager.default.fileExists(atPath: localPath) else {
            throw CLIError.fileNotFound(localPath)
        }

        // Read data fork
        let data = try Data(contentsOf: url)

        // Read resource fork (macOS stores at path/..namedfork/rsrc)
        let rsrcPath = localPath + "/..namedfork/rsrc"
        let resourceFork = (try? Data(contentsOf: URL(fileURLWithPath: rsrcPath))) ?? Data()

        // Get FinderInfo from xattr or infer from extension
        var finderInfo = MetadataPreserver.getFinderInfo(at: url.path)

        if finderInfo == nil {
            // Infer type/creator from extension, or use TEXT/ttxt as default
            var info = FinderInfo()
            let ext = url.pathExtension
            if !ext.isEmpty {
                info.fileType = FourCharCode.fromExtension(ext)
            } else {
                info.fileType = FourCharCode.text  // Default to TEXT for unknown files
            }
            info.creator = FourCharCode.simpleText
            finderInfo = info
        }

        // Check if we should show progress (interactive mode + large file)
        let totalSize = Int64(data.count + resourceFork.count)
        let isInteractive = isatty(STDOUT_FILENO) != 0
        let showProgress = isInteractive && totalSize >= TerminalProgress.progressBarThreshold

        if showProgress {
            try await state.uploadFileWithProgress(
                localPath,
                remoteName: targetName,
                data: data,
                resourceFork: resourceFork,
                finderInfo: finderInfo
            ) { current, total, isResourceFork in
                TerminalProgress.showUploadProgress(
                    name: targetName,
                    current: current,
                    total: total,
                    isResourceFork: isResourceFork
                )
            }
        } else {
            if isInteractive {
                TerminalProgress.showUploadStart(name: targetName)
            } else {
                print("Uploading: \(localPath)")
            }
            try await state.uploadFile(
                localPath,
                remoteName: targetName,
                data: data,
                resourceFork: resourceFork,
                finderInfo: finderInfo
            )
        }

        // Show completion
        let typeCreator = finderInfo.map { "\($0.fileType.stringValue)/\($0.creator.stringValue)" }
        if isInteractive {
            TerminalProgress.showUploadComplete(
                name: targetName,
                typeCreator: typeCreator,
                dataSize: Int64(data.count),
                rsrcSize: Int64(resourceFork.count)
            )
        } else {
            let rsrcInfo = resourceFork.isEmpty ? "" : " +\(formatSize(Int64(resourceFork.count))) rsrc"
            if let tc = typeCreator {
                print("Uploaded: \(targetName) (\(tc)) [\(formatSize(Int64(data.count)))\(rsrcInfo)]")
            } else {
                print("Uploaded: \(targetName) [\(formatSize(Int64(data.count)))\(rsrcInfo)]")
            }
        }
    }

    // MARK: - rm

    static func rm(state: CLIState, path: String) async throws {
        try await state.deleteFile(path)
        print("Deleted: \(path)")
    }

    // MARK: - mkdir

    static func mkdir(state: CLIState, name: String) async throws {
        try await state.createDirectory(name)
        print("Created: \(name)")
    }

    // MARK: - mv

    static func mv(state: CLIState, oldName: String, newName: String) async throws {
        try await state.renameFile(oldName, to: newName)
        print("Renamed: \(oldName) -> \(newName)")
    }

    // MARK: - settype

    static func settype(state: CLIState, path: String, type: String, creator: String) async throws {
        try await state.setFileType(path, type: type, creator: creator)
        print("Set type/creator: \(path) -> \(type)/\(creator)")
    }

    // MARK: - detecttype (remote)

    static func detecttype(state: CLIState, path: String, apply: Bool) async throws {
        let data = try await state.readFileHead(path, length: 1024)

        guard let result = FileTypeDetector.detect(data: data, filename: path) else {
            print("Unknown file type (no signature match)")
            return
        }

        print("Detected: \(result.displayString)")

        if apply {
            try await state.setFileType(path, type: result.type, creator: result.creator)
            print("Applied to: \(path)")
        }
    }

    // MARK: - ldetecttype (local)

    static func ldetecttype(path: String, apply: Bool) throws {
        let url = URL(fileURLWithPath: path)

        guard FileManager.default.fileExists(atPath: path) else {
            throw CLIError.fileNotFound(path)
        }

        guard let handle = try? FileHandle(forReadingFrom: url) else {
            throw CLIError.fileNotFound(path)
        }
        defer { try? handle.close() }

        let data = handle.readData(ofLength: 1024)

        guard let result = FileTypeDetector.detect(data: data, filename: url.lastPathComponent) else {
            print("Unknown file type (no signature match)")
            return
        }

        print("Detected: \(result.displayString)")

        if apply {
            var finderInfo = FinderInfo()
            finderInfo.fileType = FourCharCode(result.type)
            finderInfo.creator = FourCharCode(result.creator)
            MetadataPreserver.setFinderInfo(finderInfo, at: path)
            print("Applied xattr to: \(path)")
        }
    }

    // MARK: - size

    /// Size statistics for a file or directory
    private struct SizeStats {
        var fileCount: Int = 0
        var dirCount: Int = 0
        var dataBytes: Int64 = 0
        var rsrcBytes: Int64 = 0
        var totalBytes: Int64 { dataBytes + rsrcBytes }
    }

    static func size(state: CLIState, path: String) async throws {
        // Strip trailing slash (added by tab completion for directories)
        let cleanPath = path.hasSuffix("/") ? String(path.dropLast()) : path

        // Handle "." as current directory
        if cleanPath == "." {
            // Calculate size of current directory
            let displayPath = state.currentPath.isEmpty ? "/" : state.currentPath
            print("Calculating size of \(displayPath)...")

            var stats = SizeStats()
            // List current directory and calculate sizes
            let result = try await state.listDirectory()
            for item in result.items {
                if item.isDirectory {
                    do {
                        try await calculateDirectorySize(state: state, path: item.name, stats: &stats)
                    } catch {
                        print("  (skipped: \(item.name))")
                    }
                } else {
                    stats.fileCount += 1
                    stats.dataBytes += item.dataForkLength
                    stats.rsrcBytes += item.resourceForkLength
                }
            }

            print("")
            print("  Files:         \(stats.fileCount)")
            print("  Directories:   \(stats.dirCount)")
            print("  Data forks:    \(formatSize(stats.dataBytes))")
            print("  Resource forks: \(formatSize(stats.rsrcBytes))")
            print("  Total:         \(formatSize(stats.totalBytes))")
            return
        }

        let info = try await state.getFileInfo(cleanPath)

        if info.isDirectory {
            // Recursive directory size
            print("Calculating size of \(cleanPath)/...")

            var stats = SizeStats()
            try await calculateDirectorySize(state: state, path: cleanPath, stats: &stats)

            print("")
            print("  Files:         \(stats.fileCount)")
            print("  Directories:   \(stats.dirCount)")
            print("  Data forks:    \(formatSize(stats.dataBytes))")
            print("  Resource forks: \(formatSize(stats.rsrcBytes))")
            print("  Total:         \(formatSize(stats.totalBytes))")
        } else {
            // Single file info
            let dataSize = info.dataForkLength
            let rsrcSize = info.resourceForkLength

            print("  Name:          \(info.name)")
            if let finderInfo = info.finderInfo {
                print("  Type/Creator:  \(finderInfo.fileType.stringValue)/\(finderInfo.creator.stringValue)")
            }
            print("  Data fork:     \(formatSize(dataSize))")
            print("  Resource fork: \(formatSize(rsrcSize))")
            print("  Total:         \(formatSize(dataSize + rsrcSize))")
        }
    }

    private static func calculateDirectorySize(
        state: CLIState,
        path: String,
        stats: inout SizeStats
    ) async throws {
        // Navigate into directory
        try await state.changeDirectory(path)
        stats.dirCount += 1

        do {
            let result = try await state.listDirectory()

            for item in result.items {
                if item.isDirectory {
                    do {
                        try await calculateDirectorySize(
                            state: state,
                            path: item.name,
                            stats: &stats
                        )
                    } catch {
                        // Skip inaccessible directories
                        print("  (skipped: \(item.name))")
                    }
                } else {
                    stats.fileCount += 1
                    stats.dataBytes += item.dataForkLength
                    stats.rsrcBytes += item.resourceForkLength
                }
            }

            // Navigate back up
            try await state.changeDirectory("..")
        } catch {
            // Ensure we navigate back up even on error
            try? await state.changeDirectory("..")
            throw error
        }
    }

    // MARK: - resdump (debug)

    /// Dump resource fork structure for debugging
    /// Usage: resdump <path> [type] [id]
    /// Examples:
    ///   resdump "MacWeb 2.0c"           - list ALL resources
    ///   resdump "MacWeb 2.0c" clut      - list all clut resources
    ///   resdump "MacWeb 2.0c" clut 129  - hex dump clut ID 129
    static func resdump(state: CLIState, path: String, filterType: String? = nil, filterID: Int16? = nil) async throws {
        // Read header
        let headerData = try await state.readResourceForkRange(path, offset: 0, length: 16)
        guard let header = ResourceFork.Header.parse(headerData) else {
            print("Failed to parse resource fork header")
            return
        }

        print("Resource Fork Header:")
        print("  Data offset:  \(header.dataOffset)")
        print("  Map offset:   \(header.mapOffset)")
        print("  Data length:  \(header.dataLength)")
        print("  Map length:   \(header.mapLength)")
        print("")

        // Read map
        let mapData = try await state.readResourceForkRange(
            path,
            offset: Int32(header.mapOffset),
            length: Int32(header.mapLength)
        )

        // Build type filter: nil means all types, otherwise filter to specific type
        let typeFilter: [Utilities.FourCharCode]?
        if let filterType = filterType {
            typeFilter = [Utilities.FourCharCode(filterType)]
        } else {
            typeFilter = nil  // Get ALL resource types
        }

        let locations = ResourceFork.findResourceLocations(
            header: header,
            mapData: mapData,
            types: typeFilter,
            ids: nil  // Get ALL IDs (we filter below for hex dump)
        )

        // Group by type for display
        var byType: [String: [ResourceFork.ResourceLocation]] = [:]
        for loc in locations {
            let typeStr = loc.type.stringValue
            byType[typeStr, default: []].append(loc)
        }

        // Sort type names for consistent output
        let sortedTypes = byType.keys.sorted()

        print("Resources Found: \(locations.count)")
        for typeStr in sortedTypes {
            guard let typeLocations = byType[typeStr] else { continue }
            print("")
            print("  \(typeStr) (\(typeLocations.count) resources):")

            for loc in typeLocations {
                // Read length + data
                let rawData = try await state.readResourceForkRange(
                    path,
                    offset: Int32(loc.dataOffset),
                    length: min(1028, 4 + 1024)  // 4 byte length + up to 1024 bytes of data
                )
                let length = rawData.count >= 4 ? Int(rawData.readBigEndianUInt32(at: 0)) : 0
                print("    ID \(loc.id): offset=\(loc.dataOffset), length=\(length)")

                // Hex dump if specific type AND id are provided (or just type with no id)
                let shouldDump = filterType != nil && (filterID == nil || loc.id == filterID)
                if shouldDump && length > 0 {
                    // Read full resource data if larger than initial read
                    let fullRawData: Data
                    if length > 1024 {
                        fullRawData = try await state.readResourceForkRange(
                            path,
                            offset: Int32(loc.dataOffset),
                            length: Int32(4 + length)
                        )
                    } else {
                        fullRawData = rawData
                    }

                    if fullRawData.count >= 4 + length {
                        let resourceData = fullRawData.subdata(in: 4..<(4 + length))
                        print("      Hex dump (\(length) bytes):")
                        hexDump(resourceData, indent: "      ")
                    }
                }
            }
        }
    }

    /// Print hex dump of data
    private static func hexDump(_ data: Data, indent: String = "") {
        let bytesPerLine = 16
        for lineStart in stride(from: 0, to: data.count, by: bytesPerLine) {
            let lineEnd = min(lineStart + bytesPerLine, data.count)
            let lineData = data[lineStart..<lineEnd]

            // Offset
            var line = String(format: "%@%04x: ", indent, lineStart)

            // Hex bytes
            for (i, byte) in lineData.enumerated() {
                line += String(format: "%02x ", byte)
                if i == 7 { line += " " }  // Extra space in middle
            }

            // Padding for incomplete lines
            let missing = bytesPerLine - lineData.count
            for i in 0..<missing {
                line += "   "
                if lineData.count + i == 7 { line += " " }
            }

            // ASCII representation
            line += " |"
            for byte in lineData {
                if byte >= 0x20 && byte < 0x7F {
                    line += String(UnicodeScalar(byte))
                } else {
                    line += "."
                }
            }
            line += "|"

            print(line)
        }
    }

    // MARK: - stat

    static func stat(state: CLIState) async throws {
        let info = try await state.getVolumeStats()

        print("Volume Statistics:")
        print("  Name:          \(state.volumeName)")
        print("  Total:         \(formatSize(Int64(info.totalBytes)))")
        print("  Free:          \(formatSize(Int64(info.freeBytes)))")
        print("  Used:          \(formatSize(Int64(info.totalBytes - info.freeBytes)))")

        if info.totalBytes > 0 {
            let usedPercent = Double(info.totalBytes - info.freeBytes) / Double(info.totalBytes) * 100
            print("  Usage:         \(String(format: "%.1f", usedPercent))%")
        }

        if info.blockSize > 0 {
            print("  Block size:    \(info.blockSize) bytes")
        }
        if let created = info.creationDate {
            print("  Created:       \(formatDate(created))")
        }
        if let modified = info.modificationDate {
            print("  Modified:      \(formatDate(modified))")
        }

        // Show attributes
        var attrs: [String] = []
        if info.attributes.contains(.readOnly) { attrs.append("read-only") }
        if info.attributes.contains(.hasVolumePassword) { attrs.append("password-protected") }
        if info.attributes.contains(.supportsFileIDs) { attrs.append("file-ids") }
        if info.attributes.contains(.supportsCatSearch) { attrs.append("cat-search") }
        if info.attributes.contains(.supportsBlankAccessPrivs) { attrs.append("blank-privs") }
        if !attrs.isEmpty {
            print("  Attributes:    \(attrs.joined(separator: ", "))")
        }
    }

    // MARK: - Helpers

    /// Get terminal width, defaulting to 80 if not available
    private static func getTerminalWidth() -> Int {
        var ws = winsize()
        if ioctl(STDOUT_FILENO, TIOCGWINSZ, &ws) == 0 && ws.ws_col > 0 {
            return Int(ws.ws_col)
        }
        // Fallback to COLUMNS environment variable or default
        if let columns = ProcessInfo.processInfo.environment["COLUMNS"],
           let width = Int(columns), width > 0 {
            return width
        }
        return 80
    }

    private static func formatSize(_ bytes: Int64) -> String {
        if bytes < 1024 {
            return "\(bytes)"
        } else if bytes < 1024 * 1024 {
            return String(format: "%.1fK", Double(bytes) / 1024)
        } else if bytes < 1024 * 1024 * 1024 {
            return String(format: "%.1fM", Double(bytes) / (1024 * 1024))
        } else {
            return String(format: "%.1fG", Double(bytes) / (1024 * 1024 * 1024))
        }
    }

    private static func formatDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    private static func formatDateCompact(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }

    // MARK: - dtdb (Desktop DB query)

    /// Query Desktop DB for icon information
    /// Usage: dtdb [creator] [type]
    /// Examples:
    ///   dtdb                 - show summary of Desktop DB
    ///   dtdb ttxt            - show all types for creator 'ttxt'
    ///   dtdb ttxt TEXT       - show icons for ttxt/TEXT
    static func dtdb(state: CLIState, creator: String?, type: String?) async throws {
        // Download Desktop DB
        print("Reading Desktop DB...")

        let tempPath = "/tmp/Desktop_DB_\(ProcessInfo.processInfo.processIdentifier)"
        defer { try? FileManager.default.removeItem(atPath: tempPath) }

        try await get(state: state, remotePath: "Desktop DB", localPath: tempPath)

        guard let data = FileManager.default.contents(atPath: tempPath) else {
            print("Failed to read Desktop DB")
            return
        }

        guard let db = DesktopDB.parse(data) else {
            print("Failed to parse Desktop DB")
            return
        }

        print("Parsed \(db.count) icon records")
        print("")

        if let creatorStr = creator {
            // Filter by creator
            let creatorCode = Utilities.FourCharCode(creatorStr)
            let records = db.records(forCreator: creatorCode)

            if records.isEmpty {
                print("No records found for creator '\(creatorStr)'")
                return
            }

            if let typeStr = type {
                // Show specific creator/type
                let typeCode = Utilities.FourCharCode(typeStr)
                let filtered = records.filter { $0.fileType == typeCode }

                if filtered.isEmpty {
                    print("No records found for \(creatorStr)/\(typeStr)")
                    return
                }

                print("Icons for \(creatorStr)/\(typeStr):")
                for record in filtered.sorted(by: { $0.iconType.rawValue < $1.iconType.rawValue }) {
                    let typeName = record.iconType.resourceType
                    print("  \(typeName): offset=0x\(String(format: "%08x", record.dataOffset)), size=\(record.dataSize)")
                }
            } else {
                // Show all types for this creator
                var typesSeen: Set<String> = []
                var types: [(type: Utilities.FourCharCode, icons: [DesktopDB.IconType])] = []

                for record in records {
                    let key = record.fileType.stringValue
                    if !typesSeen.contains(key) {
                        typesSeen.insert(key)
                        let icons = records.filter { $0.fileType == record.fileType }.map { $0.iconType }
                        types.append((record.fileType, icons))
                    }
                }

                print("Types for creator '\(creatorStr)': \(types.count)")
                for (typeCode, icons) in types.sorted(by: { $0.type.stringValue < $1.type.stringValue }) {
                    let iconList = icons.map { $0.resourceType }.joined(separator: ", ")
                    print("  \(typeCode.stringValue): \(iconList)")
                }
            }
        } else {
            // Show summary - top creators by number of types
            var creatorCounts: [Utilities.FourCharCode: Set<String>] = [:]
            for creator in db.creators {
                let types = Set(db.records(forCreator: creator).map { $0.fileType.stringValue })
                creatorCounts[creator] = types
            }

            let sorted = creatorCounts.sorted { $0.value.count > $1.value.count }
            print("Top creators by type count:")
            for (creator, types) in sorted.prefix(20) {
                print("  \(creator.stringValue): \(types.count) types")
            }
            print("")
            print("Total creators: \(db.creators.count)")
        }
    }
}

// MARK: - String Extension

extension String {
    func leftPadding(toLength length: Int, withPad pad: String) -> String {
        let toPad = length - self.count
        if toPad <= 0 {
            return self
        }
        return String(repeating: pad, count: toPad) + self
    }
}
