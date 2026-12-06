// FileBrowserScreen.swift
// AfterTalkGUI
//
// Classic Finder-style file browser window

import SwiftImGui
import CImGui
import AFPProtocol
import AppKit

@MainActor
struct FileBrowserScreen: Screen {
    let session: BrowserSession
    var appState: AppState?

    @UIBuilder var body: Void {
        // Don't render the window until we know the correct position.
        // loadDirectory() fetches directoryFinderInfo which has the saved rect.
        if shouldSkipFrameForInitialPosition {
            // Still loading — skip rendering this frame to avoid flicker
        } else {
            applyInitialWindowPosition()

            Window(session.windowTitle + "###browser_\(session.id)",
                   open: session.$isOpen) { [self] in
                OnWindowFocused { [self] in appState?._focusedSession = session }
                OnWindowGeometry { [self] pos, size in session.updateWindowRect(pos: pos, size: size) }

                renderStatusBar()

                // Cancel ItemSpacing.y gap between status bar and content
                CursorOffsetY(-UI.itemSpacing.y)

                switch session.viewMode {
                case .icon:
                    iconGridView
                case .list:
                    renderFileTable()
                }

                renderKeyboardShortcuts()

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
                let width = Float(rect.right - rect.left)
                let height = Float(rect.bottom - rect.top)
                SetNextWindowSize(ImVec2(width, height))
                    .condition(ImGuiCond(ImGuiCond_FirstUseEver.rawValue))
                SetNextWindowPos(ImVec2(Float(rect.left), Float(rect.top)))
                    .condition(ImGuiCond(ImGuiCond_FirstUseEver.rawValue))
                let _ = { session.windowPositionApplied = true }()
            } else {
                SetNextWindowSize(ImVec2(500, 350))
                    .condition(ImGuiCond(ImGuiCond_FirstUseEver.rawValue))
                let _ = { session.windowPositionApplied = true }()
            }
        }
    }

    // MARK: - Icon Grid View

    private var iconGridView: IconGridView {
        IconGridView(session: session, actions: IconGridActions(
            onOpenItem: { [self] item in
                if item.isDirectory {
                    if let appState = appState { openInNewWindow(item, appState: appState) }
                } else {
                    viewContents(item)
                }
            },
            onContextMenu: { [self] item in
                fileContextMenuItems(item: item)
            },
            isFolderOpen: { [self] item in
                guard item.isDirectory, let appState = appState else { return false }
                return appState.browserSessions.contains { s in
                    s.isOpen && s.id != session.id && s.currentDirectoryID == item.nodeID
                }
            }
        ))
    }

    // MARK: - Keyboard

