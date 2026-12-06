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

enum BrowserTransferError: LocalizedError {
    case invalidRemoteName(String)
    case pathEscape(String)
    case maxDepthExceeded
    case fileTooLarge(Int64)

    var errorDescription: String? {
        switch self {
        case .invalidRemoteName(let name):
            return "Refused unsafe remote filename: \(name)"
        case .pathEscape(let name):
            return "Refused path escaping destination directory: \(name)"
        case .maxDepthExceeded:
            return "Directory nesting depth limit exceeded"
        case .fileTooLarge(let size):
            return "File exceeds AFP 2.x 2 GB fork limit (\(size) bytes)"
        }
    }
}

/// Manages state for one open volume/folder browser window
@MainActor
final class BrowserSession: Identifiable {
    let id = UUID()
    let client: AFPClient
    let volumeID: UInt16
    let volumeName: String
    let serverName: String
    let ownsVolume: Bool

    @State var currentDirectoryID: UInt32 = 2  // Root
    @State var pathComponents: [String] = []
    /// Full unfiltered items for the current directory (so toggling Show Invisible Files works without re-fetching)
    private var allItems: [AFPFileInfo] = []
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
    private var loadTask: Task<Void, Never>?
    private var loadGeneration: UInt64 = 0
    private var transferTask: Task<Void, Never>?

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

    init(client: AFPClient, volumeID: UInt16, volumeName: String, serverName: String, ownsVolume: Bool = false) {
        self.client = client
        self.volumeID = volumeID
        self.volumeName = volumeName
        self.serverName = serverName
        self.ownsVolume = ownsVolume
    }

    /// Cleanly cancel background tasks, close Desktop Database, and optionally close the AFP volume.
    func close(closeVolume: Bool) async {
        loadTask?.cancel()
        loadTask = nil
        windowRectSaveTask?.cancel()
        windowRectSaveTask = nil
        transferTask?.cancel()
        transferTask = nil

        await iconCache.close()
        if closeVolume {
            try? await client.closeVolume(volumeID)
        }
    }

    func loadDirectory() async throws {
        loadGeneration &+= 1
        let gen = loadGeneration
        let targetDirID = currentDirectoryID

        isLoading = true
        error = ""
        iconCache.currentDirectoryID = targetDirID
        do {
            let contents = try await client.enumerate(
                volumeID: volumeID,
                directoryID: targetDirID
            )
            guard gen == loadGeneration else { return }

            allItems = contents
            items = sortItems(contents)
            selectedIndices = selectedIndices.filter { $0 >= 0 && $0 < items.count }

            // Fetch the directory's own FinderInfo (window rect, scroll pos)
            if let dirInfo = try? await client.getFileDirParams(
                volumeID: volumeID,
                directoryID: targetDirID,
                path: ""
            ), gen == loadGeneration {
                directoryFinderInfo = dirInfo.finderInfo
            }

            // Also fetch volume info for status bar
            if let vInfo = try? await client.getVolumeParams(volumeID), gen == loadGeneration {
                volumeInfo = vInfo
            }
        } catch is CancellationError {
            return
        } catch {
            if gen == loadGeneration {
                self.error = error.localizedDescription
            }
        }
        if gen == loadGeneration {
            isLoading = false
        }
    }

    func navigateInto(_ item: AFPFileInfo) {
        guard item.isDirectory else { return }

        directoryStack.append((
            directoryID: currentDirectoryID,
            pathComponents: pathComponents
        ))

        currentDirectoryID = item.nodeID
        pathComponents.append(item.name)
        selectedIndices.removeAll()
        draggingIndex = -1
        mouseDownIndex = -1
        marqueeActive = false
        marqueeMouseDown = false

        loadTask?.cancel()
        loadTask = Task { @MainActor in
            try? await loadDirectory()
        }
    }

    func navigateBack() {
        guard let previous = directoryStack.popLast() else { return }

        currentDirectoryID = previous.directoryID
        pathComponents = previous.pathComponents
        selectedIndices.removeAll()
        draggingIndex = -1
        mouseDownIndex = -1
        marqueeActive = false
        marqueeMouseDown = false

        loadTask?.cancel()
        loadTask = Task { @MainActor in
            try? await loadDirectory()
        }
    }

