// BrowserSession.swift
// AfterTalkGUI
//
// Per-volume / per-folder session state for a Finder browser window

import Foundation
import CImGui
import SwiftImGui
import AFPProtocol
import ClassicMacArchives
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

/// A flattened row in Classic Mac OS 9 expandable List View
struct ListRow {
    let item: AFPFileInfo
    let parentDirectoryID: UInt32
    let depth: Int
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

/// Active rich preview mode in the ResEdit-style Resource Viewer
enum ResourcePreviewKind: Equatable {
    case none
    case icon
    case pict
    case sound
    case styledText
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
    let volumePassword: String?
    let isReadOnly: Bool

    /// Callback invoked when a background operation/transfer fails so AppState can present an ErrorAlertDialog
    var onError: ((String) -> Void)?

    @State var currentDirectoryID: UInt32 = 2  // Root
    var parentDirectoryID: UInt32 = 2
    @State var pathComponents: [String] = []
    /// Full unfiltered items for the current directory (so toggling Show Invisible Files works without re-fetching)
    private var allItems: [AFPFileInfo] = []
    @State var items: [AFPFileInfo] = []
    @State var isLoading: Bool = false
    @State var error: String = ""
    @State var selectedNodeIDs: Set<UInt32> = []
    /// Anchor node ID for Shift-click contiguous range selection
    var selectionAnchorNodeID: UInt32? = nil
    @State var sortColumn: SortColumn = .name
    @State var sortAscending: Bool = true
    @State var volumeInfo: AFPVolumeInfo?
    @State var isOpen: Bool = true
    @State var showInvisibleFiles: Bool = false
    @State var viewMode: ViewMode = .icon

    /// Expandable List View state (Mac OS 9 disclosure triangles)
    @State var expandedFolders: Set<UInt32> = []
    var expandedChildren: [UInt32: [AFPFileInfo]] = [:]
    @State var loadingFolders: Set<UInt32> = []
    private(set) var listRows: [ListRow] = []

    /// FinderInfo of the directory being browsed (DInfo/DXInfo).
    /// Contains window rect, view mode, and scroll position from Classic Mac Finder.
    var directoryFinderInfo: FinderInfo?

    /// Whether the initial window position & view mode have been applied from directoryFinderInfo
    var windowPositionApplied: Bool = false
    private var initialViewModeApplied: Bool = false

    /// Last known window rect (for change detection)
    var lastWindowRect: (top: Int16, left: Int16, bottom: Int16, right: Int16)?
    /// Pending save task (debounced)
    var windowRectSaveTask: Task<Void, Never>?
    private var loadTask: Task<Void, Never>?
    private var loadGeneration: UInt64 = 0
    private var transferTask: Task<Void, Never>?
    private var viewerTask: Task<Void, Never>?
    private var resourceTask: Task<Void, Never>?

    // Navigation history for "back"
    var directoryStack: [(directoryID: UInt32, pathComponents: [String])] = []

    /// Screen-space center positions of each icon cell (set during icon view render)
    var iconCenters: [ImVec2] = []

    /// Icon drag state
    var draggingIndex: Int = -1
    var dragOffset: ImVec2 = ImVec2(0, 0)
    /// Hovered folder index during drag (for drop-onto-folder visual highlight)
    var dragHoverFolderIndex: Int = -1
    /// Mouse-down tracking for drag initiation
    var mouseDownIndex: Int = -1
    var mouseDownPos: ImVec2 = ImVec2(0, 0)
    /// Local position overrides during drag (index → position in child-local coords)
    var iconPositionOverrides: [Int: ImVec2] = [:]

    /// Marquee (rubber band) selection state
    var marqueeActive: Bool = false
    var marqueeMouseDown: Bool = false
    var marqueeStart: ImVec2 = ImVec2(0, 0)
    var preMarqueeSelection: Set<UInt32> = []

    /// Type-ahead selection state
    private var typeAheadBuffer: String = ""
    private var typeAheadLastTime: Date = .distantPast

    /// Last known window content rect in screen coordinates (for cross-window drag & drop)
    var lastScreenRect: (minX: Float, minY: Float, maxX: Float, maxY: Float)?

    /// Demo/QA hook for automated screenshot capture to open a context menu on a specific node.
    var demoOpenContextMenuNodeID: UInt32? = nil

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

    /// Classic Mac HFS colon-separated path (e.g. "Macintosh HD:System Folder:")
    var hfsPath: String {
        if pathComponents.isEmpty {
            return "\(volumeName):"
        }
        return "\(volumeName):\(pathComponents.joined(separator: ":")):"
    }

    var canGoBack: Bool {
        !directoryStack.isEmpty
    }

    var canOpenEnclosingFolder: Bool {
        currentDirectoryID != 2
    }

    /// Icon texture cache for this volume
    lazy var iconCache = IconTextureCache(client: client, volumeID: volumeID)

    init(
        client: AFPClient,
        volumeID: UInt16,
        volumeName: String,
        serverName: String,
        ownsVolume: Bool = false,
        volumePassword: String? = nil,
        isReadOnly: Bool = false
    ) {
        self.client = client
        self.volumeID = volumeID
        self.volumeName = volumeName
        self.serverName = serverName
        self.ownsVolume = ownsVolume
        self.volumePassword = volumePassword
        self.isReadOnly = isReadOnly
    }

    /// Cleanly cancel background tasks, destroy viewer textures, close Desktop Database, and optionally close the AFP volume.
    func close(closeVolume: Bool) async {
        loadTask?.cancel()
        loadTask = nil
        windowRectSaveTask?.cancel()
        windowRectSaveTask = nil
        transferTask?.cancel()
        transferTask = nil
        viewerTask?.cancel()
        viewerTask = nil
        resourceTask?.cancel()
        resourceTask = nil

        destroyContentViewerTexture()
        destroyResourcePreviewTexture()
        resourceSoundPlayer.stop()

        await iconCache.close()
        if closeVolume {
            try? await client.closeVolume(volumeID)
        }
    }

    // MARK: - Selection Helpers

    /// Selected indices within `items` (for Icon View)
    var selectedIndices: Set<Int> {
        get {
            var result: Set<Int> = []
            for (idx, item) in items.enumerated() where selectedNodeIDs.contains(item.nodeID) {
                result.insert(idx)
            }
            return result
        }
        set {
            var ids: Set<UInt32> = []
            for idx in newValue where idx >= 0 && idx < items.count {
                ids.insert(items[idx].nodeID)
            }
            selectedNodeIDs = ids
        }
    }

    /// All currently selected items in display order (supports expanded list-view children)
    var selectedItems: [AFPFileInfo] {
        guard !selectedNodeIDs.isEmpty else { return [] }
        if viewMode == .list {
            return listRows.compactMap { selectedNodeIDs.contains($0.item.nodeID) ? $0.item : nil }
        }
        return items.filter { selectedNodeIDs.contains($0.nodeID) }
    }

    /// The primary selected item (first selected in display order)
    var selectedItem: AFPFileInfo? {
        selectedItems.first
    }

    /// Directory ID containing `item` (handles items inside expanded List View subfolders)
    func directoryID(for item: AFPFileInfo) -> UInt32 {
        if viewMode == .list,
           let row = listRows.first(where: { $0.item.nodeID == item.nodeID }) {
            return row.parentDirectoryID
        }
        return currentDirectoryID
    }

    func selectAll() {
        if viewMode == .list {
            selectedNodeIDs = Set(listRows.map { $0.item.nodeID })
        } else {
            selectedNodeIDs = Set(items.map { $0.nodeID })
        }
    }

