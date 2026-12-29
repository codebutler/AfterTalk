// DiskImageBrowserScreen.swift
// AfterTalkGUI
//
// Read-only Classic Mac OS 9 Platinum Finder browser window for HFS disk images
// (.dsk, .img, .smi, Disk Copy 4.2, Apple Partition Map).

import Foundation
import SwiftImGui
import CImGui
import AFPProtocol
import ClassicMacArchives
import Utilities

@MainActor
struct DiskImageBrowserScreen: Screen {
    let session: DiskImageSession
    var appState: AppState?

    private let iconSize: Float = 32
    private let cellWidth: Float = 94
    private let cellHeight: Float = 72

    @UIBuilder var body: Void {
        Window("\(session.windowTitle) (Disk Image)###diskimage_\(session.id)",
               open: session.$isOpen,
               size: ImVec2(600, 380),
               sizeCondition: .firstUseEver) { [self] in
            let _ = {
                session.quickLook.didToggleThisFrame = false
                session.syncQuickLookSelection()
                updateDiskImageDragState()
            }()
            OnWindowFocused { [self] in
                appState?._focusedWindow = .diskImage(session)
            }

            renderStatusBar()
            CursorOffsetY(-UI.itemSpacing.y)

            switch session.viewMode {
            case .icon:
                renderIconView()
            case .list:
                renderListView()
            }

            renderKeyboardShortcuts()
            handleTypeAheadIfFocused()

            if let demoNodeID = session.demoOpenContextMenuNodeID {
                let _ = {
                    session.demoOpenContextMenuNodeID = nil
                    OpenPopup.now("##dimg_ctx_\(demoNodeID)")
                }()
            }
        }
        .styleVar(ImGuiStyleVar(ImGuiStyleVar_WindowPadding.rawValue), ImVec2(0, 0))

        renderContentViewerWindow()
        renderResourceViewerWindow()
    }

    // MARK: - Platinum Status Bar

    @UIBuilder private func renderStatusBar() -> Void {
        let count = session.items.count
        let itemText = count == 1 ? "1 item" : "\(count) items"
        let freeText = Formatters.formatSize(session.volume.freeBytes)
        let formatLabel = session.volume.containerFormat.rawValue
        let prefix = session.pathComponents.isEmpty ? "" : "\(session.hfsPath) · "
        StatusBar("\(prefix)\(itemText), \(freeText) available · Read-Only (\(formatLabel))")
    }

    // MARK: - Icon View

    @UIBuilder private func renderIconView() -> Void {
        let availHeight = max(1, UI.contentRegionAvail.y)
        Child("##dimg_icons", size: ImVec2(0, availHeight)) { [self] in
            let availWidth = max(cellWidth, UI.contentRegionAvail.x)
            let columns = max(1, Int(availWidth / cellWidth))
            let totalRows = max(1, (session.items.count + columns - 1) / columns)
            Dummy(size: ImVec2(availWidth, Float(totalRows) * cellHeight + 16))

            ForEachIndex(0..<session.items.count) { [self] i in
                let item = session.items[i]
                let row = i / columns
                let col = i % columns
                let cellX = Float(col) * cellWidth + 8
                let cellY = Float(row) * cellHeight + 8
                SetCursorPos(ImVec2(cellX, cellY))
                renderIconCell(item: item, cellX: cellX)
            }

            if UI.isWindowHovered()
                && UI.isMouseClicked(ImGuiMouseButton(ImGuiMouseButton_Right.rawValue))
                && !UI.isAnyItemHovered {
                let _ = { OpenPopup.now("##dimg_empty_ctx") }()
            }
            Popup("##dimg_empty_ctx") { [self] in
                emptyContextMenuItems()
            }
        }
        .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
    }