    func refresh() {
        loadTask?.cancel()
        loadTask = Task { @MainActor in
            try? await loadDirectory()
        }
    }

    func sortItems(_ source: [AFPFileInfo]) -> [AFPFileInfo] {
        let filtered: [AFPFileInfo]
        if showInvisibleFiles {
            filtered = source
        } else {
            filtered = source.filter { item in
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
        let source = allItems.isEmpty ? items : allItems
        items = sortItems(source)
        selectedIndices = selectedIndices.filter { $0 >= 0 && $0 < items.count }
    }

    // MARK: - Window Rect Persistence

    static func clampInt16(_ value: Float) -> Int16 {
        guard value.isFinite else { return 0 }
        let clamped = max(Float(Int16.min), min(Float(Int16.max), value))
        return Int16(clamped)
    }

    /// Update the window rect from the current ImGui window position/size.
    /// Debounces the save — waits 0.5s after the last change before writing to the server.
    func updateWindowRect(pos: ImVec2, size: ImVec2) {
        let newRect = (
            top: Self.clampInt16(pos.y),
            left: Self.clampInt16(pos.x),
            bottom: Self.clampInt16(pos.y + size.y),
            right: Self.clampInt16(pos.x + size.x)
        )

        if let last = lastWindowRect,
           last.top == newRect.top && last.left == newRect.left &&
           last.bottom == newRect.bottom && last.right == newRect.right {
            return
        }
        lastWindowRect = newRect

        directoryFinderInfo?.windowRect = newRect

        let targetDirID = currentDirectoryID
        windowRectSaveTask?.cancel()
        windowRectSaveTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, targetDirID == currentDirectoryID else { return }
            guard var fi = directoryFinderInfo else { return }
            fi.windowRect = newRect
            try? await client.setFileDirParams(
                volumeID: volumeID,
                directoryID: targetDirID,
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
    @State var isOperationRunning: Bool = false
    @State var shouldCloseActiveModal: Bool = false

    /// State for text viewer / resource viewer / type editing
    @State var showTextViewer: Bool = false
    @State var showResourceViewer: Bool = false
    @State var textViewerContent: String = ""
    @State var textViewerFileName: String = ""
    @State var resourceViewerData: Data = Data()
    @State var resourceViewerFileName: String = ""
    private(set) var resourceViewerHexDump: String = ""

    /// State for file transfers
    @State var isTransferring: Bool = false
    @State var transferFileName: String = ""
    @State var transferProgress: Float = 0

    /// The currently selected item (first selected when multiple)
    var selectedItem: AFPFileInfo? {
        guard let idx = selectedIndices.min(), idx >= 0, idx < items.count else { return nil }
        return items[idx]
    }

    func setResourceViewer(data: Data, fileName: String) {
        resourceViewerData = data
        resourceViewerFileName = fileName
        resourceViewerHexDump = Self.buildHexDump(data)
        showResourceViewer = true
    }

    private static func buildHexDump(_ data: Data) -> String {
        let displaySize = min(data.count, 4096)
        var lines: [String] = []
        lines.reserveCapacity((displaySize + 15) / 16)

        var offset = 0
        while offset < displaySize {
            let lineEnd = min(offset + 16, displaySize)
            let lineBytes = data[offset..<lineEnd]

            var line = String(format: "%04X: ", offset)

            for (i, byte) in lineBytes.enumerated() {
                line += String(format: "%02X ", byte)
                if i == 7 { line += " " }
            }

            let missing = 16 - lineBytes.count
            if missing > 0 {
                for i in 0..<missing {
                    line += "   "
                    if lineBytes.count + i == 7 { line += " " }
                }
            }

            line += " "
            for byte in lineBytes {
                if byte >= 0x20 && byte <= 0x7E {
                    line += String(UnicodeScalar(byte))
                } else {
                    line += "."
                }
            }

            lines.append(line)
            offset += 16
        }

        return lines.joined(separator: "\n")
    }

    func createFolder(name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !isOperationRunning else { return }
        isOperationRunning = true
        operationError = ""
        let targetDirID = currentDirectoryID
        Task { @MainActor in
            do {
                _ = try await client.createDirectory(
                    volumeID: volumeID,
                    directoryID: targetDirID,
                    name: trimmed
                )
                shouldCloseActiveModal = true
                try await loadDirectory()
            } catch {
                operationError = error.localizedDescription
            }
            isOperationRunning = false
        }
    }

    func deleteItem(_ item: AFPFileInfo) {
        guard !isOperationRunning else { return }
        isOperationRunning = true
        operationError = ""
        let targetDirID = currentDirectoryID
        Task { @MainActor in
            do {
                try await client.delete(
                    volumeID: volumeID,
                    directoryID: targetDirID,
                    path: item.name
                )
                shouldCloseActiveModal = true
                try await loadDirectory()
            } catch {
                operationError = error.localizedDescription
            }
            isOperationRunning = false
        }
    }

    func renameItem(_ item: AFPFileInfo, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed != item.name, !isOperationRunning else { return }
        isOperationRunning = true
        operationError = ""
        let targetDirID = currentDirectoryID
        Task { @MainActor in
            do {
                try await client.rename(
                    volumeID: volumeID,
                    directoryID: targetDirID,
                    oldPath: item.name,
                    newName: trimmed
                )
                shouldCloseActiveModal = true
                try await loadDirectory()
            } catch {
                operationError = error.localizedDescription
            }
            isOperationRunning = false
        }
    }

    // MARK: - Safe Local Path Resolution

    nonisolated private static func resolveSafeDownloadURL(
        canonicalRootPath: String,
        parentURL: URL,
        remoteName: String
    ) throws -> URL {
        // Reject empty names, dot segments, NUL bytes, and path separators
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

    // MARK: - Streaming Transfers (Off MainActor)

    func downloadItem(_ item: AFPFileInfo, to localURL: URL) {
        guard !item.isDirectory, !isTransferring else { return }
        isTransferring = true
        operationError = ""
        transferFileName = item.name
        transferProgress = 0

        let client = self.client
        let volumeID = self.volumeID
        let directoryID = self.currentDirectoryID
        let onProgress: @Sendable (Float) -> Void = { [weak self] progress in
            Task { @MainActor in
                self?.transferProgress = progress
            }
        }

        transferTask = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                try await Self.downloadSingleFile(
                    client: client,
                    volumeID: volumeID,
                    directoryID: directoryID,
                    item: item,
                    to: localURL,
                    onProgress: onProgress
                )
            } catch {
                await MainActor.run { [weak self] in
                    self?.operationError = error.localizedDescription
                }
            }
            await MainActor.run { [weak self] in
                self?.isTransferring = false
                self?.transferTask = nil
            }
        }
    }

    nonisolated private static func downloadSingleFile(
        client: AFPClient,
        volumeID: UInt16,
        directoryID: UInt32,
        item: AFPFileInfo,
        to localURL: URL,
        onProgress: (@Sendable (Float) -> Void)?
    ) async throws {
        guard item.dataForkLength >= 0, item.dataForkLength <= Int64(Int32.max) else {
            throw BrowserTransferError.fileTooLarge(item.dataForkLength)
        }
        guard item.resourceForkLength >= 0, item.resourceForkLength <= Int64(Int32.max) else {
            throw BrowserTransferError.fileTooLarge(item.resourceForkLength)
        }

        let totalSize = Int32(item.dataForkLength)
        let resTotalSize = Int32(item.resourceForkLength)
        let totalBothForks = Int64(totalSize) + Int64(resTotalSize)
        let chunkSize: Int32 = 65536

        // Stream data fork directly to a temporary file and atomically move into place
        let tempURL = localURL.deletingLastPathComponent()
            .appendingPathComponent(".\(localURL.lastPathComponent).afttmp.\(UUID().uuidString)")
        FileManager.default.createFile(atPath: tempURL.path, contents: nil)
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
                    if let onProgress {
                        let frac = totalBothForks > 0 ? Float(offset) / Float(totalBothForks) : 1.0
                        onProgress(frac)
                    }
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
                    if let onProgress {
                        let frac = totalBothForks > 0
                            ? Float(Int64(totalSize) + Int64(resOffset)) / Float(totalBothForks)
                            : 1.0
                        onProgress(frac)
                    }
                }
                try? await client.closeFork(resForkRef)
            } catch {
                try? await client.closeFork(resForkRef)
                throw error
            }

            if !resData.isEmpty {
                let path = tempURL.path
                resData.withUnsafeBytes { ptr in
                    _ = setxattr(path, "com.apple.ResourceFork", ptr.baseAddress, ptr.count, 0, 0)
                }
            }
        }

        // Save FinderInfo as xattr
        if let finderInfo = item.finderInfo {
            let fiData = finderInfo.data
            if fiData.count == 32 {
                let path = tempURL.path
                fiData.withUnsafeBytes { ptr in
                    _ = setxattr(path, "com.apple.FinderInfo", ptr.baseAddress, ptr.count, 0, 0)
                }
            }
        }

        if FileManager.default.fileExists(atPath: localURL.path) {
            try FileManager.default.removeItem(at: localURL)
        }
        try FileManager.default.moveItem(at: tempURL, to: localURL)
    }

