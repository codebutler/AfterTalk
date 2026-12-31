// FileBrowserScreen.swift
// AfterTalkGUI
//
// Classic Mac OS 9 Finder-style file browser window (Icon View & Expandable List View)

import SwiftImGui
import CImGui
import AFPProtocol
import ClassicMacArchives
import Foundation
import Utilities

@MainActor
struct FileBrowserScreen: Screen {
    let session: BrowserSession
    var appState: AppState?

    @UIBuilder var body: Void {
        if shouldSkipFrameForInitialPosition {
            // Still loading initial directoryFinderInfo — skip frame to avoid flicker
        } else {
            let initialGeometry = consumeInitialWindowGeometry()

            let duplicateTitleCount = appState?.browserSessions.filter {
                $0.isOpen && $0.windowTitle == session.windowTitle
            }.count ?? 0
            let displayTitle = duplicateTitleCount > 1
                ? "\(session.windowTitle) — \(session.serverName)"
                : session.windowTitle

            Window(displayTitle + "###browser_\(session.id)",
                   open: Binding(
                    get: { session.isOpen },
                    set: { isOpen in
                        if isOpen {
                            session.isOpen = true
                        } else if let appState {
                            appState.requestClose([session])
                        } else {
                            session.isOpen = false
                        }
                    }
                   ),
                   size: initialGeometry?.size,
                   sizeCondition: .firstUseEver,
                   position: initialGeometry?.pos,
                   positionCondition: .firstUseEver) { [self] in
                let _ = {
                    session.quickLook.didToggleThisFrame = false
                    session.syncQuickLookSelection()
                }()
                OnWindowFocused { [self] in
                    appState?._focusedSession = session
                    appState?._focusedWindow = .browser(session)
                }
                OnWindowGeometry { [self] pos, size in
                    session.updateWindowRect(pos: pos, size: size)
                    session.lastScreenRect = UI.currentWindowScreenRect()
                }

                renderStatusBar()

                // Cancel ItemSpacing.y gap between status bar and inline banners / white Finder content area
                CursorOffsetY(-UI.itemSpacing.y)

                // Non-intrusive inline Platinum CDEF 21 placard banners for login greetings, server broadcasts, and shutdowns
                if let appState {
                    let notices = appState.noticeState(for: session.client, serverName: session.serverName)
                    if notices.hasVisibleBanner {
                        ServerNoticeBanner(session: session, noticeState: notices)
                    }
                }

                switch session.viewMode {
                case .icon:
                    iconGridView
                case .list:
                    renderFileTable()
                }

                renderKeyboardShortcuts()
                handleTypeAheadIfFocused()

                NewFolderDialog(session: session)
                RenameDialog(session: session)
                DeleteConfirmDialog(session: session)

                if let demoNodeID = session.demoOpenContextMenuNodeID {
                    let _ = {
                        session.demoOpenContextMenuNodeID = nil
                        OpenPopup.now("##browser_demo_ctx_\(demoNodeID)")
                    }()
                }
                if let demoItem = session.items.first(where: { session.selectedNodeIDs.contains($0.nodeID) }) {
                    Popup("##browser_demo_ctx_\(demoItem.nodeID)") { [self] in
                        fileContextMenuItems(item: demoItem)
                    }
                }
                if session.demoOpenEmptyContextMenu {
                    let _ = {
                        session.demoOpenEmptyContextMenu = false
                        OpenPopup.now("##browser_demo_empty_ctx")
                    }()
                }
                Popup("##browser_demo_empty_ctx") { [self] in
                    emptySpaceContextMenuItems()
                }
            }
            .styleVar(ImGuiStyleVar(ImGuiStyleVar_WindowPadding.rawValue), ImVec2(0, 0))

            ProgressDialog(session: session)
            UnpackSummaryBanner(session: session)
            TextViewerDialog(session: session, appState: appState)
            ResourceViewerDialog(session: session, appState: appState)
        }
    }