    @UIBuilder private func renderIconCell(item: AFPFileInfo, cellX: Float) -> Void {
        let isSelected = session.selectedNodeIDs.contains(item.nodeID)
        let resolved = session.resolvedIconTexture(for: item, size: iconSize, selected: isSelected)

        TapArea("dimg_icon_\(item.nodeID)", size: ImVec2(cellWidth, cellHeight)) { [self] in
            Group {
                SetCursorPosX(cellX + (cellWidth - iconSize) / 2)
                Image(textureID: resolved.textureID, size: ImVec2(iconSize, iconSize), tintColor: resolved.tint)
                IconLabel(
                    name: item.name,
                    isSelected: isSelected,
                    cellWidth: cellWidth,
                    labelColorIndex: item.finderInfo?.finderFlags.labelColor ?? 0
                )
            }
        }
        .onMouseDown { [self] in
            session.dragCandidateNodeID = item.nodeID
            session.dragStartGlobalPos = UI.globalMousePos
        }
        .onTap { [self] in
            handleSelection(item: item)
        }
        .onDoubleTap { [self] in
            openItem(item)
        }
        .onRightClick { [self] in
            if !session.selectedNodeIDs.contains(item.nodeID) {
                session.selectedNodeIDs = [item.nodeID]
                session.selectionAnchorNodeID = item.nodeID
            }
            OpenPopup.now("##dimg_ctx_\(item.nodeID)")
        }

        Popup("##dimg_ctx_\(item.nodeID)") { [self] in
            itemContextMenuItems(item: item)
        }
    }

    // MARK: - Expandable List View

