// BrowserSession.swift
// AfterTalkGUI
//
// Per-volume session state for the file browser

import Darwin
import Foundation
import SwiftImGui
import AFPProtocol
import Utilities

/// Sort column for the file browser
enum SortColumn: Int {
    case name = 0
    case size = 1
    case kind = 2
    case date = 3
}

/// View mode for the file browser
enum ViewMode {
    case icon
    case list
}

/// Manages state for one open volume/folder browser window
@MainActor
final class BrowserSession: Identifiable {
    let id = UUID()
    let client: AFPClient
    let volumeID: UInt16
    let volumeName: String
    let serverName: String

    @State var currentDirectoryID: UInt32 = 2  // Root
    @State var pathComponents: [String] = []
    @State var items: [AFPFileInfo] = []
    @State var isLoading: Bool = false
    @State var error: String = ""
    @State var selectedIndices: Set<Int> = []
    @State var sortColumn: SortColumn = .name
    @State var sortAscending: Bool = true
    @State var volumeInfo: AFPVolumeInfo?
    @State var isOpen: Bool = true
    @State var showInvisibleFiles: Bool = false
    @State var viewMode: ViewMode = .icon

    /// FinderInfo of the directory being browsed (DInfo/DXInfo).
    /// Contains window rect, view mode, and scroll position from Classic Mac Finder.
    var directoryFinderInfo: FinderInfo?

    /// Whether the initial window position has been applied from directoryFinderInfo
    var windowPositionApplied: Bool = false

    /// Last known window rect (for change detection)
    var lastWindowRect: (top: Int16, left: Int16, bottom: Int16, right: Int16)?
    /// Pending save task (debounced)
    var windowRectSaveTask: Task<Void, Never>?

    // Navigation history for "back"
    var directoryStack: [(directoryID: UInt32, pathComponents: [String])] = []

    /// Screen-space center positions of each icon cell (set during icon view render)
    var iconCenters: [ImVec2] = []

    /// Icon drag state
    var draggingIndex: Int = -1
    var dragOffset: ImVec2 = ImVec2(0, 0)
    /// Mouse-down tracking for drag initiation
    var mouseDownIndex: Int = -1
    var mouseDownPos: ImVec2 = ImVec2(0, 0)
    /// Local position overrides during drag (index → position in child-local coords)
    var iconPositionOverrides: [Int: ImVec2] = [:]

    /// Marquee (rubber band) selection state
    var marqueeActive: Bool = false
    var marqueeMouseDown: Bool = false
    var marqueeStart: ImVec2 = ImVec2(0, 0)
    var preMarqueeSelection: Set<Int> = []

    var windowTitle: String {
        if pathComponents.isEmpty {
            return volumeName
        }
        return pathComponents.last ?? volumeName
    }

    var currentPath: String {
        if pathComponents.isEmpty {
            return "/\(volumeName)"
        }
        return "/\(volumeName)/\(pathComponents.joined(separator: "/"))"
    }

    var canGoBack: Bool {
        !directoryStack.isEmpty
    }

    /// Icon texture cache for this volume
    lazy var iconCache = IconTextureCache(client: client, volumeID: volumeID)

    init(client: AFPClient, volumeID: UInt16, volumeName: String, serverName: String) {
        self.client = client
        self.volumeID = volumeID
        self.volumeName = volumeName
        self.serverName = serverName
    }

    func loadDirectory() async throws {
        isLoading = true
        error = ""
        iconCache.currentDirectoryID = currentDirectoryID
        do {
            let contents = try await client.enumerate(
                volumeID: volumeID,
                directoryID: currentDirectoryID
            )
            items = sortItems(contents)

            // Fetch the directory's own FinderInfo (window rect, scroll pos)
            // Always fetch fresh — the rect may have been updated by a previous session.
            if let dirInfo = try? await client.getFileDirParams(
                volumeID: volumeID,
                directoryID: currentDirectoryID,
                path: ""
            ) {
                directoryFinderInfo = dirInfo.finderInfo
            }

            // Also fetch volume info for status bar
            volumeInfo = try? await client.getVolumeParams(volumeID)
        } catch {
            self.error = error.localizedDescription
        }
        isLoading = false
    }