    func handleTypeAhead(_ chars: String) {
        guard !chars.isEmpty else { return }
        let now = Date()
        if now.timeIntervalSince(typeAheadLastTime) > 1.0 {
            typeAheadBuffer = ""
        }
        typeAheadLastTime = now
        typeAheadBuffer.append(chars)

        let needle = typeAheadBuffer.lowercased()
        let pool = viewMode == .list ? listRows.map(\.item) : items
        if let match = pool.first(where: { $0.name.lowercased().hasPrefix(needle) }) {
            selectedNodeIDs = [match.nodeID]
        } else if typeAheadBuffer.count > 1 {
            // Retry with just the newly typed character
            typeAheadBuffer = chars
            let shortNeedle = chars.lowercased()
            if let match = pool.first(where: { $0.name.lowercased().hasPrefix(shortNeedle) }) {
                selectedNodeIDs = [match.nodeID]
            }
        }
    }

    // MARK: - Directory Loading & Navigation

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

            // Refresh any currently expanded subfolders in List View
            if !expandedFolders.isEmpty {
                var refreshedChildren: [UInt32: [AFPFileInfo]] = [:]
                for folderID in expandedFolders {
                    if let sub = try? await client.enumerate(volumeID: volumeID, directoryID: folderID) {
                        refreshedChildren[folderID] = sub
                    }
                }
                if gen == loadGeneration {
                    expandedChildren = refreshedChildren
                }
            }
            rebuildListRows()

            let validIDs = Set(items.map(\.nodeID)).union(listRows.map { $0.item.nodeID })
            selectedNodeIDs = selectedNodeIDs.intersection(validIDs)

            // Fetch the directory's own FinderInfo (window rect, view mode, parentDirID)
            if let dirInfo = try? await client.getFileDirParams(
                volumeID: volumeID,
                directoryID: targetDirID,
                path: ""
            ), gen == loadGeneration {
                directoryFinderInfo = dirInfo.finderInfo
                if dirInfo.parentDirectoryID != 0 {
                    parentDirectoryID = dirInfo.parentDirectoryID
                }
                if !initialViewModeApplied, let fi = dirInfo.finderInfo {
                    initialViewModeApplied = true
                    if fi.dirViewMode >= 2 {
                        viewMode = .list
                    }
                }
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

    func rebuildListRows() {
        var rows: [ListRow] = []
        var visited: Set<UInt32> = [currentDirectoryID]

        func appendRows(from list: [AFPFileInfo], parentDirID: UInt32, depth: Int) {
            for item in list {
                rows.append(ListRow(item: item, parentDirectoryID: parentDirID, depth: depth))
                if item.isDirectory, expandedFolders.contains(item.nodeID), depth < 16 {
                    guard visited.insert(item.nodeID).inserted else { continue }
                    if let rawChildren = expandedChildren[item.nodeID] {
                        let sortedChildren = sortItems(rawChildren)
                        appendRows(from: sortedChildren, parentDirID: item.nodeID, depth: depth + 1)
                    }
                }
            }
        }

        appendRows(from: items, parentDirID: currentDirectoryID, depth: 0)
        listRows = rows
    }

    func toggleFolderExpanded(_ folder: AFPFileInfo) {
        guard folder.isDirectory else { return }
        let folderID = folder.nodeID
        if expandedFolders.contains(folderID) {
            expandedFolders.remove(folderID)
            rebuildListRows()
            return
        }

        expandedFolders.insert(folderID)
        if expandedChildren[folderID] != nil {
            rebuildListRows()
            return
        }

        loadingFolders.insert(folderID)
        rebuildListRows()
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let children = try await self.client.enumerate(
                    volumeID: self.volumeID,
                    directoryID: folderID
                )
                self.expandedChildren[folderID] = children
            } catch {
                self.expandedFolders.remove(folderID)
                self.onError?(error.localizedDescription)
            }
            self.loadingFolders.remove(folderID)
            self.rebuildListRows()
        }
    }

    func openFolderInNewWindow(_ item: AFPFileInfo, appState: AppState) {
        guard item.isDirectory else { return }

        if let existing = appState.browserSessions.first(where: {
            $0.isOpen
                && ObjectIdentifier($0.client) == ObjectIdentifier(self.client)
                && $0.volumeID == self.volumeID
                && $0.currentDirectoryID == item.nodeID
        }) {
            SetWindowFocus.now("###browser_\(existing.id)")
            return
        }

        let newSession = BrowserSession(
            client: client,
            volumeID: volumeID,
            volumeName: volumeName,
            serverName: serverName,
            volumePassword: volumePassword,
            isReadOnly: isReadOnly
        )
        newSession.currentDirectoryID = item.nodeID
        newSession.parentDirectoryID = directoryID(for: item)
        newSession.pathComponents = pathComponents + [item.name]
        newSession.onError = onError
        appState.browserSessions.append(newSession)
        newSession.refresh()
    }

    func openEnclosingFolder(appState: AppState) {
        guard canOpenEnclosingFolder else { return }
        let targetParentID = parentDirectoryID != 0 ? parentDirectoryID : 2

        if let existing = appState.browserSessions.first(where: {
            $0.isOpen
                && ObjectIdentifier($0.client) == ObjectIdentifier(self.client)
                && $0.volumeID == self.volumeID
                && $0.currentDirectoryID == targetParentID
        }) {
            SetWindowFocus.now("###browser_\(existing.id)")
            return
        }

        let parentSession = BrowserSession(
            client: client,
            volumeID: volumeID,
            volumeName: volumeName,
            serverName: serverName,
            volumePassword: volumePassword,
            isReadOnly: isReadOnly
        )
        parentSession.currentDirectoryID = targetParentID
        parentSession.pathComponents = Array(pathComponents.dropLast())
        parentSession.onError = onError
        appState.browserSessions.append(parentSession)
        parentSession.refresh()
    }