    @UIBuilder private func renderKeyboardShortcuts() -> Void {
        KeyboardShortcut(ImGuiKey(ImGuiKey_DownArrow.rawValue)) { [self] in navigateArrow(dx: 0, dy: 1) }
        KeyboardShortcut(ImGuiKey(ImGuiKey_UpArrow.rawValue)) { [self] in navigateArrow(dx: 0, dy: -1) }
        KeyboardShortcut(ImGuiKey(ImGuiKey_RightArrow.rawValue)) { [self] in navigateArrow(dx: 1, dy: 0) }
        KeyboardShortcut(ImGuiKey(ImGuiKey_LeftArrow.rawValue)) { [self] in navigateArrow(dx: -1, dy: 0) }

        KeyboardShortcut(ImGuiKey(ImGuiKey_A.rawValue), modifiers: .command) { [self] in
            session.selectedIndices = Set(0..<session.items.count)
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_Enter.rawValue)) { [self] in
            if let item = session.selectedItem {
                if item.isDirectory {
                    if let appState = appState { openInNewWindow(item, appState: appState) }
                } else { viewContents(item) }
            }
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_Delete.rawValue)) { [self] in
            if session.selectedItem != nil { session.showDeleteDialog = true }
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_I.rawValue), modifiers: .command) { [self] in
            if let item = session.selectedItem, let appState = appState {
                appState.openGetInfo(item: item, session: session)
            }
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_N.rawValue), modifiers: .command) { [self] in
            session.showNewFolderDialog = true
        }
    }

    private func navigateArrow(dx: Int, dy: Int) {
        let itemCount = session.items.count
        guard itemCount > 0 else { return }
        let curIdx = session.selectedIndices.max() ?? -1

        if session.viewMode == .icon && !session.iconCenters.isEmpty {
            if curIdx < 0 {
                session.selectedIndices = [0]
            } else {
                session.selectedIndices = [iconGridView.findNearest(from: curIdx, centers: session.iconCenters, dx: dx, dy: dy)]
            }
        } else {
            if dy > 0 && curIdx < itemCount - 1 {
                session.selectedIndices = [curIdx + 1]
            } else if dy < 0 {
                if curIdx > 0 { session.selectedIndices = [curIdx - 1] }
                else if session.selectedIndices.isEmpty { session.selectedIndices = [0] }
            }
        }
    }

    // MARK: - File Table

    @UIBuilder private func renderFileTable() -> Void {
        if session.isLoading {
            TextDisabled("Loading...")
        } else if !session.error.isEmpty {
            TextWrapped(session.error)
                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(1, 0.2, 0.2, 1))
        } else {
            let availHeight = max(1, UI.contentRegionAvail.y - 24)
            let tableFlags = ImGuiTableFlags(
                ImGuiTableFlags_Borders.rawValue |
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
                ), userId: 0)
                TableSetupColumn("Size", flags: ImGuiTableColumnFlags(
                    ImGuiTableColumnFlags_PreferSortDescending.rawValue
                ), userId: 1)
                TableSetupColumn("Kind", flags: 0, userId: 2)
                TableSetupColumn("Date Modified", flags: ImGuiTableColumnFlags(
                    ImGuiTableColumnFlags_PreferSortDescending.rawValue
                ), userId: 3)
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

                ForEachIndex(0..<session.items.count) { [self] i in
                    renderFileTableRow(i: i, item: session.items[i])
                }
            }
        }
    }

    @UIBuilder private func renderFileTableRow(i: Int, item: AFPFileInfo) -> Void {
        let isSelected = session.selectedIndices.contains(i)
        let highlightTextColor = ImVec4(1.0, 1.0, 1.0, 1.0)
        let selectableFlags = ImGuiSelectableFlags(
            ImGuiSelectableFlags_SpanAllColumns.rawValue |
            ImGuiSelectableFlags_AllowOverlap.rawValue
        )

        TableNextRow()

        if isSelected {
            TableSetBgColor(
                target: ImGuiTableBgTarget(ImGuiTableBgTarget_RowBg0.rawValue),
                color: IM_COL32(0, 0, 153, 255)
            )
        }

        TableNextColumn()
        Icon(for: item, size: 14, cache: session.iconCache, transform: listIconTransform(item: item, isSelected: isSelected))
        SameLine(spacing: 4)

        let selectedBinding = Binding<Bool>(
            get: { isSelected },
            set: { _ in }
        )

        if isSelected {
            Selectable(item.name + "##\(i)", selected: selectedBinding, flags: selectableFlags) { [self] in
                handleRowSelection(index: i)
            }
            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), highlightTextColor)
            .onDoubleClicked { [self] in
                handleRowOpen(item: item)
            }
            .contextMenu { [self] in
                let _ = { if !session.selectedIndices.contains(i) { session.selectedIndices = [i] } }()
                fileContextMenuItems(item: item)
            }
        } else {
            Selectable(item.name + "##\(i)", selected: selectedBinding, flags: selectableFlags) { [self] in
                handleRowSelection(index: i)
            }
            .onDoubleClicked { [self] in
                handleRowOpen(item: item)
            }
            .contextMenu { [self] in
                let _ = { if !session.selectedIndices.contains(i) { session.selectedIndices = [i] } }()
                fileContextMenuItems(item: item)
            }
        }

        TableNextColumn()
        if item.isDirectory {
            if isSelected {
                Text("--").styleColor(ImGuiCol(ImGuiCol_Text.rawValue), highlightTextColor)
            } else {
                TextDisabled("--")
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

    private func handleRowSelection(index i: Int) {
        let io = UI.io
        if io.pointee.KeySuper || io.pointee.KeyShift {
            if session.selectedIndices.contains(i) {
                session.selectedIndices.remove(i)
            } else {
                session.selectedIndices.insert(i)
            }
        } else {
            session.selectedIndices = [i]
        }
    }

    private func handleRowOpen(item: AFPFileInfo) {
        if item.isDirectory {
            if let appState = appState { openInNewWindow(item, appState: appState) }
        } else {
            viewContents(item)
        }
    }

    // MARK: - Status Bar

    @UIBuilder private func renderStatusBar() -> Void {
        let itemCount = session.items.count
        let itemText = itemCount == 1 ? "1 item" : "\(itemCount) items"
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
        guard item.isDirectory, let appState = appState else { return false }
        return appState.browserSessions.contains { s in
            s.isOpen && s.id != session.id && s.currentDirectoryID == item.nodeID
        }
    }

    private func viewContents(_ item: AFPFileInfo) {
        Task { @MainActor in
            if let data = await session.readFileHead(item) {
                session.textViewerFileName = item.name
                session.textViewerContent = (String(data: data, encoding: .utf8)
                    ?? String(data: data, encoding: .macOSRoman)
                    ?? "(binary data, \(data.count) bytes)")
                    .replacingOccurrences(of: "\r\n", with: "\n")
                    .replacingOccurrences(of: "\r", with: "\n")
                session.showTextViewer = true
            }
        }
    }

    private func triggerDownload(item: AFPFileInfo) {
        if item.isDirectory {
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            panel.prompt = "Download Here"
            if panel.runModal() == .OK, let dirURL = panel.url {
                let target = dirURL.appendingPathComponent(item.name, isDirectory: true)
                session.downloadDirectory(item, to: target)
            }
        } else {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = item.name
            panel.canCreateDirectories = true
            if panel.runModal() == .OK, let url = panel.url {
                session.downloadItem(item, to: url)
            }
        }
    }

    // MARK: - Context Menu

    @UIBuilder private func fileContextMenuItems(item: AFPFileInfo) -> Void {
        MenuItem("Get Info") { [self] in
            appState?.openGetInfo(item: item, session: session)
        }
        if item.isDirectory {
            MenuItem("Open") { [self] in
                if let appState = appState { openInNewWindow(item, appState: appState) }
            }
            MenuItem("Download Folder...", enabled: !session.isTransferring) { [self] in
                triggerDownload(item: item)
            }
        } else {
            MenuItem("View Contents") { [self] in viewContents(item) }
            MenuItem("Download...", enabled: !session.isTransferring) { [self] in
                triggerDownload(item: item)
            }
        }
        Separator()
        MenuItem("Rename...") { [self] in session.showRenameDialog = true }
        MenuItem("Delete") { [self] in session.showDeleteDialog = true }
    }

    // MARK: - Open in New Window

    private func openInNewWindow(_ item: AFPFileInfo, appState: AppState) {
        guard item.isDirectory else { return }

        if let existing = appState.browserSessions.first(where: {
            $0.isOpen && $0.currentDirectoryID == item.nodeID && $0.id != session.id
        }) {
            SetWindowFocus.now("###browser_\(existing.id)")
            return
        }

        let newSession = BrowserSession(
            client: session.client,
            volumeID: session.volumeID,
            volumeName: session.volumeName,
            serverName: session.serverName
        )
        newSession.currentDirectoryID = item.nodeID
        newSession.pathComponents = session.pathComponents + [item.name]
        appState.browserSessions.append(newSession)
        newSession.refresh()
    }
}