    private var shouldSkipFrameForInitialPosition: Bool {
        if session.windowPositionApplied { return false }
        if let rect = session.directoryFinderInfo?.windowRect,
           StoredWindowGeometry.size(of: rect) != nil {
            return false
        }
        return session.isLoading
    }

    private func consumeInitialWindowGeometry() -> (size: ImVec2, pos: ImVec2?)? {
        guard !session.windowPositionApplied else { return nil }
        session.windowPositionApplied = true
        if let rect = session.directoryFinderInfo?.windowRect,
           let stored = StoredWindowGeometry.size(of: rect) {
            let width = max(280, Float(stored.width))
            let height = max(200, Float(stored.height))
            return (ImVec2(width, height), ImVec2(Float(rect.left), Float(rect.top)))
        }
        let openIndex = max(0, (appState?.browserSessions.filter(\.isOpen).count ?? 1) - 1)
        let vpWidth = ImGui.GetMainViewport()?.pointee.Size.x ?? 1440
        return (
            PlatformBridge.initialBrowserWindowSize(viewportWidth: vpWidth),
            PlatformBridge.initialWindowPosition(for: .fileBrowser(openIndex: openIndex), viewportWidth: vpWidth)
        )
    }

    // MARK: - Icon Grid View

    private var iconGridView: IconGridView {
        IconGridView(session: session, actions: IconGridActions(
            onOpenItem: { [self] item in openItem(item) },
            onContextMenu: { [self] item in fileContextMenuItems(item: item) },
            onEmptyContextMenu: { [self] in emptySpaceContextMenuItems() },
            isFolderOpen: { [self] item in isFolderOpen(item) }
        ), appState: appState)
    }

    // MARK: - Keyboard & Type-Ahead

