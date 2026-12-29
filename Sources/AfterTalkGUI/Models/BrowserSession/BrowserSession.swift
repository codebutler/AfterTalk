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

/// Compact completion summary shown in a dismissible Mac OS 9 Platinum CDEF 21
/// placard strip inside the File Browser after a local or remote multi-layer unpack.
struct UnpackSummaryNotice: Equatable, Sendable {
    let sourceName: String
    let layerChain: String
    let filesWritten: Int
    let directoriesCreated: Int
    let totalBytes: Int64
    let warnings: [String]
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
    var allItems: [AFPFileInfo] = []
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
    var transferTask: Task<Void, Never>?
    var viewerTask: Task<Void, Never>?
    var resourceTask: Task<Void, Never>?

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

    /// List View drag-out tracking (for dragging rows onto the Network Map or another AFP window)
    var listDragCandidateNodeID: UInt32? = nil
    var listDragStartGlobalPos: ImVec2 = ImVec2(0, 0)
    var isDraggingFromListView: Bool = false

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
    /// Demo/QA hook for automated screenshot capture to open the empty-space context menu.
    var demoOpenEmptyContextMenu: Bool = false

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

        quickLook.close()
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

    /// Unified Finder-style Quick Look controller (PICT, images, SimpleText, plain text, sound, archives, fallback info)
    let quickLook = QuickLookController()

    var showTextViewer: Bool {
        get { quickLook.isOpen }
        set {
            if !newValue { quickLook.close() } else { quickLook.isOpen = true }
        }
    }

    var textViewerFileName: String {
        quickLook.fileName
    }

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
    var resourceViewerParsed: [ResourceFork.Resource] = []
    var resourceViewerTypes: [(type: String, count: Int)] = []
    var resourceViewerHexDump: String = ""
    var resourceViewerSelectedHex: String = ""
    var resourceViewerSelectedDecoded: String = ""
    var resourceViewerPreviewKind: ResourcePreviewKind = .none
    var resourceViewerDecodedSound: DecodedMacSound?
    var resourceViewerSoundPeaks: [(min: Float, max: Float)] = []
    var resourceViewerDecodedPICT: DecodedPICT?
    var resourceViewerPreviewRGBA: [UInt8] = []
    var resourceViewerStyledDocument: DecodedMacStyledText?
    var resourceViewerStyleRecords: [MacStyleRecord] = []
    let resourceSoundPlayer = MacSoundPlayer()
    var resourceViewerPreviewTextureID: ImTextureID = ImTextureID_Invalid
    var resourceViewerPreviewImageSize: ImVec2 = ImVec2(0, 0)
    var lastSelectedResKey: String = ""

    /// File transfer progress & telemetry
    @State var isTransferring: Bool = false
    @State var transferFileName: String = ""
    @State var transferDetailText: String = ""
    @State var transferProgress: Float = 0
    @State var transferBytesDone: Int64 = 0
    @State var transferBytesTotal: Int64 = 0
    @State var transferRateBytesPerSec: Double = 0
    @State var transferStatusLabel: String = "Transferring..."
    @State var unpackSummary: UnpackSummaryNotice? = nil

    func cancelTransfer() {
        transferTask?.cancel()
    }

}
