// CLICommands.swift
// ClassicShareCLI
//
// Command implementations for AFP CLI client

import Foundation
import AFPProtocol
import Utilities

enum CLICommands {

    // MARK: - ls

    /// Formatted item data for display
    private struct FormattedItem {
        let type: String
        let creator: String
        let size: String
        let created: String
        let modified: String
        let name: String
        let icon: String  // Icon string (Kitty escape sequence or Nerd Font character)
    }

    static func ls(state: CLIState, path: String?, iconSize: InternalCommands.IconSize? = nil) async throws {
        let items = try await state.listDirectory(path: path)

        if items.isEmpty {
            print("(empty directory)")
            return
        }

        // Sort: directories first, then by name
        let sorted = items.sorted { a, b in
            if a.isDirectory != b.isDirectory {
                return a.isDirectory
            }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }

        let showIcons = iconSize != nil
        let useLargeIcons = iconSize == .large

        // Check Kitty support once (only for custom icons from resource forks)
        let kittySupported = showIcons && KittyGraphics.isSupported()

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

            // Get icon if requested (Nerd Font fallback)
            var iconStr = ""
            if showIcons {
                iconStr = getIconForItem(
                    item,
                    state: state,
                    kittySupported: kittySupported
                )
            }

            maxSizeWidth = max(maxSizeWidth, sizeStr.count)
            formattedItems.append(FormattedItem(
                type: typeStr,
                creator: creatorStr,
                size: sizeStr,
                created: createdStr,
                modified: modifiedStr,
                name: item.name,
                icon: iconStr
            ))
        }

        // Fetch custom icons for files that have them (in parallel)
        // Only attempt Kitty graphics if terminal supports it
        if showIcons && kittySupported {
            await fetchCustomIcons(
                items: sorted,
                formattedItems: &formattedItems,
                state: state,
                useLargeIcons: useLargeIcons
            )
        }


        // Print header with dynamic size column width
        // Icon column (before Name): small = 4 chars (2 icon + 2 space), large = 6 chars (4 icon + 2 space)
        let iconColWidth = useLargeIcons ? 6 : 4
        let iconHeader = showIcons ? String(repeating: " ", count: iconColWidth) : ""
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
            if showIcons {
                if item.icon.hasPrefix("\u{1b}_G") {
                    // Kitty graphics - add spaces to reach column width
                    iconPart = "\(item.icon)  "
                } else {
                    // Nerd Font icon - pad to column width (icon + spaces)
                    let padding = String(repeating: " ", count: iconColWidth - 1)
                    iconPart = "\(item.icon)\(padding)"
                }
            } else {
                iconPart = ""
            }
            let typePad = item.type.padding(toLength: 8, withPad: " ", startingAt: 0)
            let creatorPad = item.creator.padding(toLength: 8, withPad: " ", startingAt: 0)
            let sizePad = item.size.leftPadding(toLength: maxSizeWidth, withPad: " ")
            let createdPad = item.created.padding(toLength: 16, withPad: " ", startingAt: 0)
            let modifiedPad = item.modified.padding(toLength: 16, withPad: " ", startingAt: 0)
            print("\(typePad) \(creatorPad) \(sizePad)  \(createdPad)  \(modifiedPad)  \(iconPart)\(item.name)")

