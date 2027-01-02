// BrowserSession.swift
// AfterTalkGUI
//
// Per-volume / per-folder session state for a Finder browser window

import Foundation
import CImGui
import SwiftImGui
import AFPProtocol
import AppleTalkCore
import ClassicMacArchives
import ClassicMacFormats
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

extension [ListRow] {
    /// Names of the expanded folders that the item is listed in, outermost first. Empty for an item
    /// of the window's own folder.
    func folderNames(enclosing nodeID: UInt32) -> [String] {
        guard var row = first(where: { $0.item.nodeID == nodeID }) else { return [] }
        var names: [String] = []
        while row.depth > 0, let folder = first(where: { $0.item.nodeID == row.parentDirectoryID }),
              folder.depth < row.depth {
            names.append(folder.item.name)
            row = folder
        }
        return names.reversed()
    }
}

/// Why a file could not be copied.
enum BrowserTransferError: LocalizedError {
    case invalidRemoteName(String)
    case pathEscape(String)
    case maxDepthExceeded
    case fileTooLarge(Int64)
    case tooLargeToOpen(String)
    case incompleteTransfer(name: String, expected: Int64, received: Int64)
    case wouldReplaceFolder(String)
    case linkLoop(String)
    case copyIntoItself(String)
    case metadataNotSaved(String)
    case finderInfoNotCopied(String, others: Int)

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
        case .tooLargeToOpen(let name):
            return "\"\(name)\" is too large to open here. Download it instead."
        case .incompleteTransfer(let name, let expected, let received):
            return "\"\(name)\" was not copied completely: \(received) of \(expected) bytes arrived."
        case .wouldReplaceFolder(let name):
            return "\"\(name)\" was not saved because a folder with that name already exists."
        case .linkLoop(let name):
            return "\"\(name)\" links back to a folder that contains it, so it cannot be copied."
        case .copyIntoItself(let name):
            return "The folder \"\(name)\" cannot be copied into itself."
        case .finderInfoNotCopied(let name, let others):
            let items = others == 0 ? "\"\(name)\"" : "\"\(name)\" and \(others) other item\(others == 1 ? "" : "s")"
            return "The copy is complete, but the server did not accept the Finder information or dates of \(items)."
        case .metadataNotSaved(let name):
            return "The resource fork or Finder information of \"\(name)\" could not be saved on this disk."
        }
    }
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
    /// Where the server is on this computer's AppleTalk network, if it was reached there. Two servers
    /// can have the same name.
    let serverAddress: AppleTalkAddress?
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
    /// The folder ``directoryFinderInfo`` belongs to. After going to another folder, that is still the
    /// previous one until the new folder is loaded.
    private var directoryFinderInfoOwner: UInt32?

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
    /// The part of ``transferTask`` that talks to the server. It ends without the main actor, which
    /// waits for it when the app quits.
    var transferWork: Task<Void, any Error>?
    /// Where the running copy reads from. That volume stays open until the copy ends.
    var transferSource: (client: AFPClient, volumeID: UInt16)?
    var viewerTask: Task<Void, Never>?
    var resourceTask: Task<Void, Never>?

    // Navigation history for "back"
    var directoryStack: [(directoryID: UInt32, pathComponents: [String])] = []

    /// Screen-space center positions of each icon cell (set during icon view render)
    var iconCenters: [ImVec2] = []

    /// The part of the window that shows icons, in screen coordinates (set during icon view render).
    var iconAreaRect: (minX: Float, minY: Float, maxX: Float, maxY: Float)?

    func isInIconArea(_ point: ImVec2) -> Bool {
        guard let area = iconAreaRect else { return false }
        return point.x >= area.minX && point.x < area.maxX && point.y >= area.minY && point.y < area.maxY
    }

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

    /// Forgets a drag from this window, without dropping anything.
    func cancelDrag() {
        draggingIndex = -1
        dragHoverFolderIndex = -1
        mouseDownIndex = -1
        iconPositionOverrides.removeAll()
        listDragCandidateNodeID = nil
        isDraggingFromListView = false
        marqueeActive = false
        marqueeMouseDown = false
    }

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

    /// The server and folder that hold `item`, which can be in a folder opened in the list.
    func location(of item: AFPFileInfo) -> String {
        var folders: [String] = []
        var folder = directoryID(for: item)
        while folder != currentDirectoryID, folders.count < listRows.count,
              let row = listRows.first(where: { $0.item.nodeID == folder }) {
            folders.insert(row.item.name, at: 0)
            folder = row.parentDirectoryID
        }
        let path = hfsPath + folders.map { "\($0):" }.joined()
        return serverName.isEmpty ? path : "\(serverName) — \(path)"
    }

    var canGoBack: Bool {
        !directoryStack.isEmpty
    }

    var canOpenEnclosingFolder: Bool {
        currentDirectoryID != 2
    }

    /// Icon texture cache for this volume
    lazy var iconCache = IconTextureCache(client: client, volumeID: volumeID) { [weak self] item in
        self?.directoryID(for: item)
    }

    init(
        client: AFPClient,
        volumeID: UInt16,
        volumeName: String,
        serverName: String,
        serverAddress: AppleTalkAddress? = nil,
        ownsVolume: Bool = false,
        volumePassword: String? = nil,
        isReadOnly: Bool = false
    ) {
        self.client = client
        self.volumeID = volumeID
        self.volumeName = volumeName
        self.serverName = serverName
        self.serverAddress = serverAddress
        self.ownsVolume = ownsVolume
        self.volumePassword = volumePassword
        self.isReadOnly = isReadOnly
    }

    /// Cancels background work, frees viewer textures, and closes the Desktop Database and, if asked,
    /// the AFP volume. Waits for a cancelled transfer first: it still needs the volume to close its
    /// forks and delete the file it did not finish.
    func close(closeVolume: Bool) async {
        loadTask?.cancel()
        loadTask = nil
        windowRectSaveTask?.cancel()
        windowRectSaveTask = nil
        let cancelled = [transferTask, viewerTask, resourceTask, deleteTask].compactMap { $0 }
        for task in cancelled { task.cancel() }
        transferTask = nil
        viewerTask = nil
        resourceTask = nil

        quickLook.close()
        resourceViewer.close()
        for task in cancelled { await task.value }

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

    /// The selected item, if exactly one is selected and it is a file.
    var selectedFile: AFPFileInfo? {
        let selected = selectedItems
        return selected.count == 1 && !selected[0].isDirectory ? selected[0] : nil
    }

    /// Directory ID containing `item` (handles items inside expanded List View subfolders)
    func directoryID(for item: AFPFileInfo) -> UInt32 {
        if viewMode == .list,
           let row = listRows.first(where: { $0.item.nodeID == item.nodeID }) {
            return row.parentDirectoryID
        }
        return item.parentDirectoryID != 0 ? item.parentDirectoryID : currentDirectoryID
    }

    /// Items to hand to a move, copy, drag, or delete: contents of a folder that is itself selected
    /// are dropped, and each remaining item carries its own folder in `parentDirectoryID`, because a
    /// List View selection can span several expanded folders.
    func operationItems(_ targetItems: [AFPFileInfo]) -> [AFPFileInfo] {
        let parents = Dictionary(
            listRows.map { ($0.item.nodeID, $0.parentDirectoryID) },
            uniquingKeysWith: { first, _ in first }
        )
        return SelectionScope.topLevel(targetItems, parents: parents).map { item in
            var located = item
            located.parentDirectoryID = directoryID(for: item)
            return located
        }
    }

    /// Report and refuse a change to a volume the user opened read-only. The AFP client's own flag
    /// covers the whole connection, which other windows may be using read-write.
    func refuseIfReadOnly() -> Bool {
        guard isReadOnly else { return false }
        let message = "\"\(volumeName)\" was opened read-only, so it cannot be changed."
        operationError = message
        onError?(message)
        return true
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
                let foldersToRefresh = expandedFolders
                var refreshedChildren: [UInt32: [AFPFileInfo]] = [:]
                for folderID in foldersToRefresh {
                    if let sub = try? await client.enumerate(volumeID: volumeID, directoryID: folderID) {
                        refreshedChildren[folderID] = sub
                    }
                }
                // The user may have opened or closed folders meanwhile.
                if gen == loadGeneration {
                    for folderID in foldersToRefresh where expandedFolders.contains(folderID) {
                        expandedChildren[folderID] = refreshedChildren[folderID]
                    }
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
                directoryFinderInfoOwner = targetDirID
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
            // Refreshing the window reads only open folders, so a kept listing would get out of date.
            expandedChildren.removeValue(forKey: folderID)
            rebuildListRows()
            return
        }

        expandedFolders.insert(folderID)
        loadingFolders.insert(folderID)
        rebuildListRows()
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let children = try await self.client.enumerate(
                    volumeID: self.volumeID,
                    directoryID: folderID
                )
                // Closed again, or left with its window, while the listing was on its way.
                if self.expandedFolders.contains(folderID) { self.expandedChildren[folderID] = children }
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
            serverAddress: serverAddress,
            volumePassword: volumePassword,
            isReadOnly: isReadOnly
        )
        newSession.currentDirectoryID = item.nodeID
        newSession.parentDirectoryID = directoryID(for: item)
        newSession.pathComponents = pathComponents(of: item)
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
            serverAddress: serverAddress,
            volumePassword: volumePassword,
            isReadOnly: isReadOnly
        )
        parentSession.currentDirectoryID = targetParentID
        parentSession.pathComponents = Array(pathComponents.dropLast())
        parentSession.onError = onError
        appState.browserSessions.append(parentSession)
        parentSession.refresh()
    }

    /// Path of a folder in this window, which can be inside expanded List View folders.
    private func pathComponents(of folder: AFPFileInfo) -> [String] {
        pathComponents + (viewMode == .list ? listRows.folderNames(enclosing: folder.nodeID) : []) + [folder.name]
    }

    func navigateInto(_ item: AFPFileInfo) {
        guard item.isDirectory else { return }

        directoryStack.append((
            directoryID: currentDirectoryID,
            pathComponents: pathComponents
        ))

        parentDirectoryID = directoryID(for: item)
        pathComponents = pathComponents(of: item)
        currentDirectoryID = item.nodeID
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

        return filtered.sorted { first, second in
            if first.isDirectory != second.isDirectory {
                return first.isDirectory
            }
            // Descending swaps the two. Negating the result would put equal items before each other.
            let (a, b) = sortAscending ? (first, second) : (second, first)
            switch sortColumn {
            case .name:
                return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
            case .size:
                return a.totalForkLength < b.totalForkLength
            case .kind:
                let aKind = Formatters.kindString(for: a)
                let bKind = Formatters.kindString(for: b)
                return aKind.localizedCaseInsensitiveCompare(bKind) == .orderedAscending
            case .date:
                let aDate = a.modificationDate ?? Date.distantPast
                let bDate = b.modificationDate ?? Date.distantPast
                return aDate < bDate
            }
        }
    }

    func resort() {
        let source = allItems.isEmpty ? items : allItems
        items = sortItems(source)
        rebuildListRows()
    }

    // MARK: - Clean Up Icons (Mac OS 9 View -> Clean Up)

    /// Lines the icons up in as many columns as fit in the window.
    func cleanUpIcons() {
        guard !items.isEmpty, !refuseIfReadOnly() else { return }
        let cols = lastScreenRect.map { max(1, Int(($0.maxX - $0.minX) / 90)) } ?? 5
        let targetDirID = currentDirectoryID
        var cleanedUp: [UInt32: FinderInfo] = [:]

        for idx in 0..<items.count {
            let row = idx / cols
            let col = idx % cols
            let h = Self.clampInt16(Float(col) * 90.0 + 16.0)
            let v = Self.clampInt16(Float(row) * 72.0 + 12.0)
            var fi = items[idx].finderInfo ?? FinderInfo(isDirectory: items[idx].isDirectory)
            fi.location = (v: v, h: h)
            items[idx].finderInfo = fi
            cleanedUp[items[idx].nodeID] = fi
        }
        // `items` is made from these again when the order or the filter changes.
        for idx in allItems.indices {
            if let fi = cleanedUp[allItems[idx].nodeID] { allItems[idx].finderInfo = fi }
        }

        let moved = items
        afterEarlierItemChanges { [self] in
            var failure: (any Error)?
            for item in moved {
                guard let location = item.finderInfo?.location else { continue }
                do {
                    // Only the place: another Mac may have changed the label or type since the folder was listed.
                    try await changeFinderInfo(of: item, in: targetDirID) { $0.location = location }
                } catch {
                    failure = failure ?? error
                }
            }
            if let failure { onError?(failure.localizedDescription) }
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
        let isOpening = lastWindowRect == nil
        lastWindowRect = newRect
        // The folder keeps its position until the user moves or resizes the window.
        guard !isOpening else { return }

        directoryFinderInfo?.windowRect = newRect
        // Moving a window must not write to a volume opened read-only.
        guard !isReadOnly else { return }

        let targetDirID = currentDirectoryID
        windowRectSaveTask?.cancel()
        windowRectSaveTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, targetDirID == currentDirectoryID else { return }
            // The folder's label or other Finder data may have changed since the window opened.
            guard var fi = try? await client.getFileDirParams(
                volumeID: volumeID, directoryID: targetDirID, path: ""
            ).finderInfo, !Task.isCancelled else { return }
            fi.windowRect = newRect
            if directoryFinderInfoOwner == targetDirID { directoryFinderInfo = fi }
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
    /// What the open Rename or Delete dialog is about. The selection can change behind it.
    @State var dialogItems: [AFPFileInfo] = []
    @State var newFolderName: String = ""
    @State var renameName: String = ""
    @State var operationError: String = ""
    @State var isOperationRunning: Bool = false
    /// Which opening of the New Folder, Rename or Delete dialog is on screen. A change that was
    /// started in an earlier one, and goes on after Cancel, must not close it or show its error there.
    private(set) var dialogNumber = 0
    private var finishedDialogNumber: Int?
    var deleteTask: Task<Void, Never>?
    /// The last change to a single item. See ``afterEarlierItemChanges(_:)``.
    var lastItemChange: Task<Void, Never>?

    /// The change that was started in the open dialog is done, so the dialog closes.
    var isDialogFinished: Binding<Bool> {
        Binding(
            get: { [self] in finishedDialogNumber == dialogNumber },
            set: { [self] in if !$0 { finishedDialogNumber = nil } }
        )
    }

    /// Call when one of the dialogs opens, and when it is cancelled.
    func beginDialog() {
        dialogNumber += 1
        operationError = ""
    }

    /// - Parameter dialog: ``dialogNumber`` when the change was started, or `nil` if it has no dialog.
    func finishChange(inDialog dialog: Int?) {
        if dialog == dialogNumber { finishedDialogNumber = dialog }
    }

    /// Shows the error in the dialog that started the change, or in an alert if that is gone.
    func changeFailed(_ error: any Error, inDialog dialog: Int?) {
        if dialog == dialogNumber {
            operationError = error.localizedDescription
        } else {
            onError?(error.localizedDescription)
        }
    }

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

    /// ResEdit-style Resource Viewer controller (shared with DiskImageSession)
    let resourceViewer = ResourceViewerState()

    var showResourceViewer: Bool {
        get { resourceViewer.isOpen }
        set {
            if !newValue { closeResourceViewer() } else { resourceViewer.isOpen = true }
        }
    }

    var resourceViewerFileName: String { resourceViewer.fileName }
    var resourceViewerTypes: [(type: String, count: Int)] { resourceViewer.resourceTypes }

    var resourceViewerSelectedTypeIndex: Int32 {
        get { resourceViewer.selectedTypeIndex }
        set { resourceViewer.selectedTypeIndex = newValue }
    }

    var resourceViewerSelectedResIndex: Int32 {
        get { resourceViewer.selectedResIndex }
        set { resourceViewer.selectedResIndex = newValue }
    }

    var resourceViewerStylShowTable: Bool {
        get { resourceViewer.stylShowTable }
        set { resourceViewer.stylShowTable = newValue }
    }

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