    func navigateInto(_ item: AFPFileInfo) {
        guard item.isDirectory else { return }

        // Push current state onto stack
        directoryStack.append((
            directoryID: currentDirectoryID,
            pathComponents: pathComponents
        ))

        currentDirectoryID = item.nodeID
        pathComponents.append(item.name)
        selectedIndices.removeAll()

        Task { @MainActor in
            try? await loadDirectory()
        }
    }

    func navigateBack() {
        guard let previous = directoryStack.popLast() else { return }

        currentDirectoryID = previous.directoryID
        pathComponents = previous.pathComponents
        selectedIndices.removeAll()

        Task { @MainActor in
            try? await loadDirectory()
        }
    }

    func refresh() {
        Task { @MainActor in
            try? await loadDirectory()
        }
    }

    func sortItems(_ items: [AFPFileInfo]) -> [AFPFileInfo] {
        let filtered: [AFPFileInfo]
        if showInvisibleFiles {
            filtered = items
        } else {
            filtered = items.filter { item in
                if item.attributes.contains(.invisible) { return false }
                if item.finderInfo?.finderFlags.contains(.isInvisible) == true { return false }
                if item.isSystemFolder { return false }
                return true
            }
        }

        return filtered.sorted { a, b in
            // Directories always first
            if a.isDirectory != b.isDirectory {
                return a.isDirectory
            }
            let result: Bool
            switch sortColumn {
            case .name:
                result = a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
            case .size:
                result = a.dataForkLength < b.dataForkLength
            case .kind:
                let aKind = Formatters.kindString(for: a)
                let bKind = Formatters.kindString(for: b)
                result = aKind.localizedCaseInsensitiveCompare(bKind) == .orderedAscending
            case .date:
                let aDate = a.modificationDate ?? Date.distantPast
                let bDate = b.modificationDate ?? Date.distantPast
                result = aDate < bDate
            }
            return sortAscending ? result : !result
        }
    }

    func resort() {
        items = sortItems(items)
    }

    // MARK: - Window Rect Persistence

