// FileBrowserScreen.swift
// AfterTalkGUI
//
// Classic Mac OS 9 Finder-style file browser window (Icon View & Expandable List View)

import SwiftImGui
import CImGui
import AFPProtocol
import AppKit

@MainActor
struct FileBrowserScreen: Screen {
    let session: BrowserSession
    var appState: AppState?

    @UIBuilder var body: Void {
        if shouldSkipFrameForInitialPosition {
            // Still loading initial directoryFinderInfo — skip frame to avoid flicker
        } else {
            applyInitialWindowPosition()

            Window(session.windowTitle + "###browser_\(session.id)",
                   open: session.$isOpen) { [self] in
                OnWindowFocused { [self] in
                    appState?._focusedSession = session
                    appState?._focusedWindow = .browser(session)
                }
                OnWindowGeometry { [self] pos, size in session.updateWindowRect(pos: pos, size: size) }

                renderStatusBar()

                // Cancel ItemSpacing.y gap between status bar and white Finder content area
                CursorOffsetY(-UI.itemSpacing.y)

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
            }
            .styleVar(ImGuiStyleVar(ImGuiStyleVar_WindowPadding.rawValue), ImVec2(0, 0))

            ProgressDialog(session: session)
            TextViewerDialog(session: session)
            ResourceViewerDialog(session: session)
        }
    }

    private var shouldSkipFrameForInitialPosition: Bool {
        if session.windowPositionApplied { return false }
        if let rect = session.directoryFinderInfo?.windowRect,
           rect.bottom - rect.top > 0 && rect.right - rect.left > 0 {
            return false
        }
        return session.isLoading
    }

    @UIBuilder private func applyInitialWindowPosition() -> Void {
        if !session.windowPositionApplied {
            if let rect = session.directoryFinderInfo?.windowRect,
               rect.bottom - rect.top > 0 && rect.right - rect.left > 0 {
                let width = max(280, Float(rect.right - rect.left))
                let height = max(200, Float(rect.bottom - rect.top))
                SetNextWindowSize(ImVec2(width, height))
                    .condition(ImGuiCond(ImGuiCond_FirstUseEver.rawValue))
                SetNextWindowPos(ImVec2(Float(rect.left), Float(rect.top)))
                    .condition(ImGuiCond(ImGuiCond_FirstUseEver.rawValue))
                let _ = { session.windowPositionApplied = true }()
            } else {
                SetNextWindowSize(ImVec2(580, 360))
                    .condition(ImGuiCond(ImGuiCond_FirstUseEver.rawValue))
                let _ = { session.windowPositionApplied = true }()
            }
        }
    }

    // MARK: - Icon Grid View

    private var iconGridView: IconGridView {
        IconGridView(session: session, actions: IconGridActions(
            onOpenItem: { [self] item in openItem(item) },
            onContextMenu: { [self] item in fileContextMenuItems(item: item) },
            isFolderOpen: { [self] item in isFolderOpen(item) }
        ), appState: appState)
    }

    // MARK: - Keyboard & Type-Ahead