    func navigateInto(_ item: AFPFileInfo) {
        guard item.isDirectory else { return }

        directoryStack.append((
            directoryID: currentDirectoryID,
            pathComponents: pathComponents
        ))

        parentDirectoryID = currentDirectoryID
        currentDirectoryID = item.nodeID
        pathComponents.append(item.name)
        selectedNodeIDs.removeAll()
        expandedFolders.removeAll()
        expandedChildren.removeAll()
        draggingIndex = -1
        dragHoverFolderIndex = -1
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
        selectedNodeIDs.removeAll()
        expandedFolders.removeAll()
        expandedChildren.removeAll()
        draggingIndex = -1
        dragHoverFolderIndex = -1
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
            if a.isDirectory != b.isDirectory {
                return a.isDirectory
            }
            let result: Bool
            switch sortColumn {
            case .name:
                result = a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
            case .size:
                result = (a.dataForkLength + a.resourceForkLength) < (b.dataForkLength + b.resourceForkLength)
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
        rebuildListRows()
    }

    // MARK: - Clean Up Icons (Mac OS 9 View -> Clean Up)

    func cleanUpIcons(columns: Int = 5) {
        guard !items.isEmpty else { return }
        let cols = max(1, columns)
        let targetDirID = currentDirectoryID
        var updates: [(name: String, finderInfo: FinderInfo)] = []

        for idx in 0..<items.count {
            let row = idx / cols
            let col = idx % cols
            let h = Self.clampInt16(Float(col) * 90.0 + 16.0)
            let v = Self.clampInt16(Float(row) * 72.0 + 12.0)
            var fi = items[idx].finderInfo ?? FinderInfo(isDirectory: items[idx].isDirectory)
            fi.location = (v: v, h: h)
            items[idx].finderInfo = fi
            updates.append((name: items[idx].name, finderInfo: fi))
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            for entry in updates {
                try? await self.client.setFileDirParams(
                    volumeID: self.volumeID,
                    directoryID: targetDirID,
                    path: entry.name,
                    finderInfo: entry.finderInfo
                )
            }
        }
    }

    // MARK: - Window Rect Persistence

    static func clampInt16(_ value: Float) -> Int16 {
        guard value.isFinite else { return 0 }
        let clamped = max(Float(Int16.min), min(Float(Int16.max), value))
        return Int16(clamped)
    }

    func updateWindowRect(pos: ImVec2, size: ImVec2) {
        lastScreenRect = (minX: pos.x, minY: pos.y, maxX: pos.x + size.x, maxY: pos.y + size.y)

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

    // MARK: - Modal & Viewer State

    @State var showNewFolderDialog: Bool = false
    @State var showRenameDialog: Bool = false
    @State var showDeleteDialog: Bool = false
    @State var newFolderName: String = ""
    @State var renameName: String = ""
    @State var operationError: String = ""
    @State var isOperationRunning: Bool = false
    @State var shouldCloseActiveModal: Bool = false

    /// Content viewer (Text + SimpleText styl + Image/PICT preview)
    @State var showTextViewer: Bool = false
    @State var textViewerFileName: String = ""
    @State var textViewerContent: String = ""
    @State var textViewerEncoding: Int32 = 0  // 0 = Auto, 1 = MacRoman, 2 = UTF-8
    @State var textViewerTotalSize: Int64 = 0
    @State var textViewerIsTruncated: Bool = false
    @State var textViewerIsLoading: Bool = false
    @State var textViewerImageFitToWindow: Bool = true
    @State var textViewerShowStyled: Bool = true
    var textViewerItem: AFPFileInfo?
    var textViewerRawData: Data = Data()
    var textViewerImageTextureID: ImTextureID = ImTextureID_Invalid
    var textViewerImageSize: ImVec2 = ImVec2(0, 0)
    var textViewerImageRGBA: [UInt8] = []
    var textViewerImageFormatLabel: String = ""
    var textViewerStyledDocument: DecodedMacStyledText?

    /// ResEdit-style Resource Viewer
    @State var showResourceViewer: Bool = false
    @State var resourceViewerFileName: String = ""
    @State var resourceViewerData: Data = Data()
    @State var resourceViewerIsLoading: Bool = false
    @State var resourceViewerSelectedTypeIndex: Int32 = 0
    @State var resourceViewerSelectedResIndex: Int32 = 0
    @State var resourceViewerShowHex: Bool = false
    @State var resourceViewerPICTFitToWindow: Bool = true
    @State var resourceViewerStylShowTable: Bool = false
    private(set) var resourceViewerParsed: [ResourceFork.Resource] = []
    private(set) var resourceViewerTypes: [(type: String, count: Int)] = []
    private(set) var resourceViewerHexDump: String = ""
    private(set) var resourceViewerSelectedHex: String = ""
    private(set) var resourceViewerSelectedDecoded: String = ""
    private(set) var resourceViewerPreviewKind: ResourcePreviewKind = .none
    private(set) var resourceViewerDecodedSound: DecodedMacSound?
    private(set) var resourceViewerSoundPeaks: [(min: Float, max: Float)] = []
    private(set) var resourceViewerDecodedPICT: DecodedPICT?
    private(set) var resourceViewerPreviewRGBA: [UInt8] = []
    private(set) var resourceViewerStyledDocument: DecodedMacStyledText?
    private(set) var resourceViewerStyleRecords: [MacStyleRecord] = []
    let resourceSoundPlayer = MacSoundPlayer()
    var resourceViewerPreviewTextureID: ImTextureID = ImTextureID_Invalid
    var resourceViewerPreviewImageSize: ImVec2 = ImVec2(0, 0)
    private var lastSelectedResKey: String = ""

    /// File transfer progress & telemetry
    @State var isTransferring: Bool = false
    @State var transferFileName: String = ""
    @State var transferProgress: Float = 0
    @State var transferBytesDone: Int64 = 0
    @State var transferBytesTotal: Int64 = 0
    @State var transferRateBytesPerSec: Double = 0
    @State var transferStatusLabel: String = "Transferring..."

    func cancelTransfer() {
        transferTask?.cancel()
    }

    // MARK: - Basic File Operations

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

    func deleteItems(_ targetItems: [AFPFileInfo]) {
        guard !targetItems.isEmpty, !isOperationRunning else { return }
        isOperationRunning = true
        operationError = ""
        let pairs: [(item: AFPFileInfo, parentDirID: UInt32)] = targetItems.map {
            ($0, directoryID(for: $0))
        }
        Task { @MainActor in
            do {
                for pair in pairs {
                    try await Self.deleteRecursive(
                        client: client,
                        volumeID: volumeID,
                        parentDirID: pair.parentDirID,
                        item: pair.item,
                        depth: 0
                    )
                    selectedNodeIDs.remove(pair.item.nodeID)
                }
                shouldCloseActiveModal = true
                try await loadDirectory()
            } catch {
                operationError = error.localizedDescription
            }
            isOperationRunning = false
        }
    }

    nonisolated private static func deleteRecursive(
        client: AFPClient,
        volumeID: UInt16,
        parentDirID: UInt32,
        item: AFPFileInfo,
        depth: Int
    ) async throws {
        guard depth < maxRecursionDepth else {
            throw BrowserTransferError.maxDepthExceeded
        }
        if item.isDirectory {
            let children = try await client.enumerate(volumeID: volumeID, directoryID: item.nodeID)
            for child in children {
                try await deleteRecursive(
                    client: client,
                    volumeID: volumeID,
                    parentDirID: item.nodeID,
                    item: child,
                    depth: depth + 1
                )
            }
        }
        try await client.delete(volumeID: volumeID, directoryID: parentDirID, path: item.name)
    }

    func renameItem(_ item: AFPFileInfo, to newName: String, completion: (@MainActor (Bool) -> Void)? = nil) {
        let trimmed = newName.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed != item.name, !isOperationRunning else {
            completion?(false)
            return
        }
        isOperationRunning = true
        operationError = ""
        let targetDirID = directoryID(for: item)
        Task { @MainActor in
            var succeeded = false
            do {
                try await client.rename(
                    volumeID: volumeID,
                    directoryID: targetDirID,
                    oldPath: item.name,
                    newName: trimmed
                )
                shouldCloseActiveModal = true
                succeeded = true
                try await loadDirectory()
            } catch {
                operationError = error.localizedDescription
                onError?(error.localizedDescription)
            }
            isOperationRunning = false
            completion?(succeeded)
        }
    }

    // MARK: - Move Items (Drag into folder / Cross-window drag)

    func moveItems(
        _ itemsToMove: [AFPFileInfo],
        from sourceDirID: UInt32,
        to destDirID: UInt32,
        sourceSession: BrowserSession? = nil
    ) {
        guard !itemsToMove.isEmpty, sourceDirID != destDirID else { return }
        let filtered = itemsToMove.filter { $0.nodeID != destDirID }
        guard !filtered.isEmpty else { return }

        Task { @MainActor [weak self, weak sourceSession] in
            guard let self else { return }
            do {
                for item in filtered {
                    try await self.client.moveAndRename(
                        volumeID: self.volumeID,
                        sourceDirectoryID: sourceDirID,
                        destDirectoryID: destDirID,
                        sourcePath: item.name,
                        destPath: "",
                        newName: item.name
                    )
                }
                self.refresh()
                if let src = sourceSession, src !== self {
                    src.refresh()
                }
            } catch {
                self.onError?(error.localizedDescription)
            }
        }
    }

    // MARK: - Duplicate & Server-Side Copy / Paste

    func duplicateItems(_ targetItems: [AFPFileInfo]) {
        guard !targetItems.isEmpty, !isTransferring else { return }
        let sourceDirID = directoryID(for: targetItems[0])
        let clip = FileClipboard(
            client: client,
            volumeID: volumeID,
            sourceDirectoryID: sourceDirID,
            items: targetItems
        )
        pasteItems(from: clip, destDirID: sourceDirID, preferCopySuffix: true)
    }

    func pasteItems(from clipboard: FileClipboard, destDirID: UInt32? = nil, preferCopySuffix: Bool = false) {
        guard !clipboard.items.isEmpty, !isTransferring else { return }
        let targetDirID = destDirID ?? currentDirectoryID
        let existingNames = Set(allItems.map { $0.name.lowercased() })

        isTransferring = true
        operationError = ""
        transferStatusLabel = preferCopySuffix ? "Duplicating..." : "Copying..."
        transferFileName = clipboard.items.first?.name ?? ""
        transferProgress = 0
        transferBytesDone = 0
        transferBytesTotal = clipboard.items.reduce(0) { $0 + max(0, $1.dataForkLength) + max(0, $1.resourceForkLength) }
        transferRateBytesPerSec = 0

        let srcClient = clipboard.client
        let srcVolID = clipboard.volumeID
        let srcDirID = clipboard.sourceDirectoryID
        let dstClient = self.client
        let dstVolID = self.volumeID
        let itemsToCopy = clipboard.items
        let startTime = Date()

        let onProgress: @Sendable (String, Int64, Int64) -> Void = { [weak self] name, done, total in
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
            var usedNames = existingNames
            var completedBytes: Int64 = 0
            let totalBytes = itemsToCopy.reduce(Int64(0)) { $0 + max(0, $1.dataForkLength) + max(0, $1.resourceForkLength) }
            do {
                for item in itemsToCopy {
                    try Task.checkCancellation()
                    let needsRename = preferCopySuffix
                        || (ObjectIdentifier(srcClient) == ObjectIdentifier(dstClient) && srcVolID == dstVolID && srcDirID == targetDirID)
                        || usedNames.contains(item.name.lowercased())
                    let destName = needsRename
                        ? Self.uniqueCopyName(base: item.name, existingLowercased: usedNames)
                        : item.name
                    usedNames.insert(destName.lowercased())

                    try await Self.copyItemRemote(
                        srcClient: srcClient, srcVolID: srcVolID, srcDirID: srcDirID,
                        dstClient: dstClient, dstVolID: dstVolID, dstDirID: targetDirID,
                        item: item, destName: destName, depth: 0,
                        completedBytes: &completedBytes, totalBytes: totalBytes,
                        onProgress: onProgress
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
                self?.transferTask = nil
            }
        }
    }

    nonisolated private static func uniqueCopyName(base: String, existingLowercased: Set<String>) -> String {
        let candidate1 = "\(base) copy"
        if !existingLowercased.contains(candidate1.lowercased()) {
            return candidate1
        }
        var n = 2
        while n < 10_000 {
            let candidate = "\(base) copy \(n)"
            if !existingLowercased.contains(candidate.lowercased()) {
                return candidate
            }
            n += 1
        }
        return "\(base) copy \(UUID().uuidString.prefix(4))"
    }

    nonisolated private static func copyItemRemote(
        srcClient: AFPClient, srcVolID: UInt16, srcDirID: UInt32,
        dstClient: AFPClient, dstVolID: UInt16, dstDirID: UInt32,
        item: AFPFileInfo, destName: String, depth: Int,
        completedBytes: inout Int64, totalBytes: Int64,
        onProgress: @Sendable (String, Int64, Int64) -> Void
    ) async throws {
        guard depth < maxRecursionDepth else {
            throw BrowserTransferError.maxDepthExceeded
        }
        try Task.checkCancellation()

        if item.isDirectory {
            let newDirID = try await dstClient.createDirectory(
                volumeID: dstVolID,
                directoryID: dstDirID,
                name: destName
            )
            let children = try await srcClient.enumerate(volumeID: srcVolID, directoryID: item.nodeID)
            for child in children {
                try await copyItemRemote(
                    srcClient: srcClient, srcVolID: srcVolID, srcDirID: item.nodeID,
                    dstClient: dstClient, dstVolID: dstVolID, dstDirID: newDirID,
                    item: child, destName: child.name, depth: depth + 1,
                    completedBytes: &completedBytes, totalBytes: totalBytes,
                    onProgress: onProgress
                )
            }
            return
        }

        guard item.dataForkLength >= 0, item.dataForkLength <= Int64(Int32.max),
              item.resourceForkLength >= 0, item.resourceForkLength <= Int64(Int32.max) else {
            throw BrowserTransferError.fileTooLarge(max(item.dataForkLength, item.resourceForkLength))
        }

        try await dstClient.createFile(volumeID: dstVolID, directoryID: dstDirID, name: destName)

        let writeChunkSize = Int32(max(1, await dstClient.maximumWriteSize))
        for (isRes, forkLen) in [(false, Int32(item.dataForkLength)), (true, Int32(item.resourceForkLength))] where forkLen > 0 {
            let srcFork = try await srcClient.openFork(
                volumeID: srcVolID, directoryID: srcDirID, path: item.name,
                resourceFork: isRes, accessMode: .readOnly
            )
            let dstFork: UInt16
            do {
                dstFork = try await dstClient.openFork(
                    volumeID: dstVolID, directoryID: dstDirID, path: destName,
                    resourceFork: isRes, accessMode: .write
                )
            } catch {
                try? await srcClient.closeFork(srcFork)
                throw error
            }
            do {
                var offset: Int32 = 0
                while offset < forkLen {
                    try Task.checkCancellation()
                    let toRead = min(writeChunkSize, forkLen - offset)
                    let chunk = try await srcClient.read(forkRefNum: srcFork, offset: offset, length: toRead)
                    if chunk.isEmpty { break }
                    _ = try await dstClient.write(forkRefNum: dstFork, offset: offset, data: chunk)
                    offset += Int32(chunk.count)
                    completedBytes += Int64(chunk.count)
                    onProgress(destName, completedBytes, totalBytes)
                }
                try await dstClient.flushFork(dstFork)
                try? await dstClient.closeFork(dstFork)
                try? await srcClient.closeFork(srcFork)
            } catch {
                try? await dstClient.closeFork(dstFork)
                try? await srcClient.closeFork(srcFork)
                throw error
            }
        }

        if let fi = item.finderInfo {
            try? await dstClient.setFileDirParams(
                volumeID: dstVolID, directoryID: dstDirID, path: destName, finderInfo: fi
            )
        }
    }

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
                        onStatus: onStatus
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
                self?.transferTask = nil
            }
        }
    }

    func uploadFile(from localURL: URL, autoDecodeArchives: Bool = false) {
        uploadURLs([localURL], autoDecodeArchives: autoDecodeArchives)
    }

    /// Attempt to decode a local `.bin` (MacBinary) or `.hqx` (BinHex 4.0) file before AFP upload.
    /// Returns `nil` for directories, oversized files (>64 MB), or non-archive `.bin` files.
    nonisolated private static func tryDecodeLocalArchiveForUpload(_ url: URL) -> ClassicMacFile? {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
            return nil
        }
        let ext = url.pathExtension.lowercased()
        guard ext == "bin" || ext == "macbin" || ext == "hqx" else { return nil }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attrs[.size] as? NSNumber)?.int64Value,
              size > 0, size <= 64 * 1024 * 1024,
              let raw = try? Data(contentsOf: url) else {
            return nil
        }
        if ext == "hqx" || BinHex4.isBinHex(raw) {
            return try? BinHex4.decode(raw)
        }
        if MacBinary.detectVersion(raw) != nil {
            return try? MacBinary.decode(raw)
        }
        return nil
    }

    nonisolated private static func uniqueRemoteName(base: String, usedLowercased: inout Set<String>) -> String {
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
                    let safeName = DiskImageSession.safeLocalName(decoded.filename)
                    let outURL = try DiskImageSession.resolveSafeExtractionURL(
                        canonicalRootPath: canonicalRoot,
                        parentURL: localDir,
                        componentName: safeName,
                        isDirectory: false
                    )
                    try DiskImageSession.writeClassicMacFileLocally(decoded, to: outURL)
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
                        componentName: DiskImageSession.safeLocalName(baseFolderName),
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
        let total = max(0, item.dataForkLength) + max(0, item.resourceForkLength)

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
                try encoded.write(to: localURL, options: .atomic)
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
        guard !hfsItems.isEmpty, !isReadOnly, !isTransferring else { return }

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
                        sum += measureHFS(volume.contents(ofDirectoryID: it.nodeID), depth: depth + 1)
                    } else {
                        sum += it.dataForkLength + it.resourceForkLength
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

    nonisolated private static func readCompleteFork(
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
                let size = ((try? fm.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value ?? 0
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
        onStatus: @escaping @Sendable (String, Int64, Int64) -> Void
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
                    onStatus: onStatus
                )
            }
            return
        }

        if autoDecodeArchives, let decoded = Self.tryDecodeLocalArchiveForUpload(localURL) {
            let destName = Self.uniqueRemoteName(base: decoded.filename, usedLowercased: &usedLowercasedNames)
            try await Self.uploadClassicMacFile(
                client: client,
                volumeID: volumeID,
                directoryID: directoryID,
                file: decoded,
                remoteName: destName,
                totalBytes: max(totalBytes, Int64(decoded.dataFork.count + decoded.resourceFork.count)),
                doneBytes: &doneBytes,
                onStatus: onStatus
            )
            return
        }

        let remoteFileName = usedLowercasedNames.contains(name.lowercased())
            ? Self.uniqueRemoteName(base: name, usedLowercased: &usedLowercasedNames)
            : { usedLowercasedNames.insert(name.lowercased()); return name }()

        let attrs = try FileManager.default.attributesOfItem(atPath: localURL.path)
        let fileSize64 = (attrs[.size] as? NSNumber)?.int64Value ?? 0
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

    nonisolated private static let maxRecursionDepth = 64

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

    // MARK: - File Content Reading & Text/Image Viewer

    /// Read up to `length` bytes of a file's data or resource fork in chunks
    func readFork(_ item: AFPFileInfo, resourceFork: Bool, maxLength: Int) async -> Data? {
        guard !item.isDirectory else { return nil }
        let forkLen = resourceFork ? item.resourceForkLength : item.dataForkLength
        let dirID = directoryID(for: item)
        do {
            let forkRef = try await client.openFork(
                volumeID: volumeID,
                directoryID: dirID,
                path: item.name,
                resourceFork: resourceFork,
                accessMode: .readOnly
            )
            do {
                let capped = min(Int64(max(0, maxLength)), max(0, forkLen))
                let totalToRead = Int32(min(capped, Int64(Int32.max)))
                var result = Data()
                result.reserveCapacity(Int(totalToRead))
                var offset: Int32 = 0
                let chunkSize: Int32 = 65536
                while offset < totalToRead {
                    try Task.checkCancellation()
                    let toRead = min(chunkSize, totalToRead - offset)
                    let chunk = try await client.read(forkRefNum: forkRef, offset: offset, length: toRead)
                    if chunk.isEmpty { break }
                    result.append(chunk)
                    offset += Int32(chunk.count)
                }
                try? await client.closeFork(forkRef)
                return result
            } catch {
                try? await client.closeFork(forkRef)
                throw error
            }
        } catch {
            return nil
        }
    }

    func readFileHead(_ item: AFPFileInfo, length: Int = 4096) async -> Data? {
        await readFork(item, resourceFork: false, maxLength: length)
    }

    func openContentViewer(for item: AFPFileInfo, fullFile: Bool = false) {
        guard !item.isDirectory else { return }
        viewerTask?.cancel()
        destroyContentViewerTexture()

        textViewerItem = item
        textViewerFileName = item.name
        textViewerTotalSize = item.dataForkLength
        textViewerContent = ""
        textViewerRawData = Data()
        textViewerStyledDocument = nil
        textViewerShowStyled = true
        textViewerImageFitToWindow = true
        textViewerImageFormatLabel = ""
        textViewerIsTruncated = false
        textViewerIsLoading = true
        showTextViewer = true

        let isLikelyImage = Self.isLikelyImageItem(item)
        let isLikelyPICT = Self.isLikelyPICTItem(item)
        let capBytes = fullFile
            ? 16 * 1024 * 1024
            : ((isLikelyImage || isLikelyPICT) ? 8 * 1024 * 1024 : 256 * 1024)

        viewerTask = Task { @MainActor [weak self] in
            guard let self else { return }
            guard let data = await self.readFork(item, resourceFork: false, maxLength: capBytes),
                  !Task.isCancelled else {
                self.textViewerIsLoading = false
                return
            }

            self.textViewerRawData = data
            self.textViewerIsTruncated = Int64(data.count) < item.dataForkLength

            // 1. Classic Mac QuickDraw PICT file (512-byte header or raw PICT)
            if (isLikelyPICT || MacPICTDecoder.looksLikePICT(data)),
               let decoded = Self.decodeAndUploadPICT(data, hasFileHeader: nil) {
                self.textViewerImageTextureID = decoded.texID
                self.textViewerImageSize = ImVec2(Float(decoded.width), Float(decoded.height))
                self.textViewerImageRGBA = decoded.rgba
                self.textViewerImageFormatLabel = decoded.formatLabel
                self.textViewerIsLoading = false
                return
            }

            // 2. Standard raster images (PNG, JPEG, GIF, BMP, TIFF)
            if (Self.looksLikeImageData(data) || isLikelyImage),
               let (rgba, w, h) = PlatformBridge.decodeImage(data),
               let texID = Self.uploadRGBATexture(rgba, width: w, height: h) {
                self.textViewerImageTextureID = texID
                self.textViewerImageSize = ImVec2(Float(w), Float(h))
                self.textViewerImageRGBA = rgba
                self.textViewerImageFormatLabel = Self.detectStandardImageFormat(data)
                self.textViewerIsLoading = false
                return
            }

            // 3. Text file — also inspect resource fork for SimpleText/TeachText 'styl' resource
            self.decodeTextViewerContent()
            if item.resourceForkLength > 0,
               let rsrcData = await self.readFork(item, resourceFork: true, maxLength: 1024 * 1024),
               !Task.isCancelled,
               let parsed = ResourceFork.parse(rsrcData) {
                let stylResources = parsed.filter { $0.type.stringValue == "styl" }
                if let stylRes = stylResources.first(where: { $0.id == 128 }) ?? stylResources.first,
                   let styled = MacStyledTextDecoder.decode(textData: data, stylData: stylRes.data),
                   !styled.runs.isEmpty {
                    self.textViewerStyledDocument = styled
                    self.textViewerShowStyled = true
                }
            }
            self.textViewerIsLoading = false
        }
    }

    /// Directly load a QuickDraw PICT image into the Content Viewer (used for previews & screenshot QA).
    func setContentViewerPICT(_ data: Data, fileName: String) {
        viewerTask?.cancel()
        destroyContentViewerTexture()
        textViewerItem = nil
        textViewerFileName = fileName
        textViewerRawData = data
        textViewerTotalSize = Int64(data.count)
        textViewerContent = ""
        textViewerStyledDocument = nil
        textViewerIsTruncated = false
        textViewerIsLoading = false
        textViewerImageFitToWindow = true
        if let decoded = Self.decodeAndUploadPICT(data, hasFileHeader: nil) {
            textViewerImageTextureID = decoded.texID
            textViewerImageSize = ImVec2(Float(decoded.width), Float(decoded.height))
            textViewerImageRGBA = decoded.rgba
            textViewerImageFormatLabel = decoded.formatLabel
        }
        showTextViewer = true
    }

    /// Directly load a SimpleText / TeachText TEXT + styl pair into the Content Viewer.
    func setContentViewerStyledText(textData: Data, stylData: Data, fileName: String) {
        viewerTask?.cancel()
        destroyContentViewerTexture()
        textViewerItem = nil
        textViewerFileName = fileName
        textViewerRawData = textData
        textViewerTotalSize = Int64(textData.count)
        textViewerEncoding = 1 // MacRoman
        textViewerIsTruncated = false
        textViewerIsLoading = false
        decodeTextViewerContent()
        textViewerStyledDocument = MacStyledTextDecoder.decode(textData: textData, stylData: stylData)
        textViewerShowStyled = (textViewerStyledDocument != nil)
        showTextViewer = true
    }

    /// Export the currently displayed image (PICT/PNG/etc.) to a PNG file on disk.
    @discardableResult
    func exportContentViewerImagePNG(to url: URL) -> Bool {
        let w = Int(textViewerImageSize.x)
        let h = Int(textViewerImageSize.y)
        guard !textViewerImageRGBA.isEmpty, w > 0, h > 0 else { return false }
        return PlatformBridge.writePNG(rgba: textViewerImageRGBA, width: w, height: h, to: url)
    }

    func decodeTextViewerContent() {
        let data = textViewerRawData
        let decoded: String
        switch textViewerEncoding {
        case 1:
            decoded = MacRomanCodec.decode(data) ?? String(data: data, encoding: .macOSRoman) ?? "(binary data, \(data.count) bytes)"
        case 2:
            decoded = String(data: data, encoding: .utf8) ?? "(not valid UTF-8, \(data.count) bytes)"
        default:
            decoded = String(data: data, encoding: .utf8)
                ?? MacRomanCodec.decode(data)
                ?? String(data: data, encoding: .macOSRoman)
                ?? "(binary data, \(data.count) bytes)"
        }
        textViewerContent = decoded
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    func closeContentViewer() {
        viewerTask?.cancel()
        viewerTask = nil
        showTextViewer = false
        textViewerRawData = Data()
        textViewerContent = ""
        textViewerStyledDocument = nil
        textViewerImageFormatLabel = ""
        destroyContentViewerTexture()
    }

    private func destroyContentViewerTexture() {
        textViewerImageRGBA = []
        if textViewerImageTextureID != ImTextureID_Invalid {
            let tex = textViewerImageTextureID
            textViewerImageTextureID = ImTextureID_Invalid
            textViewerImageSize = ImVec2(0, 0)
            DeferredActionQueue.shared.enqueue {
                CImGui_DestroyTexture(tex)
            }
        }
    }

    private static func isLikelyPICTItem(_ item: AFPFileInfo) -> Bool {
        if let type = item.finderInfo?.fileType.stringValue, type == "PICT" {
            return true
        }
        let ext = (item.name as NSString).pathExtension.lowercased()
        return ext == "pict" || ext == "pct"
    }

    private static func isLikelyImageItem(_ item: AFPFileInfo) -> Bool {
        if isLikelyPICTItem(item) { return true }
        if let type = item.finderInfo?.fileType.stringValue {
            if ["PNGf", "JPEG", "GIFf", "BMPf", "TIFF"].contains(type) { return true }
        }
        let ext = (item.name as NSString).pathExtension.lowercased()
        return ["png", "jpg", "jpeg", "gif", "bmp", "tif", "tiff", "pict", "pct"].contains(ext)
    }

    private static func looksLikeImageData(_ data: Data) -> Bool {
        guard data.count >= 4 else { return false }
        if data[0] == 0x89 && data[1] == 0x50 && data[2] == 0x4E && data[3] == 0x47 { return true } // PNG
        if data[0] == 0xFF && data[1] == 0xD8 && data[2] == 0xFF { return true } // JPEG
        if data[0] == 0x47 && data[1] == 0x49 && data[2] == 0x46 && data[3] == 0x38 { return true } // GIF
        if data[0] == 0x42 && data[1] == 0x4D { return true } // BMP
        if (data[0] == 0x49 && data[1] == 0x49 && data[2] == 0x2A && data[3] == 0x00)
            || (data[0] == 0x4D && data[1] == 0x4D && data[2] == 0x00 && data[3] == 0x2A) { return true } // TIFF
        return MacPICTDecoder.looksLikePICT(data)
    }

    private static func detectStandardImageFormat(_ data: Data) -> String {
        guard data.count >= 4 else { return "Image" }
        if data[0] == 0x89 && data[1] == 0x50 && data[2] == 0x4E && data[3] == 0x47 { return "PNG" }
        if data[0] == 0xFF && data[1] == 0xD8 && data[2] == 0xFF { return "JPEG" }
        if data[0] == 0x47 && data[1] == 0x49 && data[2] == 0x46 { return "GIF" }
        if data[0] == 0x42 && data[1] == 0x4D { return "BMP" }
        if (data[0] == 0x49 && data[1] == 0x49) || (data[0] == 0x4D && data[1] == 0x4D) { return "TIFF" }
        return "Image"
    }

    private static func uploadRGBATexture(_ rgba: [UInt8], width: Int, height: Int) -> ImTextureID? {
        guard width > 0, height > 0, width <= 4096, height <= 4096,
              rgba.count >= width * height * 4 else {
            return nil
        }
        let texID = rgba.withUnsafeBufferPointer { ptr in
            CImGui_CreateTextureRGBA(ptr.baseAddress, Int32(width), Int32(height))
        }
        return texID != ImTextureID_Invalid ? texID : nil
    }

    private static func decodeAndUploadPICT(
        _ data: Data,
        hasFileHeader: Bool?
    ) -> (texID: ImTextureID, width: Int, height: Int, rgba: [UInt8], pict: DecodedPICT, formatLabel: String)? {
        guard let pict = MacPICTDecoder.decode(data, hasFileHeader: hasFileHeader) else { return nil }
        var finalRGBA = pict.rgba
        var finalW = pict.width
        var finalH = pict.height
        var formatLabel = pict.isExtendedV2 ? "PICT v2 (Extended)" : "PICT v\(pict.version)"

        if let embedded = pict.embeddedImageData,
           let decoded = PlatformBridge.decodeImage(embedded),
           decoded.width > 0, decoded.height > 0 {
            finalRGBA = decoded.rgba
            finalW = decoded.width
            finalH = decoded.height
            if let fmt = pict.embeddedImageFormat {
                formatLabel = "PICT v\(pict.version) (QuickTime \(fmt))"
            }
        } else if let fmt = pict.embeddedImageFormat {
            formatLabel = "PICT v\(pict.version) (\(fmt))"
        }

        guard let texID = uploadRGBATexture(finalRGBA, width: finalW, height: finalH) else { return nil }
        return (texID, finalW, finalH, finalRGBA, pict, formatLabel)
    }

    // MARK: - ResEdit-Style Resource Viewer

    func openResourceViewer(for item: AFPFileInfo) {
        guard !item.isDirectory else { return }
        resourceTask?.cancel()
        destroyResourcePreviewTexture()

        resourceViewerFileName = item.name
        resourceViewerData = Data()
        resourceViewerParsed = []
        resourceViewerTypes = []
        resourceViewerHexDump = ""
        resourceViewerSelectedHex = ""
        resourceViewerSelectedDecoded = ""
        resourceViewerSelectedTypeIndex = 0
        resourceViewerSelectedResIndex = 0
        lastSelectedResKey = ""
        resourceViewerIsLoading = true
        showResourceViewer = true

        resourceTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let data = await self.readFork(item, resourceFork: true, maxLength: 4 * 1024 * 1024) ?? Data()
            guard !Task.isCancelled else { return }
            self.setResourceViewer(data: data, fileName: item.name)
            self.resourceViewerIsLoading = false
        }
    }

    func setResourceViewer(data: Data, fileName: String) {
        destroyResourcePreviewTexture()
        resourceViewerData = data
        resourceViewerFileName = fileName
        resourceViewerHexDump = Self.buildHexDump(data, limit: 8192)
        resourceViewerSelectedTypeIndex = 0
        resourceViewerSelectedResIndex = 0
        lastSelectedResKey = ""

        if let parsed = ResourceFork.parse(data), !parsed.isEmpty {
            resourceViewerParsed = parsed
            var counts: [String: Int] = [:]
            for r in parsed {
                counts[r.type.stringValue, default: 0] += 1
            }
            resourceViewerTypes = counts
                .map { (type: $0.key, count: $0.value) }
                .sorted { $0.type.localizedCaseInsensitiveCompare($1.type) == .orderedAscending }
            updateSelectedResourcePreview()
        } else {
            resourceViewerParsed = []
            resourceViewerTypes = []
            resourceViewerSelectedHex = resourceViewerHexDump
            resourceViewerSelectedDecoded = ""
        }
        showResourceViewer = true
    }

    func resourcesForSelectedType() -> [ResourceFork.Resource] {
        let idx = Int(resourceViewerSelectedTypeIndex)
        guard idx >= 0, idx < resourceViewerTypes.count else { return [] }
        let typeStr = resourceViewerTypes[idx].type
        return resourceViewerParsed
            .filter { $0.type.stringValue == typeStr }
            .sorted { $0.id < $1.id }
    }

    func updateSelectedResourcePreview() {
        let list = resourcesForSelectedType()
        if list.isEmpty {
            lastSelectedResKey = ""
            resourceViewerSelectedHex = ""
            resourceViewerSelectedDecoded = ""
            destroyResourcePreviewTexture()
            return
        }
        if resourceViewerSelectedResIndex < 0 || Int(resourceViewerSelectedResIndex) >= list.count {
            resourceViewerSelectedResIndex = 0
        }
        let res = list[Int(resourceViewerSelectedResIndex)]
        let key = "\(res.type.stringValue)#\(res.id)"
        guard key != lastSelectedResKey else { return }
        lastSelectedResKey = key

        resourceSoundPlayer.stop()
        destroyResourcePreviewTexture()
        resourceViewerPreviewKind = .none
        resourceViewerDecodedSound = nil
        resourceViewerSoundPeaks = []
        resourceViewerDecodedPICT = nil
        resourceViewerPreviewRGBA = []
        resourceViewerStyledDocument = nil
        resourceViewerStyleRecords = []
        resourceViewerSelectedHex = Self.buildHexDump(res.data, limit: 8192)
        resourceViewerSelectedDecoded = Self.decodeResourcePreview(res)

        let typeStr = res.type.stringValue

        // 1. Classic Mac 'snd ' sound resource
        if typeStr == "snd " {
            if let decoded = MacSoundDecoder.decode(res.data) {
                resourceViewerDecodedSound = decoded
                resourceViewerSoundPeaks = decoded.waveformPeaks(bucketCount: 160)
                resourceViewerPreviewKind = .sound
            }
            return
        }

        // 2. Classic Mac 'PICT' resource (SimpleText, Scrapbook, PICT resources)
        if typeStr == "PICT" {
            if let decoded = Self.decodeAndUploadPICT(res.data, hasFileHeader: false) {
                resourceViewerDecodedPICT = decoded.pict
                resourceViewerPreviewRGBA = decoded.rgba
                resourceViewerPreviewTextureID = decoded.texID
                resourceViewerPreviewImageSize = ImVec2(Float(decoded.width), Float(decoded.height))
                resourceViewerPreviewKind = .pict
            }
            return
        }

        // 3. SimpleText / TeachText 'styl' resource (paired with sibling 'TEXT' resource if present)
        if typeStr == "styl" {
            if let records = MacStyledTextDecoder.parseStyleRecords(res.data) {
                resourceViewerStyleRecords = records
                let textCandidates = resourceViewerParsed.filter { $0.type.stringValue == "TEXT" }
                let pairedText = textCandidates.first { $0.id == res.id } ?? (textCandidates.count == 1 ? textCandidates.first : nil)
                if let textRes = pairedText {
                    resourceViewerStyledDocument = MacStyledTextDecoder.decode(textData: textRes.data, stylData: res.data)
                    resourceViewerStylShowTable = false
                } else {
                    resourceViewerStylShowTable = true
                }
                resourceViewerPreviewKind = .styledText
            }
            return
        }

        // 4. 'TEXT' resource paired with matching 'styl' resource in the same fork
        if typeStr == "TEXT" {
            if let stylRes = resourceViewerParsed.first(where: { $0.type.stringValue == "styl" && $0.id == res.id }),
               let styled = MacStyledTextDecoder.decode(textData: res.data, stylData: stylRes.data) {
                resourceViewerStyleRecords = styled.styleRecords
                resourceViewerStyledDocument = styled
                resourceViewerStylShowTable = false
                resourceViewerPreviewKind = .styledText
            }
            return
        }

        // 5. Classic Mac icon previews (ICN#, icl8, icl4, ics#, ics8, ics4)
        let iconTypes = ["ICN#", "icl8", "icl4", "ics#", "ics8", "ics4"]
        if iconTypes.contains(typeStr) {
            let maskType = typeStr.hasPrefix("ics") ? "ics#" : "ICN#"
            let maskData = (typeStr == maskType)
                ? nil
                : resourceViewerParsed.first { $0.type.stringValue == maskType && $0.id == res.id }?.data
            if let icon = MacIconParser.parseIcon(data: res.data, type: typeStr, maskData: maskData) {
                let bytes = [UInt8](icon.rgba)
                if let texID = Self.uploadRGBATexture(bytes, width: icon.width, height: icon.height) {
                    resourceViewerPreviewTextureID = texID
                    resourceViewerPreviewImageSize = ImVec2(Float(icon.width), Float(icon.height))
                    resourceViewerPreviewRGBA = bytes
                    resourceViewerPreviewKind = .icon
                }
            }
        }
    }

    @discardableResult
    func exportResourcePreviewPNG(to url: URL) -> Bool {
        let w = Int(resourceViewerPreviewImageSize.x)
        let h = Int(resourceViewerPreviewImageSize.y)
        guard !resourceViewerPreviewRGBA.isEmpty, w > 0, h > 0 else { return false }
        return PlatformBridge.writePNG(rgba: resourceViewerPreviewRGBA, width: w, height: h, to: url)
    }

    func closeResourceViewer() {
        resourceTask?.cancel()
        resourceTask = nil
        showResourceViewer = false
        resourceSoundPlayer.stop()
        resourceViewerDecodedSound = nil
        resourceViewerSoundPeaks = []
        resourceViewerDecodedPICT = nil
        resourceViewerPreviewRGBA = []
        resourceViewerStyledDocument = nil
        resourceViewerStyleRecords = []
        resourceViewerPreviewKind = .none
        destroyResourcePreviewTexture()
    }

    private func destroyResourcePreviewTexture() {
        if resourceViewerPreviewTextureID != ImTextureID_Invalid {
            let tex = resourceViewerPreviewTextureID
            resourceViewerPreviewTextureID = ImTextureID_Invalid
            resourceViewerPreviewImageSize = ImVec2(0, 0)
            DeferredActionQueue.shared.enqueue {
                CImGui_DestroyTexture(tex)
            }
        }
    }

    private static func decodeResourcePreview(_ res: ResourceFork.Resource) -> String {
        let typeStr = res.type.stringValue
        let data = res.data
        switch typeStr {
        case "TEXT":
            let text = MacRomanCodec.decode(data) ?? String(data: data, encoding: .macOSRoman) ?? ""
            return text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")

        case "STR ":
            guard !data.isEmpty else { return "(empty)" }
            let len = Int(data[0])
            guard 1 + len <= data.count else { return "(truncated Pascal string)" }
            let slice = data.subdata(in: 1..<(1 + len))
            return MacRomanCodec.decode(slice) ?? String(data: slice, encoding: .macOSRoman) ?? ""

        case "STR#":
            guard data.count >= 2 else { return "(empty)" }
            let count = Int(UInt16(data[0]) << 8 | UInt16(data[1]))
            var offset = 2
            var lines: [String] = []
            for idx in 1...max(1, min(count, 2000)) {
                guard offset < data.count else { break }
                let len = Int(data[offset])
                offset += 1
                guard offset + len <= data.count else { break }
                let slice = data.subdata(in: offset..<(offset + len))
                offset += len
                let str = MacRomanCodec.decode(slice) ?? String(data: slice, encoding: .macOSRoman) ?? ""
                lines.append("[\(idx)] \(str)")
            }
            return lines.isEmpty ? "(no strings)" : lines.joined(separator: "\n")

        case "vers":
            // Classic Mac 'vers' resource: major BCD (1), minor/bugfix BCD (1), stage (1), nonRel (1), region (2), short P-string, long P-string
            guard data.count >= 7 else { return "(invalid vers resource)" }
            let major = Int(data[0])
            let minor = Int((data[1] >> 4) & 0x0F)
            let bugfix = Int(data[1] & 0x0F)
            let stageByte = data[2]
            let stageName: String = switch stageByte {
            case 0x20: "development"
            case 0x40: "alpha"
            case 0x60: "beta"
            case 0x80: "final"
            default: String(format: "0x%02X", stageByte)
            }
            var offset = 6
            var shortVer = ""
            var longVer = ""
            if offset < data.count {
                let sLen = Int(data[offset]); offset += 1
                if offset + sLen <= data.count {
                    shortVer = MacRomanCodec.decode(data.subdata(in: offset..<(offset + sLen))) ?? ""
                    offset += sLen
                }
            }
            if offset < data.count {
                let lLen = Int(data[offset]); offset += 1
                if offset + lLen <= data.count {
                    longVer = MacRomanCodec.decode(data.subdata(in: offset..<(offset + lLen))) ?? ""
                }
            }
            var out = "Numeric version: \(major).\(minor).\(bugfix) (\(stageName))"
            if !shortVer.isEmpty { out += "\nShort version: \(shortVer)" }
            if !longVer.isEmpty { out += "\nGet Info string: \(longVer)" }
            return out

        default:
            return ""
        }
    }

    private static func buildHexDump(_ data: Data, limit: Int = 4096) -> String {
        let displaySize = min(data.count, limit)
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

    // MARK: - File Type Detection & Metadata Editing (Get Info)

    func detectFileType(_ item: AFPFileInfo) async -> (type: String, creator: String)? {
        guard let data = await readFileHead(item, length: 1024) else { return nil }
        guard !data.isEmpty else { return nil }

        if data.count >= 4 {
            let first4 = String(data: data.prefix(4), encoding: .ascii) ?? ""
            if first4.hasPrefix("%PDF") { return (type: "PDF ", creator: "CARO") }
            if first4.hasPrefix("GIF8") { return (type: "GIFf", creator: "ogle") }
            if data[0] == 0x89, data[1] == 0x50, data[2] == 0x4E, data[3] == 0x47 { return (type: "PNGf", creator: "ogle") }
            if first4.hasPrefix("SITD") || first4.hasPrefix("SIT!") { return (type: "SITD", creator: "SIT!") }
        }
        if data.count >= 8, let first8 = String(data: data.prefix(8), encoding: .ascii), first8.hasPrefix("StuffIt ") {
            return (type: "SIT5", creator: "SIT!")
        }
        // Disk Copy 4.2 header: byte 82..83 == 0x01 0x00 (private magic) and Pascal volume name <= 63 chars
        if data.count >= 84, data[0] > 0, data[0] <= 63, data[82] == 0x01, data[83] == 0x00 {
            return (type: "dImg", creator: "dCpy")
        }
        if data.count >= 2, data[0] == 0xFF, data[1] == 0xD8 { return (type: "JPEG", creator: "ogle") }
        if data.count >= 2, data[0] == 0x42, data[1] == 0x4D { return (type: "BMPf", creator: "ogle") }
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

        // Extension fallback for raw disk images / archives with no magic header in the first 1 KB
        switch (item.name as NSString).pathExtension.lowercased() {
        case "img", "dsk", "smi":
            return (type: "dImg", creator: "ddsk")
        case "sit":
            return (type: "SITD", creator: "SIT!")
        default:
            return nil
        }
    }

    func setTypeCreator(_ item: AFPFileInfo, type: String, creator: String, completion: (@MainActor (AFPFileInfo?) -> Void)? = nil) {
        let targetDirID = directoryID(for: item)
        Task { @MainActor in
            do {
                var fi = item.finderInfo ?? FinderInfo(isDirectory: item.isDirectory)
                fi.fileType = Utilities.FourCharCode(type)
                fi.creator = Utilities.FourCharCode(creator)
                try await client.setFileDirParams(
                    volumeID: volumeID,
                    directoryID: targetDirID,
                    path: item.name,
                    finderInfo: fi
                )
                try await loadDirectory()
                let refreshed = try? await client.getFileDirParams(volumeID: volumeID, directoryID: targetDirID, path: item.name)
                completion?(refreshed)
            } catch {
                operationError = error.localizedDescription
                onError?(error.localizedDescription)
                completion?(nil)
            }
        }
    }

    func setLabelColor(_ item: AFPFileInfo, colorIndex: Int, completion: (@MainActor (AFPFileInfo?) -> Void)? = nil) {
        let targetDirID = directoryID(for: item)
        Task { @MainActor in
            do {
                var fi = item.finderInfo ?? FinderInfo(isDirectory: item.isDirectory)
                fi.finderFlags.setLabelColor(colorIndex)
                try await client.setFileDirParams(
                    volumeID: volumeID,
                    directoryID: targetDirID,
                    path: item.name,
                    finderInfo: fi
                )
                try await loadDirectory()
                let refreshed = try? await client.getFileDirParams(volumeID: volumeID, directoryID: targetDirID, path: item.name)
                completion?(refreshed)
            } catch {
                operationError = error.localizedDescription
                onError?(error.localizedDescription)
                completion?(nil)
            }
        }
    }

    func setLocked(_ item: AFPFileInfo, locked: Bool, completion: (@MainActor (AFPFileInfo?) -> Void)? = nil) {
        guard !item.isDirectory else { completion?(nil); return }
        let targetDirID = directoryID(for: item)
        Task { @MainActor in
            do {
                let lockBits: AFPFileInfo.FileAttributes = [.writeInhibit, .renameInhibit, .deleteInhibit]
                try await client.setAttributes(
                    volumeID: volumeID,
                    directoryID: targetDirID,
                    path: item.name,
                    isDirectory: false,
                    attributes: lockBits,
                    set: locked
                )
                try await loadDirectory()
                let refreshed = try? await client.getFileDirParams(volumeID: volumeID, directoryID: targetDirID, path: item.name)
                completion?(refreshed)
            } catch {
                operationError = error.localizedDescription
                onError?(error.localizedDescription)
                completion?(nil)
            }
        }
    }

    func setInvisible(_ item: AFPFileInfo, invisible: Bool, completion: (@MainActor (AFPFileInfo?) -> Void)? = nil) {
        let targetDirID = directoryID(for: item)
        Task { @MainActor in
            do {
                try await client.setAttributes(
                    volumeID: volumeID,
                    directoryID: targetDirID,
                    path: item.name,
                    isDirectory: item.isDirectory,
                    attributes: .invisible,
                    set: invisible
                )
                var fi = item.finderInfo ?? FinderInfo(isDirectory: item.isDirectory)
                if invisible {
                    fi.finderFlags.insert(.isInvisible)
                } else {
                    fi.finderFlags.remove(.isInvisible)
                }
                try? await client.setFileDirParams(
                    volumeID: volumeID,
                    directoryID: targetDirID,
                    path: item.name,
                    finderInfo: fi
                )
                try await loadDirectory()
                let refreshed = try? await client.getFileDirParams(volumeID: volumeID, directoryID: targetDirID, path: item.name)
                completion?(refreshed)
            } catch {
                operationError = error.localizedDescription
                onError?(error.localizedDescription)
                completion?(nil)
            }
        }
    }
}