    func uploadFile(from localURL: URL) {
        guard !isTransferring else { return }
        let fileName = localURL.lastPathComponent
        isTransferring = true
        operationError = ""
        transferFileName = fileName
        transferProgress = 0

        let client = self.client
        let volumeID = self.volumeID
        let directoryID = self.currentDirectoryID

        transferTask = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let attrs = try FileManager.default.attributesOfItem(atPath: localURL.path)
                let fileSize64 = (attrs[.size] as? NSNumber)?.int64Value ?? 0
                guard fileSize64 >= 0, fileSize64 <= Int64(Int32.max) else {
                    throw BrowserTransferError.fileTooLarge(fileSize64)
                }

                // Read resource fork xattr from local file (for total progress calculation)
                let localPath = localURL.path
                let resData: Data? = {
                    let size = getxattr(localPath, "com.apple.ResourceFork", nil, 0, 0, 0)
                    guard size > 0, size <= Int(Int32.max) else { return nil }
                    var buffer = Data(count: size)
                    let read = buffer.withUnsafeMutableBytes { ptr in
                        getxattr(localPath, "com.apple.ResourceFork", ptr.baseAddress, ptr.count, 0, 0)
                    }
                    guard read > 0 else { return nil }
                    return read < size ? buffer.prefix(read) : buffer
                }()

                try await client.createFile(
                    volumeID: volumeID,
                    directoryID: directoryID,
                    name: fileName
                )

                let totalSize = Int32(fileSize64)
                let totalBothForks = Int64(totalSize) + Int64(resData?.count ?? 0)
                let chunkSize = 65536

                // Stream data fork off-MainActor
                let fileHandle = try FileHandle(forReadingFrom: localURL)
                defer { try? fileHandle.close() }

                let forkRef = try await client.openFork(
                    volumeID: volumeID,
                    directoryID: directoryID,
                    path: fileName,
                    resourceFork: false,
                    accessMode: .write
                )
                do {
                    var offset: Int32 = 0
                    while offset < totalSize {
                        try Task.checkCancellation()
                        guard let chunk = try fileHandle.read(upToCount: chunkSize), !chunk.isEmpty else {
                            break
                        }
                        _ = try await client.write(
                            forkRefNum: forkRef,
                            offset: offset,
                            data: chunk
                        )
                        offset += Int32(chunk.count)
                        let frac = totalBothForks > 0 ? Float(offset) / Float(totalBothForks) : 1.0
                        await MainActor.run { [weak self] in
                            self?.transferProgress = frac
                        }
                    }
                    try await client.flushFork(forkRef)
                    try? await client.closeFork(forkRef)
                } catch {
                    try? await client.closeFork(forkRef)
                    throw error
                }

                // Upload resource fork if present in xattr
                if let resData = resData, !resData.isEmpty {
                    let resForkRef = try await client.openFork(
                        volumeID: volumeID,
                        directoryID: directoryID,
                        path: fileName,
                        resourceFork: true,
                        accessMode: .write
                    )
                    do {
                        var resOffset: Int32 = 0
                        let resTotalSize = Int32(resData.count)
                        while resOffset < resTotalSize {
                            try Task.checkCancellation()
                            let end = min(Int(resOffset) + chunkSize, resData.count)
                            let chunk = resData.subdata(in: Int(resOffset)..<end)
                            _ = try await client.write(
                                forkRefNum: resForkRef,
                                offset: resOffset,
                                data: chunk
                            )
                            resOffset += Int32(chunk.count)
                            let frac = totalBothForks > 0
                                ? Float(Int64(totalSize) + Int64(resOffset)) / Float(totalBothForks)
                                : 1.0
                            await MainActor.run { [weak self] in
                                self?.transferProgress = frac
                            }
                        }
                        try await client.flushFork(resForkRef)
                        try? await client.closeFork(resForkRef)
                    } catch {
                        try? await client.closeFork(resForkRef)
                        throw error
                    }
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
                            directoryID: directoryID,
                            path: fileName,
                            finderInfo: finderInfo
                        )
                    }
                }

                await MainActor.run { [weak self] in
                    self?.refresh()
                }
            } catch {
                await MainActor.run { [weak self] in
                    self?.operationError = error.localizedDescription
                }
            }
            await MainActor.run { [weak self] in
                self?.isTransferring = false
                self?.transferTask = nil
            }
        }
    }

    // MARK: - Recursive Directory Download

    func downloadDirectory(_ item: AFPFileInfo, to localURL: URL) {
        guard item.isDirectory, !isTransferring else { return }
        isTransferring = true
        operationError = ""
        transferFileName = item.name
        transferProgress = 0

        let client = self.client
        let volumeID = self.volumeID
        let onStatus: @Sendable (String, Float) -> Void = { [weak self] name, progress in
            Task { @MainActor in
                self?.transferFileName = name
                self?.transferProgress = progress
            }
        }

        transferTask = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                try FileManager.default.createDirectory(at: localURL, withIntermediateDirectories: true)
                let canonicalRoot = localURL.standardizedFileURL.resolvingSymlinksInPath().path

                var countVisited: Set<UInt32> = [item.nodeID]
                let totalFiles = try await Self.countFiles(
                    client: client,
                    volumeID: volumeID,
                    directoryID: item.nodeID,
                    depth: 0,
                    visited: &countVisited
                )

                var filesCompleted = 0
                var dlVisited: Set<UInt32> = [item.nodeID]
                try await Self.downloadDirectoryRecursive(
                    client: client,
                    volumeID: volumeID,
                    directoryID: item.nodeID,
                    canonicalRoot: canonicalRoot,
                    to: localURL,
                    depth: 0,
                    visited: &dlVisited,
                    totalFiles: totalFiles,
                    filesCompleted: &filesCompleted,
                    onStatus: onStatus
                )
            } catch {
                await MainActor.run { [weak self] in
                    self?.operationError = error.localizedDescription
                }
            }
            await MainActor.run { [weak self] in
                self?.isTransferring = false
                self?.transferTask = nil
            }
        }
    }

    nonisolated private static let maxRecursionDepth = 64

    nonisolated private static func countFiles(
        client: AFPClient,
        volumeID: UInt16,
        directoryID: UInt32,
        depth: Int,
        visited: inout Set<UInt32>
    ) async throws -> Int {
        guard depth < maxRecursionDepth else {
            throw BrowserTransferError.maxDepthExceeded
        }
        try Task.checkCancellation()
        let contents = try await client.enumerate(
            volumeID: volumeID,
            directoryID: directoryID
        )
        var count = 0
        for item in contents {
            if item.isDirectory {
                guard visited.insert(item.nodeID).inserted else { continue }
                count += try await countFiles(
                    client: client,
                    volumeID: volumeID,
                    directoryID: item.nodeID,
                    depth: depth + 1,
                    visited: &visited
                )
            } else {
                count += 1
            }
        }
        return count
    }

    nonisolated private static func downloadDirectoryRecursive(
        client: AFPClient,
        volumeID: UInt16,
        directoryID: UInt32,
        canonicalRoot: String,
        to localURL: URL,
        depth: Int,
        visited: inout Set<UInt32>,
        totalFiles: Int,
        filesCompleted: inout Int,
        onStatus: @Sendable (String, Float) -> Void
    ) async throws {
        guard depth < maxRecursionDepth else {
            throw BrowserTransferError.maxDepthExceeded
        }
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: localURL, withIntermediateDirectories: true)

        let contents = try await client.enumerate(
            volumeID: volumeID,
            directoryID: directoryID
        )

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
                    client: client,
                    volumeID: volumeID,
                    directoryID: item.nodeID,
                    canonicalRoot: canonicalRoot,
                    to: itemURL,
                    depth: depth + 1,
                    visited: &visited,
                    totalFiles: totalFiles,
                    filesCompleted: &filesCompleted,
                    onStatus: onStatus
                )
            } else {
                onStatus(item.name, totalFiles > 0 ? Float(filesCompleted) / Float(totalFiles) : 0)
                try await downloadSingleFile(
                    client: client,
                    volumeID: volumeID,
                    directoryID: directoryID,
                    item: item,
                    to: itemURL,
                    onProgress: nil
                )
                filesCompleted += 1
                onStatus(item.name, totalFiles > 0 ? Float(filesCompleted) / Float(totalFiles) : 1.0)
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
            do {
                let capped = min(Int64(max(0, length)), max(0, item.dataForkLength))
                let toRead = Int32(min(capped, Int64(Int32.max)))
                let data = toRead > 0
                    ? try await client.read(forkRefNum: forkRef, offset: 0, length: toRead)
                    : Data()
                try? await client.closeFork(forkRef)
                return data
            } catch {
                try? await client.closeFork(forkRef)
                throw error
            }
        } catch {
            return nil
        }
    }

    // MARK: - File Type Detection

    /// Detect file type from magic bytes, returning Classic Mac type/creator codes
    func detectFileType(_ item: AFPFileInfo) async -> (type: String, creator: String)? {
        guard let data = await readFileHead(item, length: 1024) else { return nil }
        guard !data.isEmpty else { return nil }

        if data.count >= 4 {
            let first4 = String(data: data.prefix(4), encoding: .ascii) ?? ""

            if first4.hasPrefix("%PDF") {
                return (type: "PDF ", creator: "CARO")
            }
            if first4.hasPrefix("GIF8") {
                return (type: "GIFf", creator: "ogle")
            }
            if data[0] == 0x89, data[1] == 0x50, data[2] == 0x4E, data[3] == 0x47 {
                return (type: "PNGf", creator: "ogle")
            }
            if first4.hasPrefix("SITD") || first4.hasPrefix("SIT!") {
                return (type: "SITD", creator: "SIT!")
            }
        }

        if data.count >= 2, data[0] == 0xFF, data[1] == 0xD8 {
            return (type: "JPEG", creator: "ogle")
        }
        if data.count >= 2, data[0] == 0x42, data[1] == 0x4D {
            return (type: "BMPf", creator: "ogle")
        }
        if let str = String(data: data.prefix(10), encoding: .ascii), str.hasPrefix("(This file") {
            return (type: "TEXT", creator: "ttxt")
        }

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
        let targetDirID = currentDirectoryID
        Task { @MainActor in
            do {
                var fi = item.finderInfo ?? FinderInfo()
                fi.fileType = Utilities.FourCharCode(type)
                fi.creator = Utilities.FourCharCode(creator)
                try await client.setFileDirParams(
                    volumeID: volumeID,
                    directoryID: targetDirID,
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