    /// Update the window rect from the current ImGui window position/size.
    /// Debounces the save — waits 0.5s after the last change before writing to the server.
    func updateWindowRect(pos: ImVec2, size: ImVec2) {
        let newRect = (
            top: Int16(pos.y),
            left: Int16(pos.x),
            bottom: Int16(pos.y + size.y),
            right: Int16(pos.x + size.x)
        )

        // Skip if unchanged
        if let last = lastWindowRect,
           last.top == newRect.top && last.left == newRect.left &&
           last.bottom == newRect.bottom && last.right == newRect.right {
            return
        }
        lastWindowRect = newRect

        // Update the local FinderInfo
        directoryFinderInfo?.windowRect = newRect

        // Debounce: cancel previous save, schedule a new one
        windowRectSaveTask?.cancel()
        windowRectSaveTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            guard var fi = directoryFinderInfo else { return }
            fi.windowRect = newRect
            try? await client.setFileDirParams(
                volumeID: volumeID,
                directoryID: currentDirectoryID,
                path: "",
                finderInfo: fi
            )
        }
    }

    // MARK: - File Operations

    /// State for modal dialogs
    @State var showNewFolderDialog: Bool = false
    @State var showRenameDialog: Bool = false
    @State var showDeleteDialog: Bool = false
    @State var newFolderName: String = ""
    @State var renameName: String = ""
    @State var operationError: String = ""

    /// State for text viewer / resource viewer / type editing
    @State var showTextViewer: Bool = false
    @State var showResourceViewer: Bool = false
    @State var textViewerContent: String = ""
    @State var resourceViewerData: Data = Data()
    @State var resourceViewerFileName: String = ""

    /// State for file transfers
    @State var isTransferring: Bool = false
    @State var transferFileName: String = ""
    @State var transferProgress: Float = 0

    /// The currently selected item (first selected when multiple)
    var selectedItem: AFPFileInfo? {
        guard let idx = selectedIndices.min(), idx >= 0, idx < items.count else { return nil }
        return items[idx]
    }

    func createFolder(name: String) {
        Task { @MainActor in
            do {
                _ = try await client.createDirectory(
                    volumeID: volumeID,
                    directoryID: currentDirectoryID,
                    name: name
                )
                try await loadDirectory()
            } catch {
                operationError = error.localizedDescription
            }
        }
    }

    func deleteItem(_ item: AFPFileInfo) {
        Task { @MainActor in
            do {
                try await client.delete(
                    volumeID: volumeID,
                    directoryID: currentDirectoryID,
                    path: item.name
                )
                try await loadDirectory()
            } catch {
                operationError = error.localizedDescription
            }
        }
    }

    func renameItem(_ item: AFPFileInfo, to newName: String) {
        Task { @MainActor in
            do {
                try await client.rename(
                    volumeID: volumeID,
                    directoryID: currentDirectoryID,
                    oldPath: item.name,
                    newName: newName
                )
                try await loadDirectory()
            } catch {
                operationError = error.localizedDescription
            }
        }
    }

    func downloadItem(_ item: AFPFileInfo, to localURL: URL) {
        guard !item.isDirectory else { return }
        isTransferring = true
        transferFileName = item.name
        transferProgress = 0

        Task { @MainActor in
            do {
                // Download data fork
                let forkRef = try await client.openFork(
                    volumeID: volumeID,
                    directoryID: currentDirectoryID,
                    path: item.name,
                    resourceFork: false,
                    accessMode: .readOnly
                )

                var data = Data()
                var offset: Int32 = 0
                let totalSize = Int32(item.dataForkLength)
                let totalBothForks = Int32(item.dataForkLength + item.resourceForkLength)
                let chunkSize: Int32 = 65536

                while offset < totalSize {
                    let toRead = min(chunkSize, totalSize - offset)
                    let chunk = try await client.read(
                        forkRefNum: forkRef,
                        offset: offset,
                        length: toRead
                    )
                    data.append(chunk)
                    offset += Int32(chunk.count)
                    transferProgress = totalBothForks > 0 ? Float(offset) / Float(totalBothForks) : 1.0
                    if chunk.isEmpty { break }
                }
                try await client.closeFork(forkRef)
                try data.write(to: localURL)

                // Download resource fork if present
                if item.resourceForkLength > 0 {
                    let resForkRef = try await client.openFork(
                        volumeID: volumeID,
                        directoryID: currentDirectoryID,
                        path: item.name,
                        resourceFork: true,
                        accessMode: .readOnly
                    )

                    var resData = Data()
                    var resOffset: Int32 = 0
                    let resTotalSize = Int32(item.resourceForkLength)

                    while resOffset < resTotalSize {
                        let toRead = min(chunkSize, resTotalSize - resOffset)
                        let chunk = try await client.read(
                            forkRefNum: resForkRef,
                            offset: resOffset,
                            length: toRead
                        )
                        resData.append(chunk)
                        resOffset += Int32(chunk.count)
                        transferProgress = totalBothForks > 0
                            ? Float(totalSize + resOffset) / Float(totalBothForks)
                            : 1.0
                        if chunk.isEmpty { break }
                    }
                    try await client.closeFork(resForkRef)

                    // Save resource fork as xattr
                    if !resData.isEmpty {
                        let path = localURL.path
                        resData.withUnsafeBytes { ptr in
                            _ = setxattr(path, "com.apple.ResourceFork", ptr.baseAddress, ptr.count, 0, 0)
                        }
                    }
                }

                // Save FinderInfo as xattr
                if let finderInfo = item.finderInfo {
                    let fiData = finderInfo.data
                    if fiData.count == 32 {
                        let path = localURL.path
                        fiData.withUnsafeBytes { ptr in
                            _ = setxattr(path, "com.apple.FinderInfo", ptr.baseAddress, ptr.count, 0, 0)
                        }
                    }
                }
            } catch {
                operationError = error.localizedDescription
            }
            isTransferring = false
        }
    }

    func uploadFile(from localURL: URL) {
        let fileName = localURL.lastPathComponent
        isTransferring = true
        transferFileName = fileName
        transferProgress = 0

        Task { @MainActor in
            do {
                let data = try Data(contentsOf: localURL)

                try await client.createFile(
                    volumeID: volumeID,
                    directoryID: currentDirectoryID,
                    name: fileName
                )

                // Upload data fork
                let forkRef = try await client.openFork(
                    volumeID: volumeID,
                    directoryID: currentDirectoryID,
                    path: fileName,
                    resourceFork: false,
                    accessMode: .write
                )

                // Read resource fork xattr from local file (for total progress calculation)
                let localPath = localURL.path
                let resData: Data? = {
                    let size = getxattr(localPath, "com.apple.ResourceFork", nil, 0, 0, 0)
                    guard size > 0 else { return nil }
                    var buffer = Data(count: size)
                    let read = buffer.withUnsafeMutableBytes { ptr in
                        getxattr(localPath, "com.apple.ResourceFork", ptr.baseAddress, ptr.count, 0, 0)
                    }
                    guard read > 0 else { return nil }
                    return buffer
                }()

                let totalSize = Int32(data.count)
                let totalBothForks = Int32(data.count + (resData?.count ?? 0))
                var offset: Int32 = 0
                let chunkSize = 65536

                while offset < totalSize {
                    let end = min(Int(offset) + chunkSize, data.count)
                    let chunk = data.subdata(in: Int(offset)..<end)
                    _ = try await client.write(
                        forkRefNum: forkRef,
                        offset: offset,
                        data: chunk
                    )
                    offset += Int32(chunk.count)
                    transferProgress = totalBothForks > 0 ? Float(offset) / Float(totalBothForks) : 1.0
                }

                try await client.flushFork(forkRef)
                try await client.closeFork(forkRef)

                // Upload resource fork if present in xattr
                if let resData = resData, !resData.isEmpty {
                    let resForkRef = try await client.openFork(
                        volumeID: volumeID,
                        directoryID: currentDirectoryID,
                        path: fileName,
                        resourceFork: true,
                        accessMode: .write
                    )

                    var resOffset: Int32 = 0
                    let resTotalSize = Int32(resData.count)

                    while resOffset < resTotalSize {
                        let end = min(Int(resOffset) + chunkSize, resData.count)
                        let chunk = resData.subdata(in: Int(resOffset)..<end)
                        _ = try await client.write(
                            forkRefNum: resForkRef,
                            offset: resOffset,
                            data: chunk
                        )
                        resOffset += Int32(chunk.count)
                        transferProgress = totalBothForks > 0
                            ? Float(totalSize + resOffset) / Float(totalBothForks)
                            : 1.0
                    }

                    try await client.flushFork(resForkRef)
                    try await client.closeFork(resForkRef)
                }

                // Read FinderInfo xattr and set on remote file
                let fiSize = getxattr(localPath, "com.apple.FinderInfo", nil, 0, 0, 0)
                if fiSize == 32 {
                    var fiBuffer = Data(count: 32)
                    let fiRead = fiBuffer.withUnsafeMutableBytes { ptr in
                        getxattr(localPath, "com.apple.FinderInfo", ptr.baseAddress, ptr.count, 0, 0)
                    }
                    if fiRead == 32 {
                        let finderInfo = FinderInfo(data: fiBuffer)
                        try await client.setFileDirParams(
                            volumeID: volumeID,
                            directoryID: currentDirectoryID,
                            path: fileName,
                            finderInfo: finderInfo
                        )
                    }
                }

                try await loadDirectory()
            } catch {
                operationError = error.localizedDescription
            }
            isTransferring = false
        }
    }

    // MARK: - Recursive Directory Download

    func downloadDirectory(_ item: AFPFileInfo, to localURL: URL) {
        guard item.isDirectory else { return }
        isTransferring = true
        transferFileName = item.name
        transferProgress = 0

        Task { @MainActor in
            do {
                // Count total files first for progress
                let totalFiles = try await countFiles(directoryID: item.nodeID)
                var filesCompleted = 0

                try await downloadDirectoryRecursive(
                    directoryID: item.nodeID,
                    to: localURL,
                    totalFiles: totalFiles,
                    filesCompleted: &filesCompleted
                )
            } catch {
                operationError = error.localizedDescription
            }
            isTransferring = false
        }
    }

    private func countFiles(directoryID: UInt32) async throws -> Int {
        let contents = try await client.enumerate(
            volumeID: volumeID,
            directoryID: directoryID
        )
        var count = 0
        for item in contents {
            if item.isDirectory {
                count += try await countFiles(directoryID: item.nodeID)
            } else {
                count += 1
            }
        }
        return count
    }

    private func downloadDirectoryRecursive(
        directoryID: UInt32,
        to localURL: URL,
        totalFiles: Int,
        filesCompleted: inout Int
    ) async throws {
        // Create local directory
        try FileManager.default.createDirectory(at: localURL, withIntermediateDirectories: true)

        let contents = try await client.enumerate(
            volumeID: volumeID,
            directoryID: directoryID
        )

        for item in contents {
            let itemURL = localURL.appendingPathComponent(item.name)

            if item.isDirectory {
                try await downloadDirectoryRecursive(
                    directoryID: item.nodeID,
                    to: itemURL,
                    totalFiles: totalFiles,
                    filesCompleted: &filesCompleted
                )
            } else {
                transferFileName = item.name

                // Download data fork
                let forkRef = try await client.openFork(
                    volumeID: volumeID,
                    directoryID: directoryID,
                    path: item.name,
                    resourceFork: false,
                    accessMode: .readOnly
                )

                var data = Data()
                var offset: Int32 = 0
                let fileSize = Int32(item.dataForkLength)
                let chunkSize: Int32 = 65536

                while offset < fileSize {
                    let toRead = min(chunkSize, fileSize - offset)
                    let chunk = try await client.read(
                        forkRefNum: forkRef,
                        offset: offset,
                        length: toRead
                    )
                    data.append(chunk)
                    offset += Int32(chunk.count)
                    if chunk.isEmpty { break }
                }
                try await client.closeFork(forkRef)
                try data.write(to: itemURL)

                // Download resource fork if present
                if item.resourceForkLength > 0 {
                    let resForkRef = try await client.openFork(
                        volumeID: volumeID,
                        directoryID: directoryID,
                        path: item.name,
                        resourceFork: true,
                        accessMode: .readOnly
                    )

                    var resData = Data()
                    var resOffset: Int32 = 0
                    let resTotalSize = Int32(item.resourceForkLength)

                    while resOffset < resTotalSize {
                        let toRead = min(chunkSize, resTotalSize - resOffset)
                        let chunk = try await client.read(
                            forkRefNum: resForkRef,
                            offset: resOffset,
                            length: toRead
                        )
                        resData.append(chunk)
                        resOffset += Int32(chunk.count)
                        if chunk.isEmpty { break }
                    }
                    try await client.closeFork(resForkRef)

                    if !resData.isEmpty {
                        let path = itemURL.path
                        resData.withUnsafeBytes { ptr in
                            _ = setxattr(path, "com.apple.ResourceFork", ptr.baseAddress, ptr.count, 0, 0)
                        }
                    }
                }

                // Save FinderInfo as xattr
                if let finderInfo = item.finderInfo {
                    let fiData = finderInfo.data
                    if fiData.count == 32 {
                        let path = itemURL.path
                        fiData.withUnsafeBytes { ptr in
                            _ = setxattr(path, "com.apple.FinderInfo", ptr.baseAddress, ptr.count, 0, 0)
                        }
                    }
                }

                filesCompleted += 1
                transferProgress = totalFiles > 0 ? Float(filesCompleted) / Float(totalFiles) : 1.0
            }
        }
    }

    // MARK: - File Content Reading

    /// Read the first `length` bytes of a file's data fork
    func readFileHead(_ item: AFPFileInfo, length: Int = 4096) async -> Data? {
        guard !item.isDirectory else { return nil }

        do {
            let forkRef = try await client.openFork(
                volumeID: volumeID,
                directoryID: currentDirectoryID,
                path: item.name,
                resourceFork: false,
                accessMode: .readOnly
            )

            let toRead = min(Int32(length), Int32(item.dataForkLength))
            let data = toRead > 0
                ? try await client.read(forkRefNum: forkRef, offset: 0, length: toRead)
                : Data()

            try await client.closeFork(forkRef)
            return data
        } catch {
            return nil
        }
    }

    // MARK: - File Type Detection

    /// Detect file type from magic bytes, returning Classic Mac type/creator codes
    func detectFileType(_ item: AFPFileInfo) async -> (type: String, creator: String)? {
        guard let data = await readFileHead(item, length: 1024) else { return nil }
        guard !data.isEmpty else { return nil }

        // Check magic number signatures
        if data.count >= 4 {
            let first4 = String(data: data.prefix(4), encoding: .ascii) ?? ""

            if first4.hasPrefix("%PDF") {
                return (type: "PDF ", creator: "CARO")
            }
            if first4.hasPrefix("GIF8") {
                return (type: "GIFf", creator: "ogle")
            }

            // PNG: 0x89 0x50 0x4E 0x47
            if data[0] == 0x89, data[1] == 0x50, data[2] == 0x4E, data[3] == 0x47 {
                return (type: "PNGf", creator: "ogle")
            }

            if first4.hasPrefix("SITD") || first4.hasPrefix("SIT!") {
                return (type: "SITD", creator: "SIT!")
            }
        }

        // JPEG: 0xFF 0xD8
        if data.count >= 2, data[0] == 0xFF, data[1] == 0xD8 {
            return (type: "JPEG", creator: "ogle")
        }

        // BMP: "BM"
        if data.count >= 2, data[0] == 0x42, data[1] == 0x4D {
            return (type: "BMPf", creator: "ogle")
        }

        // Check for text: "(This file" prefix or printable ASCII
        if let str = String(data: data.prefix(10), encoding: .ascii), str.hasPrefix("(This file") {
            return (type: "TEXT", creator: "ttxt")
        }

        // Check if the content is mostly printable ASCII
        let printableCount = data.prefix(256).filter { byte in
            (byte >= 0x20 && byte <= 0x7E) || byte == 0x0A || byte == 0x0D || byte == 0x09
        }.count
        let sampleSize = min(data.count, 256)
        if sampleSize > 0 && printableCount == sampleSize {
            return (type: "TEXT", creator: "ttxt")
        }

        return nil
    }

    // MARK: - Type/Creator Setting

    func setTypeCreator(_ item: AFPFileInfo, type: String, creator: String) {
        Task { @MainActor in
            do {
                var fi = item.finderInfo ?? FinderInfo()
                fi.fileType = Utilities.FourCharCode(type)
                fi.creator = Utilities.FourCharCode(creator)
                try await client.setFileDirParams(
                    volumeID: volumeID,
                    directoryID: currentDirectoryID,
                    path: item.name,
                    finderInfo: fi
                )
                try await loadDirectory()
            } catch {
                operationError = error.localizedDescription
            }
        }
    }
}