            // Add blank line after each row for large icons (2x2 takes 2 rows)
            if useLargeIcons {
                print("")
            }
        }
    }

    /// Get icon for an item (Nerd Font fallback)
    private static func getIconForItem(
        _ item: AFPFileInfo,
        state: CLIState,
        kittySupported: Bool
    ) -> String {
        // Use Nerd Font icon as default/fallback
        return NerdFontIcons.iconFor(
            type: item.finderInfo?.fileType,
            creator: item.finderInfo?.creator,
            isDirectory: item.isDirectory
        )
    }

    /// Fetch custom icons for files and folders that have them
    private static func fetchCustomIcons(
        items: [AFPFileInfo],
        formattedItems: inout [FormattedItem],
        state: CLIState,
        useLargeIcons: Bool
    ) async {
        // Find items that might have custom icons:
        // - Files with hasCustomIcon flag (custom icon in file's resource fork)
        // - Applications (APPL type - have built-in icons in resource fork)
        // - Folders with hasCustomIcon flag (custom icon in folder's Icon\r file)
        var iconCandidates: [(index: Int, name: String, isFolder: Bool)] = []

        for (index, item) in items.enumerated() {
            if item.isDirectory {
                // Folders: check for hasCustomIcon flag
                // The icon is stored in a hidden "Icon\r" file inside the folder
                if let finderInfo = item.finderInfo,
                   finderInfo.finderFlags.contains(.hasCustomIcon) {
                    iconCandidates.append((index: index, name: item.name, isFolder: true))
                }
            } else {
                // Files: check for hasCustomIcon or APPL type
                guard let finderInfo = item.finderInfo,
                      item.resourceForkLength > 64 else {
                    continue
                }

                let hasCustomIcon = finderInfo.finderFlags.contains(.hasCustomIcon)
                let isApp = finderInfo.fileType.stringValue == "APPL"

                if hasCustomIcon || isApp {
                    iconCandidates.append((index: index, name: item.name, isFolder: false))
                }
            }
        }

        // Skip if no candidates
        guard !iconCandidates.isEmpty else {
            return
        }

        // Spawn all icon fetches - ASPClient serializes commands internally for AppleTalk
        await withTaskGroup(of: (Int, String?).self) { group in
            for candidate in iconCandidates {
                group.addTask {
                    let iconStr: String?
                    if candidate.isFolder {
                        iconStr = await fetchFolderIcon(
                            folderName: candidate.name,
                            state: state,
                            useLargeIcons: useLargeIcons
                        )
                    } else {
                        iconStr = await fetchCustomIcon(
                            name: candidate.name,
                            state: state,
                            useLargeIcons: useLargeIcons
                        )
                    }
                    return (candidate.index, iconStr)
                }
            }

            for await (index, iconStr) in group {
                if let icon = iconStr {
                    formattedItems[index] = FormattedItem(
                        type: formattedItems[index].type,
                        creator: formattedItems[index].creator,
                        size: formattedItems[index].size,
                        created: formattedItems[index].created,
                        modified: formattedItems[index].modified,
                        name: formattedItems[index].name,
                        icon: icon
                    )
                }
            }
        }
    }

    /// Fetch and render a custom icon for a single file
    private static func fetchCustomIcon(
        name: String,
        state: CLIState,
        useLargeIcons: Bool
    ) async -> String? {
        do {
            // Determine icon type preference
            let iconTypes: [Utilities.FourCharCode]
            if useLargeIcons {
                iconTypes = [Utilities.FourCharCode("ICN#"), Utilities.FourCharCode("ics#")]
            } else {
                iconTypes = [Utilities.FourCharCode("ics#"), Utilities.FourCharCode("ICN#")]
            }

            // Fetch icon from resource fork
            guard let result = try await state.fetchIconFromResourceFork(
                name,
                iconTypes: iconTypes,
                useLargeIcons: useLargeIcons
            ) else {
                return nil
            }

            // Parse the icon
            guard let icon = MacIconParser.parseIcon(data: result.data, type: result.type) else {
                return nil
            }

            // Use raw RGBA encoding (much faster than PNG conversion)
            if useLargeIcons {
                return KittyGraphics.encodeRGBALargeIconInline(rgba: icon.rgba, width: icon.width, height: icon.height)
            } else {
                return KittyGraphics.encodeRGBAIconInline(rgba: icon.rgba, width: icon.width, height: icon.height)
            }
        } catch {
            // Silently fail - we'll use the Nerd Font fallback
            return nil
        }
    }

    /// Fetch and render a custom icon for a folder
    /// Folder icons are stored in a hidden "Icon\r" file inside the folder
    private static func fetchFolderIcon(
        folderName: String,
        state: CLIState,
        useLargeIcons: Bool
    ) async -> String? {
        do {
            // Determine icon type preference
            let iconTypes: [Utilities.FourCharCode]
            if useLargeIcons {
                iconTypes = [Utilities.FourCharCode("ICN#"), Utilities.FourCharCode("ics#")]
            } else {
                iconTypes = [Utilities.FourCharCode("ics#"), Utilities.FourCharCode("ICN#")]
            }

            // Fetch icon from the Icon\r file's resource fork inside the folder
            guard let result = try await state.fetchFolderIcon(
                folderName: folderName,
                iconTypes: iconTypes,
                useLargeIcons: useLargeIcons
            ) else {
                return nil
            }

            // Parse the icon
            guard let icon = MacIconParser.parseIcon(data: result.data, type: result.type) else {
                return nil
            }

            // Use raw RGBA encoding (much faster than PNG conversion)
            if useLargeIcons {
                return KittyGraphics.encodeRGBALargeIconInline(rgba: icon.rgba, width: icon.width, height: icon.height)
            } else {
                return KittyGraphics.encodeRGBAIconInline(rgba: icon.rgba, width: icon.width, height: icon.height)
            }
        } catch {
            // Silently fail - we'll use the Nerd Font fallback
            return nil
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
            let contents = try await state.listDirectory()

            for item in contents {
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
            let contents = try await state.listDirectory()
            for item in contents {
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
            let contents = try await state.listDirectory()

            for item in contents {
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
    static func resdump(state: CLIState, path: String) async throws {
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

        // Find ALL icon resources (no ID filter)
        let iconTypes = [
            FourCharCode("ics#"), FourCharCode("ics4"), FourCharCode("ics8"),
            FourCharCode("ICN#"), FourCharCode("icl4"), FourCharCode("icl8"),
            FourCharCode("icns")
        ]

        let locations = ResourceFork.findResourceLocations(
            header: header,
            mapData: mapData,
            types: iconTypes,
            ids: nil  // Get ALL IDs
        )

        print("Icon Resources Found: \(locations.count)")
        for loc in locations {
            // Read length
            let lengthData = try await state.readResourceForkRange(
                path,
                offset: Int32(loc.dataOffset),
                length: 4
            )
            let length = lengthData.count >= 4 ? Int(lengthData.readBigEndianUInt32(at: 0)) : 0
            print("  \(loc.type.stringValue) ID \(loc.id): offset=\(loc.dataOffset), length=\(length)")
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