    @UIBuilder private func renderKeyboardShortcuts() -> Void {
        KeyboardShortcut(ImGuiKey(ImGuiKey_DownArrow.rawValue)) { [self] in navigateArrow(dx: 0, dy: 1) }
        KeyboardShortcut(ImGuiKey(ImGuiKey_UpArrow.rawValue)) { [self] in navigateArrow(dx: 0, dy: -1) }
        KeyboardShortcut(ImGuiKey(ImGuiKey_RightArrow.rawValue)) { [self] in navigateArrow(dx: 1, dy: 0) }
        KeyboardShortcut(ImGuiKey(ImGuiKey_LeftArrow.rawValue)) { [self] in navigateArrow(dx: -1, dy: 0) }

        // Cmd+A/O/Up/R/D/Backspace/I/N are owned by the native macOS menu bar in main.swift
        // so they never double-fire. Keep non-menu keyboard actions here.
        KeyboardShortcut(ImGuiKey(ImGuiKey_Home.rawValue), suppressWhenControlFocused: true) { [self] in
            navigateToEdge(toStart: true)
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_End.rawValue), suppressWhenControlFocused: true) { [self] in
            navigateToEdge(toStart: false)
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_PageUp.rawValue), suppressWhenControlFocused: true) { [self] in
            navigatePage(deltaPages: -1)
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_PageDown.rawValue), suppressWhenControlFocused: true) { [self] in
            navigatePage(deltaPages: 1)
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_Space.rawValue), suppressWhenControlFocused: true) { [self] in
            guard !session.showRenameDialog && !session.showNewFolderDialog && !session.showDeleteDialog else {
                return
            }
            guard !session.quickLook.didToggleThisFrame else { return }
            session.toggleQuickLook()
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_Enter.rawValue), suppressWhenControlFocused: true) { [self] in
            if session.selectedItems.count == 1, !session.refuseIfReadOnly() {
                session.showRenameDialog = true
            }
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_Delete.rawValue)) { [self] in
            if !session.selectedItems.isEmpty, !session.refuseIfReadOnly() { session.showDeleteDialog = true }
        }
    }

    @UIBuilder private func handleTypeAheadIfFocused() -> Void {
        if UI.isWindowFocused() && !UI.isWantTextInput {
            let typed = UI.typedCharacters
            if !typed.isEmpty && !typed.trimmingCharacters(in: .whitespaces).isEmpty {
                let _ = { session.handleTypeAhead(typed) }()
            }
        }
    }

    private func navigateToEdge(toStart: Bool) {
        if session.viewMode == .icon {
            guard let target = toStart ? session.items.first : session.items.last else { return }
            session.selectedNodeIDs = [target.nodeID]
        } else {
            let rows = session.listRows
            guard let target = toStart ? rows.first : rows.last else { return }
            session.selectedNodeIDs = [target.item.nodeID]
        }
    }

    private func navigatePage(deltaPages: Int) {
        let step = 10
        if session.viewMode == .icon {
            guard !session.items.isEmpty else { return }
            let curIdx = session.selectedIndices.max() ?? 0
            let nextIdx = max(0, min(session.items.count - 1, curIdx + deltaPages * step))
            session.selectedNodeIDs = [session.items[nextIdx].nodeID]
        } else {
            let rows = session.listRows
            guard !rows.isEmpty else { return }
            let curRowIdx = rows.firstIndex(where: { session.selectedNodeIDs.contains($0.item.nodeID) }) ?? 0
            let nextIdx = max(0, min(rows.count - 1, curRowIdx + deltaPages * step))
            session.selectedNodeIDs = [rows[nextIdx].item.nodeID]
        }
    }

    private func navigateArrow(dx: Int, dy: Int) {
        if session.viewMode == .icon {
            let itemCount = session.items.count
            guard itemCount > 0 else { return }
            let curIdx = session.selectedIndices.max() ?? -1
            if !session.iconCenters.isEmpty {
                if curIdx < 0 {
                    session.selectedNodeIDs = [session.items[0].nodeID]
                } else {
                    let nextIdx = iconGridView.findNearest(from: curIdx, centers: session.iconCenters, dx: dx, dy: dy)
                    session.selectedNodeIDs = [session.items[nextIdx].nodeID]
                }
            }
            return
        }

        // List view navigation across expanded listRows
        let rows = session.listRows
        guard !rows.isEmpty else { return }

        // Right/Left arrow expands/collapses selected folder (Classic Mac OS 9 List View!)
        if dx != 0, let item = session.selectedItem, item.isDirectory {
            let isExpanded = session.expandedFolders.contains(item.nodeID)
            if dx > 0 && !isExpanded {
                session.toggleFolderExpanded(item)
                return
            } else if dx < 0 && isExpanded {
                session.toggleFolderExpanded(item)
                return
            }
        }

        let curRowIdx = rows.firstIndex(where: { session.selectedNodeIDs.contains($0.item.nodeID) }) ?? -1
        if dy > 0 {
            let next = min(rows.count - 1, curRowIdx + 1)
            session.selectedNodeIDs = [rows[next].item.nodeID]
        } else if dy < 0 {
            let prev = curRowIdx > 0 ? curRowIdx - 1 : 0
            session.selectedNodeIDs = [rows[prev].item.nodeID]
        }
    }

    // MARK: - Expandable Classic Mac OS 9 List View

    @UIBuilder private func renderFileTable() -> Void {
        if session.isLoading {
            Child("##list_loading", size: ImVec2(-1, -1)) {
                Spacing()
                SetCursorPosX(12)
                TextDisabled("Loading...")
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
        } else if !session.error.isEmpty {
            Child("##list_error", size: ImVec2(-1, -1)) {
                Spacing()
                SetCursorPosX(12)
                TextWrapped(session.error)
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
        } else {
            let availHeight = max(1, UI.contentRegionAvail.y)
            let _ = updateListDragState()
            let tableFlags = ImGuiTableFlags(
                ImGuiTableFlags_BordersInnerV.rawValue |
                ImGuiTableFlags_PadOuterX.rawValue |
                ImGuiTableFlags_RowBg.rawValue |
                ImGuiTableFlags_Sortable.rawValue |
                ImGuiTableFlags_ScrollY.rawValue |
                ImGuiTableFlags_Resizable.rawValue |
                ImGuiTableFlags_SizingStretchProp.rawValue
            )

            ListFontScope { [self] in
                Table("##files", columns: 4, flags: tableFlags, outerSize: ImVec2(0, availHeight)) { [self] in
                    TableSetupColumn("Name", flags: ImGuiTableColumnFlags(
                        ImGuiTableColumnFlags_DefaultSort.rawValue |
                        ImGuiTableColumnFlags_PreferSortAscending.rawValue
                    ), initWidthOrWeight: 0.37, userId: 0)
                    TableSetupColumn("Size", flags: ImGuiTableColumnFlags(
                        ImGuiTableColumnFlags_PreferSortDescending.rawValue
                    ), initWidthOrWeight: 0.14, userId: 1)
                    TableSetupColumn("Kind", flags: 0, initWidthOrWeight: 0.22, userId: 2)
                    TableSetupColumn("Date Modified", flags: ImGuiTableColumnFlags(
                        ImGuiTableColumnFlags_PreferSortDescending.rawValue
                    ), initWidthOrWeight: 0.27, userId: 3)
                    TableSetupScrollFreeze(cols: 0, rows: 1)
                    TableHeadersRow()

                    OnTableSortSpecs { [self] colID, ascending in
                        let newColumn = SortColumn(rawValue: Int(colID)) ?? .name
                        if newColumn != session.sortColumn || ascending != session.sortAscending {
                            session.sortColumn = newColumn
                            session.sortAscending = ascending
                            session.resort()
                        }
                    }

                    let rows = session.listRows
                    ForEachIndex(0..<rows.count) { [self] i in
                        renderFileTableRow(rowIndex: i, row: rows[i])
                    }

                    if UI.isWindowHovered()
                        && UI.isMouseClicked(ImGuiMouseButton(ImGuiMouseButton_Right.rawValue))
                        && !UI.isAnyItemHovered {
                        let _ = { OpenPopup.now("##list_empty_ctx") }()
                    }
                    Popup("##list_empty_ctx") { [self] in
                        emptySpaceContextMenuItems()
                    }
                    if let appState, appState.isSessionHoveredByCrossWindowDrag(session) {
                        let winPos = UI.windowPos
                        let winSize = UI.windowSize
                        DrawList(.window) { dl in
                            dl.pointee.AddRect(
                                ImVec2(winPos.x + 1, winPos.y + 1),
                                ImVec2(winPos.x + winSize.x - 1, winPos.y + winSize.y - 1),
                                UI.platinumHighlightU32(alpha: 220), 0.0, Float(2.0), ImDrawFlags(0)
                            )
                        }
                    }
                }
                .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
                .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
            }
        }
    }

    @UIBuilder private func renderFileTableRow(rowIndex: Int, row: ListRow) -> Void {
        let item = row.item
        let isSelected = session.selectedNodeIDs.contains(item.nodeID)
        let highlightTextColor = UI.platinumRowTextColor(selected: true)
        let selectableFlags = ImGuiSelectableFlags(
            ImGuiSelectableFlags_SpanAllColumns.rawValue |
            ImGuiSelectableFlags_AllowOverlap.rawValue
        )

        TableNextRow()

        if isSelected {
            TableSetBgColor(
                target: ImGuiTableBgTarget(ImGuiTableBgTarget_RowBg0.rawValue),
                color: UI.platinumRowHighlightU32()
            )
        } else if let labelInfo = finderLabelInfo(for: item.finderInfo?.finderFlags.labelColor ?? 0) {
            TableSetBgColor(
                target: ImGuiTableBgTarget(ImGuiTableBgTarget_RowBg0.rawValue),
                color: labelInfo.tintU32
            )
        }

        TableNextColumn()

        // Indentation for nested children inside expanded folders
        if row.depth > 0 {
            Dummy(size: ImVec2(Float(row.depth) * 16.0, 1))
            SameLine(spacing: 0)
        }

        // Authentic Mac OS 9 CDEF 4 disclosure triangle for folders (spacer for files)
        if item.isDirectory {
            let isExpanded = session.expandedFolders.contains(item.nodeID)
            DisclosureTriangle("tri_\(item.nodeID)", isOpen: isExpanded, size: 14) { [self] in
                session.toggleFolderExpanded(item)
            }
            SameLine(spacing: 2)
        } else {
            Dummy(size: ImVec2(14, 14))
            SameLine(spacing: 2)
        }

        Icon(for: item, size: 14, cache: session.iconCache, transform: listIconTransform(item: item, isSelected: isSelected))
        SameLine(spacing: 4)

        let selectedBinding = Binding<Bool>(
            get: { isSelected },
            set: { _ in }
        )

        let displayName = session.loadingFolders.contains(item.nodeID) ? "\(item.name) ..." : item.name
        if isSelected {
            Selectable(displayName + "##row_\(item.nodeID)_\(rowIndex)", selected: selectedBinding, flags: selectableFlags) { [self] in
                handleRowSelection(item: item)
            }
            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), highlightTextColor)
            .onDoubleClicked { [self] in openItem(item) }
            .contextMenu { [self] in
                let _ = { if !session.selectedNodeIDs.contains(item.nodeID) { session.selectedNodeIDs = [item.nodeID] } }()
                fileContextMenuItems(item: item)
            }
            let _ = trackListRowDragStart(item: item)
        } else {
            Selectable(displayName + "##row_\(item.nodeID)_\(rowIndex)", selected: selectedBinding, flags: selectableFlags) { [self] in
                handleRowSelection(item: item)
            }
            .onDoubleClicked { [self] in openItem(item) }
            .contextMenu { [self] in
                let _ = { if !session.selectedNodeIDs.contains(item.nodeID) { session.selectedNodeIDs = [item.nodeID] } }()
                fileContextMenuItems(item: item)
            }
            let _ = trackListRowDragStart(item: item)
        }

        TableNextColumn()
        let sizeText: String = {
            if item.isDirectory {
                return item.offspringCount > 0 ? "\(item.offspringCount) items" : "—"
            }
            return Formatters.formatSize(item.totalForkLength)
        }()
        let colW = UI.contentRegionAvail.x
        let sizeTextW = UI.calcTextSize(sizeText).x
        if colW > sizeTextW + 4 {
            SetCursorPosX(UI.cursorPos.x + colW - sizeTextW - 4)
        }
        if isSelected {
            Text(sizeText)
                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), highlightTextColor)
        } else {
            Text(sizeText)
        }

        TableNextColumn()
        if isSelected {
            Text(Formatters.kindString(for: item))
                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), highlightTextColor)
        } else {
            Text(Formatters.kindString(for: item))
        }

        TableNextColumn()
        if isSelected {
            Text(Formatters.formatDateShort(item.modificationDate))
                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), highlightTextColor)
        } else {
            Text(Formatters.formatDateShort(item.modificationDate))
        }
    }

    private func trackListRowDragStart(item: AFPFileInfo) {
        if UI.isItemActive && UI.isMouseClicked(ImGuiMouseButton(ImGuiMouseButton_Left.rawValue)) {
            session.listDragCandidateNodeID = item.nodeID
            session.listDragStartGlobalPos = UI.globalMousePos
        }
    }

    private func updateListDragState() {
        let mouseDown = UI.isMouseDown(ImGuiMouseButton(ImGuiMouseButton_Left.rawValue))
        if !session.isDraggingFromListView,
           let candidateID = session.listDragCandidateNodeID,
           mouseDown {
            let cur = UI.globalMousePos
            let dx = cur.x - session.listDragStartGlobalPos.x
            let dy = cur.y - session.listDragStartGlobalPos.y
            if dx * dx + dy * dy > 16 {
                if !session.selectedNodeIDs.contains(candidateID) {
                    session.selectedNodeIDs = [candidateID]
                }
                let items = session.selectedItems
                if !items.isEmpty {
                    session.isDraggingFromListView = true
                    appState?.activeDrag = ActiveDragPayload(
                        sourceSession: session,
                        items: items
                    )
                }
            }
        }
        if !mouseDown {
            if session.isDraggingFromListView {
                if let payload = appState?.activeDrag {
                    appState?.completeInAppDragDrop(payload: payload)
                }
                session.isDraggingFromListView = false
                if appState?.activeDrag?.sourceSession === session {
                    appState?.activeDrag = nil
                }
            }
            session.listDragCandidateNodeID = nil
        }
    }

    private func handleRowSelection(item: AFPFileInfo) {
        let io = UI.io
        if io.pointee.KeyShift,
           let anchorID = session.selectionAnchorNodeID,
           let anchorIdx = session.listRows.firstIndex(where: { $0.item.nodeID == anchorID }),
           let targetIdx = session.listRows.firstIndex(where: { $0.item.nodeID == item.nodeID }) {
            let lo = min(anchorIdx, targetIdx)
            let hi = max(anchorIdx, targetIdx)
            var ids: Set<UInt32> = UI.isMultiSelectKeyDown ? session.selectedNodeIDs : []
            for idx in lo...hi {
                ids.insert(session.listRows[idx].item.nodeID)
            }
            session.selectedNodeIDs = ids
        } else if UI.isMultiSelectKeyDown {
            if session.selectedNodeIDs.contains(item.nodeID) {
                session.selectedNodeIDs.remove(item.nodeID)
            } else {
                session.selectedNodeIDs.insert(item.nodeID)
            }
            session.selectionAnchorNodeID = item.nodeID
        } else {
            session.selectedNodeIDs = [item.nodeID]
            session.selectionAnchorNodeID = item.nodeID
        }
    }

    private func openItem(_ item: AFPFileInfo) {
        if item.isDirectory {
            if let appState { session.openFolderInNewWindow(item, appState: appState) }
        } else if let appState,
                  ClassicMacArchiveFormat.detect(
                      filename: item.name,
                      fileType: item.finderInfo?.fileType,
                      creator: item.finderInfo?.creator
                  ) == .diskImage {
            session.openDiskImageItem(item, appState: appState)
        } else {
            session.openContentViewer(for: item)
        }
    }

    // MARK: - Status Bar (CDEF 21 Window Header)

    @UIBuilder private func renderStatusBar() -> Void {
        let itemCount = session.items.count
        let selCount = session.selectedNodeIDs.count
        let itemText: String = {
            let base = itemCount == 1 ? "1 item" : "\(itemCount) items"
            if selCount > 1 {
                if session.viewMode == .list && !session.expandedFolders.isEmpty {
                    return "\(selCount) items selected (\(base) in folder)"
                }
                return "\(selCount) of \(base) selected"
            }
            return base
        }()
        let statusText: String = if let volInfo = session.volumeInfo {
            "\(itemText), \(Formatters.formatSize(Int64(clamping: volInfo.freeBytes))) available"
        } else {
            itemText
        }
        StatusBar(statusText, hasBottomBorder: session.viewMode != .list)
    }

    // MARK: - Helpers

    private func listIconTransform(item: AFPFileInfo, isSelected: Bool) -> IconTransform {
        var t: IconTransform = []
        if isFolderOpen(item) { t.insert(.open) }
        if isSelected { t.insert(.selected) }
        return t
    }

    private func isFolderOpen(_ item: AFPFileInfo) -> Bool {
        guard item.isDirectory, let appState else { return false }
        return appState.browserSessions.contains { s in
            s.isOpen
                && ObjectIdentifier(s.client) == ObjectIdentifier(session.client)
                && s.volumeID == session.volumeID
                && s.id != session.id
                && s.currentDirectoryID == item.nodeID
        }
    }

    private func triggerDownload(items: [AFPFileInfo]) {
        guard !items.isEmpty else { return }
        let session = self.session
        if items.count == 1, let single = items.first, !single.isDirectory {
            PlatformBridge.chooseSaveURLAsync(title: "Download File", defaultName: single.name) { url in
                if let url {
                    session.downloadItem(single, to: url)
                }
            }
        } else {
            PlatformBridge.chooseExportDirectoryAsync(
                title: "Download Items",
                prompt: "Download Here"
            ) { dirURL in
                if let dirURL {
                    session.downloadItems(items, to: dirURL)
                }
            }
        }
    }

    // MARK: - Context Menu

    @UIBuilder private func fileContextMenuItems(item: AFPFileInfo) -> Void {
        let selected = session.selectedItems.isEmpty ? [item] : session.selectedItems
        let isMulti = selected.count > 1

        MenuItem("Get Info") { [self] in
            appState?.openGetInfo(item: item, session: session)
        }
        if !isMulti {
            MenuItem("Quick Look", shortcut: "Space") { [self] in
                session.openQuickLook(for: item)
            }
            if item.isDirectory {
                MenuItem("Open") { [self] in openItem(item) }
            } else {
                let archiveFormat = ClassicMacArchiveFormat.detect(
                    filename: item.name,
                    fileType: item.finderInfo?.fileType,
                    creator: item.finderInfo?.creator
                )
                MenuItem("Open") { [self] in openItem(item) }
                MenuItem("View Resources", enabled: item.resourceForkLength > 0) { [self] in
                    session.openResourceViewer(for: item)
                }
                if archiveFormat == .macBinary || archiveFormat == .binHex {
                    MenuItem("Decode MacBinary/BinHex...", enabled: !session.isTransferring) { [self] in
                        let session = self.session
                        if session.isReadOnly {
                            PlatformBridge.chooseExportDirectoryAsync(
                                title: "Decode Archive Into Folder",
                                prompt: "Decode Here"
                            ) { dirURL in
                                if let dirURL {
                                    session.decodeArchiveItem(item, toLocalDirectory: dirURL)
                                }
                            }
                        } else {
                            session.decodeArchiveItem(item)
                        }
                    }
                } else if archiveFormat == .stuffIt {
                    MenuItem("Extract StuffIt Archive...", enabled: !session.isTransferring) { [self] in
                        let session = self.session
                        if session.isReadOnly {
                            PlatformBridge.chooseExportDirectoryAsync(
                                title: "Extract StuffIt Archive",
                                prompt: "Extract Here"
                            ) { dirURL in
                                if let dirURL {
                                    session.extractStuffItItem(item, toLocalDirectory: dirURL)
                                }
                            }
                        } else {
                            session.extractStuffItItem(item)
                        }
                    }
                } else if archiveFormat == .macZip {
                    MenuItem("Unpack Mac .zip...", enabled: !session.isTransferring) { [self] in
                        let session = self.session
                        if session.isReadOnly {
                            PlatformBridge.chooseExportDirectoryAsync(
                                title: "Unpack Mac .zip Into Folder",
                                prompt: "Unpack Here"
                            ) { dirURL in
                                if let dirURL {
                                    session.unpackMacZipItem(item, toLocalDirectory: dirURL)
                                }
                            }
                        } else {
                            session.unpackMacZipItem(item)
                        }
                    }
                } else if archiveFormat == .diskImage {
                    MenuItem("Browse Disk Image...", enabled: !session.isTransferring) { [self] in
                        if let appState {
                            session.openDiskImageItem(item, appState: appState)
                        }
                    }
                }
                if archiveFormat != nil {
                    MenuItem(
                        session.isReadOnly ? "Unpack All Layers to Folder..." : "Unpack All Layers Here",
                        enabled: !session.isTransferring
                    ) { [self] in
                        let session = self.session
                        if session.isReadOnly {
                            PlatformBridge.chooseExportDirectoryAsync(
                                title: "Unpack All Archive Layers",
                                prompt: "Unpack Here"
                            ) { dirURL in
                                if let dirURL {
                                    session.unpackAllLayersRemoteItem(item, toLocalDirectory: dirURL)
                                }
                            }
                        } else {
                            session.unpackAllLayersRemoteItem(item)
                        }
                    }
                }
            }
        }
        Separator()
        MenuItem(isMulti ? "Download \(selected.count) Items..." : (item.isDirectory ? "Download Folder..." : "Download..."),
                 enabled: !session.isTransferring) { [self] in
            triggerDownload(items: selected)
        }
        if !isMulti && !item.isDirectory {
            MenuItem("Export as MacBinary (.bin)...", enabled: !session.isTransferring) { [self] in
                let session = self.session
                PlatformBridge.chooseSaveURLAsync(title: "Export as MacBinary", defaultName: "\(item.name).bin") { url in
                    if let url {
                        session.exportAsMacBinary(item, to: url)
                    }
                }
            }
        }
        MenuItem("Export as Mac .zip...", enabled: !session.isTransferring) { [self] in
            let session = self.session
            let defaultZipName: String = {
                if selected.count == 1, let single = selected.first {
                    return "\(single.name).zip"
                }
                let base = session.windowTitle.isEmpty ? "Archive" : session.windowTitle
                return "\(base).zip"
            }()
            PlatformBridge.chooseSaveURLAsync(title: "Export as Mac .zip", defaultName: defaultZipName) { url in
                if let url {
                    session.exportAsMacZip(selected, to: url)
                }
            }
        }
        MenuItem(isMulti ? "Duplicate \(selected.count) Items" : "Duplicate",
                 enabled: !session.isTransferring && !session.isReadOnly) { [self] in
            session.duplicateItems(selected)
        }
        MenuItem("Copy") { [self] in
            appState?.fileClipboard = session.makeClipboard(for: selected)
        }
        Separator()
        if !isMulti {
            MenuItem("Rename...", enabled: !session.isReadOnly) { [self] in session.showRenameDialog = true }
        }
        MenuItem(isMulti ? "Delete \(selected.count) Items..." : "Delete...", enabled: !session.isReadOnly) { [self] in
            session.showDeleteDialog = true
        }
    }

    @UIBuilder private func emptySpaceContextMenuItems() -> Void {
        MenuItem("New Folder...", enabled: !session.isReadOnly) { [self] in
            session.showNewFolderDialog = true
        }
        MenuItem("Upload Files...", enabled: !session.isTransferring && !session.isReadOnly) { [self] in
            let session = self.session
            let autoDecode = appState?.autoDecodeArchivesOnUpload ?? true
            PlatformBridge.chooseOpenURLsAsync(
                title: "Upload Files",
                prompt: "Upload",
                canChooseFiles: true,
                canChooseDirectories: true,
                allowsMultipleSelection: true
            ) { urls in
                if !urls.isEmpty {
                    session.uploadURLs(urls, autoDecodeArchives: autoDecode)
                }
            }
        }
        MenuItem("Unpack Local Archive Here...", enabled: !session.isReadOnly && !session.isTransferring) { [self] in
            let session = self.session
            PlatformBridge.chooseOpenURLsAsync(
                title: "Unpack Local Classic Mac Archive",
                prompt: "Unpack Here",
                canChooseFiles: true,
                canChooseDirectories: false,
                allowsMultipleSelection: false
            ) { urls in
                if let url = urls.first {
                    session.unpackLocalArchive(at: url)
                }
            }
        }
        Separator()
        MenuItem("Refresh") { [self] in
            session.refresh()
        }
        MenuItem("Connection & Volume Info...") { [self] in
            appState?.openConnectionInfo(for: session)
        }
        if session.viewMode == .icon {
            MenuItem("Clean Up") { [self] in
                let cols = max(1, Int((session.lastScreenRect.map { $0.maxX - $0.minX } ?? 480) / 90))
                session.cleanUpIcons(columns: cols)
            }
        }
    }
}