    @UIBuilder private func renderKeyboardShortcuts() -> Void {
        KeyboardShortcut(ImGuiKey(ImGuiKey_DownArrow.rawValue)) { [self] in navigateArrow(dx: 0, dy: 1) }
        KeyboardShortcut(ImGuiKey(ImGuiKey_UpArrow.rawValue)) { [self] in navigateArrow(dx: 0, dy: -1) }
        KeyboardShortcut(ImGuiKey(ImGuiKey_RightArrow.rawValue)) { [self] in navigateArrow(dx: 1, dy: 0) }
        KeyboardShortcut(ImGuiKey(ImGuiKey_LeftArrow.rawValue)) { [self] in navigateArrow(dx: -1, dy: 0) }

        KeyboardShortcut(ImGuiKey(ImGuiKey_A.rawValue), modifiers: .command) { [self] in
            session.selectAll()
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_O.rawValue), modifiers: .command) { [self] in
            for item in session.selectedItems {
                openItem(item)
            }
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_UpArrow.rawValue), modifiers: .command) { [self] in
            if let appState { session.openEnclosingFolder(appState: appState) }
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_R.rawValue), modifiers: .command) { [self] in
            session.refresh()
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_D.rawValue), modifiers: .command) { [self] in
            let selected = session.selectedItems
            if !selected.isEmpty { session.duplicateItems(selected) }
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_Enter.rawValue)) { [self] in
            if session.selectedItems.count == 1 {
                session.showRenameDialog = true
            }
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_Backspace.rawValue), modifiers: .command) { [self] in
            if !session.selectedItems.isEmpty { session.showDeleteDialog = true }
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_Delete.rawValue)) { [self] in
            if !session.selectedItems.isEmpty { session.showDeleteDialog = true }
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_I.rawValue), modifiers: .command) { [self] in
            if let item = session.selectedItem, let appState {
                appState.openGetInfo(item: item, session: session)
            }
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_N.rawValue), modifiers: .command) { [self] in
            session.showNewFolderDialog = true
        }
    }

    @UIBuilder private func handleTypeAheadIfFocused() -> Void {
        if UI.isWindowActive {
            let typed = UI.typedCharacters
            if !typed.isEmpty {
                let _ = { session.handleTypeAhead(typed) }()
            }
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
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
        } else if !session.error.isEmpty {
            Child("##list_error", size: ImVec2(-1, -1)) {
                Spacing()
                SetCursorPosX(12)
                TextWrapped(session.error)
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(0.85, 0.1, 0.1, 1))
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
        } else {
            // Reserve 15pt at bottom so WDEF 64's Platinum bottom bar & diagonal grow box stay unobstructed
            let availHeight = max(1, UI.contentRegionAvail.y - 15)
            let tableFlags = ImGuiTableFlags(
                ImGuiTableFlags_BordersInnerV.rawValue |
                ImGuiTableFlags_BordersOuterH.rawValue |
                ImGuiTableFlags_PadOuterX.rawValue |
                ImGuiTableFlags_RowBg.rawValue |
                ImGuiTableFlags_Sortable.rawValue |
                ImGuiTableFlags_ScrollY.rawValue |
                ImGuiTableFlags_Resizable.rawValue |
                ImGuiTableFlags_SizingStretchProp.rawValue
            )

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
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
            .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
            .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), ImVec4(0.97, 0.97, 0.97, 1.0))
        }
    }

    @UIBuilder private func renderFileTableRow(rowIndex: Int, row: ListRow) -> Void {
        let item = row.item
        let isSelected = session.selectedNodeIDs.contains(item.nodeID)
        let highlightTextColor = ImVec4(1.0, 1.0, 1.0, 1.0)
        let selectableFlags = ImGuiSelectableFlags(
            ImGuiSelectableFlags_SpanAllColumns.rawValue |
            ImGuiSelectableFlags_AllowOverlap.rawValue
        )

        TableNextRow()

        if isSelected {
            TableSetBgColor(
                target: ImGuiTableBgTarget(ImGuiTableBgTarget_RowBg0.rawValue),
                color: UI.platinumHighlightU32()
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
        } else {
            Selectable(displayName + "##row_\(item.nodeID)_\(rowIndex)", selected: selectedBinding, flags: selectableFlags) { [self] in
                handleRowSelection(item: item)
            }
            .onDoubleClicked { [self] in openItem(item) }
            .contextMenu { [self] in
                let _ = { if !session.selectedNodeIDs.contains(item.nodeID) { session.selectedNodeIDs = [item.nodeID] } }()
                fileContextMenuItems(item: item)
            }
        }

        TableNextColumn()
        if item.isDirectory {
            let countStr = item.offspringCount > 0 ? "\(item.offspringCount) items" : "--"
            if isSelected {
                Text(countStr).styleColor(ImGuiCol(ImGuiCol_Text.rawValue), highlightTextColor)
            } else {
                TextDisabled(countStr)
            }
        } else {
            if isSelected {
                Text(Formatters.formatSize(item.dataForkLength))
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), highlightTextColor)
            } else {
                Text(Formatters.formatSize(item.dataForkLength))
            }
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

    private func handleRowSelection(item: AFPFileInfo) {
        let io = UI.io
        if io.pointee.KeySuper || io.pointee.KeyShift {
            if session.selectedNodeIDs.contains(item.nodeID) {
                session.selectedNodeIDs.remove(item.nodeID)
            } else {
                session.selectedNodeIDs.insert(item.nodeID)
            }
        } else {
            session.selectedNodeIDs = [item.nodeID]
        }
    }

    private func openItem(_ item: AFPFileInfo) {
        if item.isDirectory {
            if let appState { session.openFolderInNewWindow(item, appState: appState) }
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
            return selCount > 1 ? "\(selCount) of \(base) selected" : base
        }()
        let statusText: String = if let volInfo = session.volumeInfo {
            "\(itemText), \(Formatters.formatSize(Int64(volInfo.freeBytes))) available"
        } else {
            itemText
        }
        StatusBar(statusText)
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
        if items.count == 1, let single = items.first, !single.isDirectory {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = single.name
            panel.canCreateDirectories = true
            if panel.runModal() == .OK, let url = panel.url {
                session.downloadItem(single, to: url)
            }
        } else {
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            panel.prompt = "Download Here"
            if panel.runModal() == .OK, let dirURL = panel.url {
                session.downloadItems(items, to: dirURL)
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
            if item.isDirectory {
                MenuItem("Open") { [self] in openItem(item) }
            } else {
                MenuItem("View Contents") { [self] in session.openContentViewer(for: item) }
                MenuItem("View Resources") { [self] in session.openResourceViewer(for: item) }
            }
        }
        Separator()
        MenuItem(isMulti ? "Download \(selected.count) Items..." : (item.isDirectory ? "Download Folder..." : "Download..."),
                 enabled: !session.isTransferring) { [self] in
            triggerDownload(items: selected)
        }
        MenuItem(isMulti ? "Duplicate \(selected.count) Items" : "Duplicate",
                 enabled: !session.isTransferring) { [self] in
            session.duplicateItems(selected)
        }
        MenuItem("Copy") { [self] in
            appState?.fileClipboard = FileClipboard(
                client: session.client,
                volumeID: session.volumeID,
                sourceDirectoryID: session.directoryID(for: item),
                items: selected
            )
        }
        Separator()
        if !isMulti {
            MenuItem("Rename...") { [self] in session.showRenameDialog = true }
        }
        MenuItem(isMulti ? "Delete \(selected.count) Items..." : "Delete...") { [self] in
            session.showDeleteDialog = true
        }
    }
}