    @UIBuilder private func renderListView() -> Void {
        let availHeight = max(1, UI.contentRegionAvail.y)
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
            Table("##dimg_files", columns: 5, flags: tableFlags, outerSize: ImVec2(0, availHeight)) { [self] in
                TableSetupColumn("Name", flags: ImGuiTableColumnFlags(
                    ImGuiTableColumnFlags_DefaultSort.rawValue |
                    ImGuiTableColumnFlags_PreferSortAscending.rawValue
                ), initWidthOrWeight: 0.34, userId: 0)
                TableSetupColumn("Size", flags: ImGuiTableColumnFlags(
                    ImGuiTableColumnFlags_PreferSortDescending.rawValue
                ), initWidthOrWeight: 0.13, userId: 1)
                TableSetupColumn("Kind", flags: 0, initWidthOrWeight: 0.18, userId: 2)
                TableSetupColumn("Type/Creator", flags: ImGuiTableColumnFlags(
                    ImGuiTableColumnFlags_NoSort.rawValue
                ), initWidthOrWeight: 0.14, userId: 4)
                TableSetupColumn("Date Modified", flags: ImGuiTableColumnFlags(
                    ImGuiTableColumnFlags_PreferSortDescending.rawValue
                ), initWidthOrWeight: 0.21, userId: 3)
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
                    renderListRow(index: i, row: rows[i])
                }

                if UI.isWindowHovered()
                    && UI.isMouseClicked(ImGuiMouseButton(ImGuiMouseButton_Right.rawValue))
                    && !UI.isAnyItemHovered {
                    let _ = { OpenPopup.now("##dimg_empty_ctx") }()
                }
                Popup("##dimg_empty_ctx") { [self] in
                    emptyContextMenuItems()
                }
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
            .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
            .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
        }
    }

    @UIBuilder private func renderListRow(index: Int, row: ListRow) -> Void {
        let item = row.item
        let isSelected = session.selectedNodeIDs.contains(item.nodeID)
        let highlightText = UI.platinumRowTextColor(selected: true)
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
        if row.depth > 0 {
            Dummy(size: ImVec2(Float(row.depth) * 16.0, 1))
            SameLine(spacing: 0)
        }
        if item.isDirectory {
            DisclosureTriangle("dimg_tri_\(item.nodeID)", isOpen: session.expandedFolders.contains(item.nodeID), size: 14) { [self] in
                session.toggleFolderExpanded(item)
            }
            SameLine(spacing: 2)
        } else {
            Dummy(size: ImVec2(14, 14))
            SameLine(spacing: 2)
        }

        let resolvedIcon = session.resolvedIconTexture(for: item, size: 14, selected: isSelected)
        Image(textureID: resolvedIcon.textureID, size: ImVec2(14, 14), tintColor: resolvedIcon.tint)
        SameLine(spacing: 4)

        let selectedBinding = Binding<Bool>(get: { isSelected }, set: { _ in })
        if isSelected {
            Selectable("\(item.name)##dimg_row_\(item.nodeID)_\(index)", selected: selectedBinding, flags: selectableFlags) { [self] in
                handleSelection(item: item)
            }
            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), highlightText)
            .onDoubleClicked { [self] in openItem(item) }
            .contextMenu { [self] in
                let _ = { if !session.selectedNodeIDs.contains(item.nodeID) { session.selectedNodeIDs = [item.nodeID] } }()
                itemContextMenuItems(item: item)
            }
            let _ = trackDiskImageRowDragStart(item: item)
        } else {
            Selectable("\(item.name)##dimg_row_\(item.nodeID)_\(index)", selected: selectedBinding, flags: selectableFlags) { [self] in
                handleSelection(item: item)
            }
            .onDoubleClicked { [self] in openItem(item) }
            .contextMenu { [self] in
                let _ = { if !session.selectedNodeIDs.contains(item.nodeID) { session.selectedNodeIDs = [item.nodeID] } }()
                itemContextMenuItems(item: item)
            }
            let _ = trackDiskImageRowDragStart(item: item)
        }

        // Size column
        TableNextColumn()
        let sizeText: String = {
            if item.isDirectory {
                if item.offspringCount == 1 { return "1 item" }
                return item.offspringCount > 0 ? "\(item.offspringCount) items" : "—"
            }
            return Formatters.formatSize(item.dataForkLength + item.resourceForkLength)
        }()
        let colW = UI.contentRegionAvail.x
        let sizeW = UI.calcTextSize(sizeText).x
        if colW > sizeW + 4 {
            SetCursorPosX(UI.cursorPos.x + colW - sizeW - 4)
        }
        if isSelected {
            Text(sizeText).styleColor(ImGuiCol(ImGuiCol_Text.rawValue), highlightText)
        } else {
            Text(sizeText)
        }

        // Kind column
        TableNextColumn()
        let kindText = Formatters.kindString(for: item)
        if isSelected {
            Text(kindText).styleColor(ImGuiCol(ImGuiCol_Text.rawValue), highlightText)
        } else {
            Text(kindText)
        }

        // Type/Creator column (very handy when browsing vintage HFS disk images!)
        TableNextColumn()
        let tcText: String = {
            guard !item.isDirectory, let fi = item.finderInfo,
                  fi.fileType.value != 0 || fi.creator.value != 0 else {
                return "—"
            }
            return "\(fi.fileType.stringValue) / \(fi.creator.stringValue)"
        }()
        if isSelected {
            Text(tcText).styleColor(ImGuiCol(ImGuiCol_Text.rawValue), highlightText)
        } else {
            Text(tcText)
        }

        // Date Modified column
        TableNextColumn()
        let dateText = Formatters.formatDateShort(item.modificationDate)
        if isSelected {
            Text(dateText).styleColor(ImGuiCol(ImGuiCol_Text.rawValue), highlightText)
        } else {
            Text(dateText)
        }

        // Support programmatic QA context menu popup by nodeID
        Popup("##dimg_ctx_\(item.nodeID)") { [self] in
            itemContextMenuItems(item: item)
        }
    }

    // MARK: - Drag-Out to Network Map & Open AFP Windows

    private func trackDiskImageRowDragStart(item: AFPFileInfo) {
        if UI.isItemActive && UI.isMouseClicked(ImGuiMouseButton(ImGuiMouseButton_Left.rawValue)) {
            session.dragCandidateNodeID = item.nodeID
            session.dragStartGlobalPos = UI.globalMousePos
        }
    }

    private func updateDiskImageDragState() {
        let mouseDown = UI.isMouseDown(ImGuiMouseButton(ImGuiMouseButton_Left.rawValue))
        if !session.isDraggingItems,
           let candidateID = session.dragCandidateNodeID,
           mouseDown {
            let cur = UI.globalMousePos
            let dx = cur.x - session.dragStartGlobalPos.x
            let dy = cur.y - session.dragStartGlobalPos.y
            if dx * dx + dy * dy > 16 {
                if !session.selectedNodeIDs.contains(candidateID) {
                    session.selectedNodeIDs = [candidateID]
                }
                let items = session.selectedItems
                if !items.isEmpty {
                    session.isDraggingItems = true
                    appState?.activeDrag = ActiveDragPayload(
                        source: .diskImage(session: session),
                        items: items
                    )
                }
            }
        }
        if !mouseDown {
            if session.isDraggingItems {
                if let payload = appState?.activeDrag {
                    appState?.completeInAppDragDrop(payload: payload)
                }
                session.isDraggingItems = false
                if appState?.activeDrag?.sourceDiskImageSession === session {
                    appState?.activeDrag = nil
                }
            }
            session.dragCandidateNodeID = nil
        }
    }

    // MARK: - Selection & Opening

    private func handleSelection(item: AFPFileInfo) {
        let io = UI.io
        if io.pointee.KeySuper {
            if session.selectedNodeIDs.contains(item.nodeID) {
                session.selectedNodeIDs.remove(item.nodeID)
            } else {
                session.selectedNodeIDs.insert(item.nodeID)
            }
        } else {
            session.selectedNodeIDs = [item.nodeID]
        }
        session.selectionAnchorNodeID = item.nodeID
    }

    private func openItem(_ item: AFPFileInfo) {
        if item.isDirectory {
            session.navigateInto(item)
        } else {
            session.openContentViewer(for: item)
        }
    }

    // MARK: - Context Menus

    @UIBuilder private func itemContextMenuItems(item: AFPFileInfo) -> Void {
        let selected = session.selectedItems.isEmpty ? [item] : session.selectedItems
        let isMulti = selected.count > 1

        if !isMulti {
            MenuItem("Quick Look", shortcut: "Space") { [self] in
                session.openQuickLook(for: item)
            }
            MenuItem("Open") { [self] in openItem(item) }
            if !item.isDirectory {
                MenuItem("View Resources", enabled: item.resourceForkLength > 0) { [self] in
                    session.openResourceViewer(for: item)
                }
            }
            Separator()
        }

        MenuItem(isMulti ? "Extract \(selected.count) Items..." : "Extract to Disk...") { [self] in
            let session = self.session
            if selected.count == 1, let single = selected.first, !single.isDirectory {
                PlatformBridge.chooseSaveURLAsync(title: "Extract File", defaultName: single.name) { url in
                    if let url {
                        session.extractSingleFile(single, to: url)
                    }
                }
            } else {
                PlatformBridge.chooseExportDirectoryAsync(
                    title: "Extract Items",
                    prompt: "Extract Here"
                ) { dirURL in
                    if let dirURL {
                        session.extractItems(selected, to: dirURL)
                    }
                }
            }
        }

        if !isMulti && !item.isDirectory {
            MenuItem("Export as MacBinary (.bin)...") { [self] in
                let session = self.session
                PlatformBridge.chooseSaveURLAsync(title: "Export as MacBinary", defaultName: "\(item.name).bin") { url in
                    if let url {
                        session.exportAsMacBinary(item, to: url)
                    }
                }
            }
        }

        let writableTargets = (appState?.browserSessions ?? []).filter { $0.isOpen && !$0.isReadOnly && !$0.isTransferring }
        if !writableTargets.isEmpty {
            Separator()
            ForEachIndex(0..<writableTargets.count) { [self] idx in
                let target = writableTargets[idx]
                MenuItem("Copy to \"\(target.windowTitle)\"") { [self] in
                    session.copyItems(selected, to: target)
                }
            }
        }
    }

    @UIBuilder private func emptyContextMenuItems() -> Void {
        if session.canOpenParent {
            MenuItem("Open Enclosing Folder") { [self] in
                session.navigateUp()
            }
            Separator()
        }
        MenuItem("View as Icons", selected: Binding<Bool>(get: { session.viewMode == .icon }, set: { _ in })) { [self] in
            session.viewMode = .icon
        }
        MenuItem("View as List", selected: Binding<Bool>(get: { session.viewMode == .list }, set: { _ in })) { [self] in
            session.viewMode = .list
        }
        MenuItem("Show Invisible Files", selected: session.$showInvisibleFiles) { [self] in
            session.resort()
        }
        Separator()
        MenuItem("Extract Entire Volume...") { [self] in
            let session = self.session
            PlatformBridge.chooseExportDirectoryAsync(
                title: "Extract Disk Image Volume",
                prompt: "Extract Here"
            ) { dirURL in
                if let dirURL {
                    session.extractEntireVolume(to: dirURL)
                }
            }
        }
    }

    // MARK: - Inline Content & Resource Viewers

    @UIBuilder private func renderKeyboardShortcuts() -> Void {
        KeyboardShortcut(ImGuiKey(ImGuiKey_DownArrow.rawValue), suppressWhenControlFocused: true) { [self] in navigateArrow(dx: 0, dy: 1) }
        KeyboardShortcut(ImGuiKey(ImGuiKey_UpArrow.rawValue), suppressWhenControlFocused: true) { [self] in navigateArrow(dx: 0, dy: -1) }
        KeyboardShortcut(ImGuiKey(ImGuiKey_RightArrow.rawValue), suppressWhenControlFocused: true) { [self] in navigateArrow(dx: 1, dy: 0) }
        KeyboardShortcut(ImGuiKey(ImGuiKey_LeftArrow.rawValue), suppressWhenControlFocused: true) { [self] in navigateArrow(dx: -1, dy: 0) }
        KeyboardShortcut(ImGuiKey(ImGuiKey_Home.rawValue), suppressWhenControlFocused: true) { [self] in navigateEdge(toStart: true) }
        KeyboardShortcut(ImGuiKey(ImGuiKey_End.rawValue), suppressWhenControlFocused: true) { [self] in navigateEdge(toStart: false) }
        KeyboardShortcut(ImGuiKey(ImGuiKey_PageUp.rawValue), suppressWhenControlFocused: true) { [self] in navigatePage(deltaPages: -1) }
        KeyboardShortcut(ImGuiKey(ImGuiKey_PageDown.rawValue), suppressWhenControlFocused: true) { [self] in navigatePage(deltaPages: 1) }
        KeyboardShortcut(ImGuiKey(ImGuiKey_Space.rawValue), suppressWhenControlFocused: true) { [self] in
            guard !session.quickLook.didToggleThisFrame else { return }
            session.toggleQuickLook()
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_Enter.rawValue), suppressWhenControlFocused: true) { [self] in
            if let sel = session.selectedItems.first { openItem(sel) }
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_KeypadEnter.rawValue), suppressWhenControlFocused: true) { [self] in
            if let sel = session.selectedItems.first { openItem(sel) }
        }
    }

    @UIBuilder private func handleTypeAheadIfFocused() -> Void {
        if UI.isWindowFocused() && !UI.isWantTextInput && !UI.hasVisibleNavFocus {
            let typed = UI.typedCharacters
            if !typed.isEmpty && !typed.trimmingCharacters(in: .whitespaces).isEmpty {
                let _ = {
                    let orderedItems: [AFPFileInfo] = (session.viewMode == .icon)
                        ? session.items
                        : session.listRows.map(\.item)
                    let labels = orderedItems.map(\.name)
                    let curIdx = orderedItems.firstIndex(where: { session.selectedNodeIDs.contains($0.nodeID) }) ?? -1
                    if let match = KeyboardNavState.shared.matchListTypeAhead(
                        listID: UInt32(truncatingIfNeeded: session.id.hashValue),
                        typed: typed,
                        labels: labels,
                        isSelectable: { _ in true },
                        currentIndex: curIdx
                    ) {
                        session.selectedNodeIDs = [orderedItems[match].nodeID]
                        session.selectionAnchorNodeID = orderedItems[match].nodeID
                    }
                }()
            }
        }
    }

    private func navigateArrow(dx: Int, dy: Int) {
        if session.viewMode == .icon {
            let items = session.items
            guard !items.isEmpty else { return }
            let curIdx = items.firstIndex(where: { session.selectedNodeIDs.contains($0.nodeID) }) ?? -1
            let cols = max(1, Int(max(cellWidth, UI.windowSize.x - 16) / cellWidth))
            let nextIdx: Int
            if curIdx < 0 {
                nextIdx = 0
            } else {
                let delta = dx + dy * cols
                nextIdx = max(0, min(items.count - 1, curIdx + delta))
            }
            session.selectedNodeIDs = [items[nextIdx].nodeID]
            session.selectionAnchorNodeID = items[nextIdx].nodeID
            return
        }

        let rows = session.listRows
        guard !rows.isEmpty else { return }
        if dx != 0, let item = session.selectedItems.first, item.isDirectory {
            let isExpanded = session.expandedFolders.contains(item.nodeID)
            if dx > 0 && !isExpanded {
                session.toggleFolderExpanded(item)
                return
            } else if dx < 0 && isExpanded {
                session.toggleFolderExpanded(item)
                return
            }
        }
        let curIdx = rows.firstIndex(where: { session.selectedNodeIDs.contains($0.item.nodeID) }) ?? -1
        let nextIdx = dy > 0 ? min(rows.count - 1, curIdx + 1) : max(0, curIdx - 1)
        session.selectedNodeIDs = [rows[nextIdx].item.nodeID]
        session.selectionAnchorNodeID = rows[nextIdx].item.nodeID
    }

    private func navigateEdge(toStart: Bool) {
        if session.viewMode == .icon {
            guard let target = toStart ? session.items.first : session.items.last else { return }
            session.selectedNodeIDs = [target.nodeID]
            session.selectionAnchorNodeID = target.nodeID
        } else {
            guard let target = toStart ? session.listRows.first : session.listRows.last else { return }
            session.selectedNodeIDs = [target.item.nodeID]
            session.selectionAnchorNodeID = target.item.nodeID
        }
    }

    private func navigatePage(deltaPages: Int) {
        let step = 10
        let ordered = (session.viewMode == .icon) ? session.items : session.listRows.map(\.item)
        guard !ordered.isEmpty else { return }
        let curIdx = ordered.firstIndex(where: { session.selectedNodeIDs.contains($0.nodeID) }) ?? 0
        let nextIdx = max(0, min(ordered.count - 1, curIdx + deltaPages * step))
        session.selectedNodeIDs = [ordered[nextIdx].nodeID]
        session.selectionAnchorNodeID = ordered[nextIdx].nodeID
    }

    @UIBuilder private func renderContentViewerWindow() -> Void {
        let orderedItems = session.quickLookOrderedItems
        let orderedIDs = orderedItems.map(\.nodeID)
        let position = QuickLookSelectionStepper.position(
            orderedIDs: orderedIDs,
            currentID: session.quickLook.currentItem?.nodeID ?? session.selectedItems.first?.nodeID,
            mode: .clamp
        )

        QuickLookDialog(
            controller: session.quickLook,
            windowID: "###dimg_text_\(session.id)",
            ownerWindowID: "###diskimage_\(session.id)",
            position: position,
            iconSource: .resolver { [self] item, size in
                session.resolvedIconTexture(for: item, size: size, selected: false)
            },
            actions: QuickLookHostActions(
                onFocused: { [self] in
                    appState?._focusedWindow = .diskImageContentViewer(session)
                },
                onStepSelection: { [self] delta in
                    session.stepQuickLookSelection(delta: delta)
                },
                onLoadFullFile: { [self] item in
                    session.openQuickLook(for: item, fullFile: true)
                },
                onOpenItem: { [self] item in
                    if item.isDirectory {
                        session.navigateInto(item)
                    } else if item.resourceForkLength > 0 && item.dataForkLength == 0 {
                        session.openResourceViewer(for: item)
                    } else {
                        session.openQuickLook(for: item, fullFile: true)
                    }
                },
                onOpenDiskImageVolume: { [self] volume, sourceName in
                    appState?.openDiskImage(volume: volume, sourceName: sourceName, sourceLocation: session.quickLookWherePath)
                },
                onArchivePrimaryAction: { [self] item, _ in
                    let session = self.session
                    PlatformBridge.chooseSaveURLAsync(title: "Extract File", defaultName: item.name) { url in
                        if let url {
                            session.extractSingleFile(item, to: url)
                        }
                    }
                },
                onViewResources: { [self] item in
                    session.openResourceViewer(for: item)
                },
                onDownloadOrExtract: { [self] item in
                    let session = self.session
                    if item.isDirectory {
                        PlatformBridge.chooseExportDirectoryAsync(
                            title: "Extract Folder",
                            prompt: "Extract Here"
                        ) { dirURL in
                            if let dirURL {
                                session.extractItems([item], to: dirURL)
                            }
                        }
                    } else {
                        PlatformBridge.chooseSaveURLAsync(title: "Extract File", defaultName: item.name) { url in
                            if let url {
                                session.extractSingleFile(item, to: url)
                            }
                        }
                    }
                },
                downloadButtonTitle: "Extract...",
                onGetInfo: nil,
                canExtractArchive: true,
                archivePrimaryActionLabel: { format in
                    format == .diskImage ? "Open in Browser" : "Extract to Disk..."
                }
            )
        )
    }

    @UIBuilder private func renderResourceViewerWindow() -> Void {
        if session.showResourceViewer {
            Window("\(session.resourceViewerFileName) — Resources###dimg_rsrc_\(session.id)",
                   open: session.$showResourceViewer,
                   size: ImVec2(560, 360),
                   sizeCondition: .firstUseEver) { [self] in
                OnWindowFocused { [self] in
                    appState?._focusedWindow = .diskImageResourceViewer(session)
                }
                KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue), allowInTextInput: true) { [self] in
                    session.closeResourceViewer()
                }
                if session.resourceViewerTypes.isEmpty {
                    TextDisabled("No structured Resource Map found; showing raw hex:")
                    Child("##dimg_rsrc_raw", size: ImVec2(-1, -1),
                          childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) { [self] in
                        TextWrapped(session.resourceViewerSelectedHex)
                    }
                    .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                } else {
                    let avail = UI.contentRegionAvail
                    Child("##dimg_rsrc_types", size: ImVec2(120, avail.y),
                          childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) { [self] in
                        let prev = session.resourceViewerSelectedTypeIndex
                        SelectableList(count: session.resourceViewerTypes.count, selection: session.$resourceViewerSelectedTypeIndex) { [self] i in
                            let entry = session.resourceViewerTypes[i]
                            Text("\(entry.type) (\(entry.count))")
                        }
                        .typeAheadLabels { i in session.resourceViewerTypes[i].type }
                        let _ = {
                            if session.resourceViewerSelectedTypeIndex != prev {
                                session.resourceViewerSelectedResIndex = 0
                                session.updateSelectedResourcePreview()
                            }
                        }()
                    }
                    .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)

                    SameLine(spacing: 6)
                    let resList = session.resourcesForSelectedType()
                    Child("##dimg_rsrc_ids", size: ImVec2(140, avail.y),
                          childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) { [self] in
                        let prev = session.resourceViewerSelectedResIndex
                        SelectableList(count: resList.count, selection: session.$resourceViewerSelectedResIndex) { i in
                            let r = resList[i]
                            let label: String = if let name = r.name, !name.isEmpty {
                                "#\(r.id) \(name)"
                            } else {
                                "#\(r.id)"
                            }
                            Text(label)
                        }
                        let _ = {
                            if session.resourceViewerSelectedResIndex != prev {
                                session.updateSelectedResourcePreview()
                            }
                        }()
                    }
                    .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)

                    SameLine(spacing: 6)
                    Child("##dimg_rsrc_preview", size: ImVec2(-1, avail.y),
                          childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) { [self] in
                        if session.resourceViewerPreviewTextureID != ImTextureID_Invalid {
                            Image(textureID: session.resourceViewerPreviewTextureID, size: ImVec2(64, 64))
                            Spacing()
                        }
                        if !session.resourceViewerSelectedDecoded.isEmpty {
                            TextWrapped(session.resourceViewerSelectedDecoded)
                            Spacing()
                            Separator()
                            Spacing()
                        }
                        TextWrapped(session.resourceViewerSelectedHex)
                    }
                    .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                }
            }
            if !session.showResourceViewer {
                let _ = { session.closeResourceViewer() }()
            }
        }
    }
}
