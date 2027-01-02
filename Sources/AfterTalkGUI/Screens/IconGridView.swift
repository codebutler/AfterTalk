// IconGridView.swift
// AfterTalkGUI
//
// Icon grid view — handles freeform and auto-grid icon layout, multi-icon
// drag-and-drop repositioning, drag-into-folder & cross-window moves,
// marquee (rubber-band) selection, and per-icon rendering on white Finder canvas.

import Foundation
import SwiftImGui
import CImGui
import AFPProtocol
import ClassicMacFormats

/// Callbacks for icon grid actions that bubble up to the parent screen.
@MainActor
struct IconGridActions {
    var onOpenItem: (AFPFileInfo) -> Void = { _ in }
    var onContextMenu: (AFPFileInfo) -> Void = { _ in }
    var onEmptyContextMenu: () -> Void = { }
    var isFolderOpen: (AFPFileInfo) -> Bool = { _ in false }
}

/// The files of a folder as icons that can be moved.
@MainActor
struct IconGridView: Screen {
    let session: BrowserSession
    let actions: IconGridActions
    var appState: AppState?

    private let iconSize: Float = 32
    private let cellWidth: Float = 90
    private let cellHeight: Float = 70

    @UIBuilder var body: Void {
        if session.isLoading {
            Child("##icon_loading", size: ImVec2(-1, -1)) {
                Spacing()
                SetCursorPosX(12)
                TextDisabled("Loading...")
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
        } else if !session.error.isEmpty {
            Child("##icon_error", size: ImVec2(-1, -1)) {
                Spacing()
                SetCursorPosX(12)
                ErrorText(session.error)
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
        } else {
            let availHeight = UI.contentRegionAvail.y
            let _ = {
                let origin = UI.cursorScreenPos
                let size = UI.contentRegionAvail
                session.iconAreaRect = (origin.x, origin.y, origin.x + size.x, origin.y + size.y)
            }()

            // Global drag state machine
            let _ = updateDragState()

            // Choose layout based on Finder positions
            let hasFinderPositions = session.items.contains { item in
                guard let fi = item.finderInfo else { return false }
                return fi.location.v != 0 || fi.location.h != 0
            }

            if hasFinderPositions {
                renderFreeformLayout(availHeight: availHeight)
            } else {
                renderGridLayout(availHeight: availHeight)
            }
        }
    }

    // MARK: - Drag State Machine

    private func updateDragState() {
        if session.draggingIndex >= session.items.count {
            session.draggingIndex = -1
            session.dragHoverFolderIndex = -1
        }
        if session.mouseDownIndex >= session.items.count {
            session.mouseDownIndex = -1
        }

        let mouseDown = UI.isMouseDown(ImGuiMouseButton(ImGuiMouseButton_Left.rawValue))

        if session.draggingIndex < 0 && session.mouseDownIndex >= 0 && mouseDown {
            let mousePos = UI.mousePos
            let dx = mousePos.x - session.mouseDownPos.x
            let dy = mousePos.y - session.mouseDownPos.y
            if dx * dx + dy * dy > 16 {
                session.draggingIndex = session.mouseDownIndex
                let clickedNodeID = session.items[session.mouseDownIndex].nodeID
                if !session.selectedNodeIDs.contains(clickedNodeID) {
                    session.selectedNodeIDs = [clickedNodeID]
                }
                session.dragOffset = ImVec2(cellWidth / 2, cellHeight / 2)
                appState?.activeDrag = ActiveDragPayload(
                    sourceSession: session,
                    items: session.selectedItems
                )
            }
        }

        // Update hovered folder target during active drag
        if session.draggingIndex >= 0 && mouseDown {
            let mousePos = UI.mousePos
            session.dragHoverFolderIndex = isPointerOverIconArea ? findHoveredFolderIndex(at: mousePos) : -1
        } else if !mouseDown {
            session.dragHoverFolderIndex = -1
        }

        if !mouseDown && session.mouseDownIndex >= 0 && session.draggingIndex < 0 {
            session.mouseDownIndex = -1
        }

        if session.marqueeMouseDown && !session.marqueeActive && mouseDown {
            let mousePos = UI.mousePos
            let dx = mousePos.x - session.marqueeStart.x
            let dy = mousePos.y - session.marqueeStart.y
            if dx * dx + dy * dy > 16 {
                session.marqueeActive = true
            }
        }

        if !mouseDown && (session.marqueeActive || session.marqueeMouseDown) {
            session.marqueeActive = false
            session.marqueeMouseDown = false
        }
    }

    /// Whether the pointer is on the visible part of the icons. A dragged icon can be released outside the
    /// window, or on another one, at the height where this window has icons that are scrolled out of sight.
    private var isPointerOverIconArea: Bool {
        session.isInIconArea(UI.mousePos) && UI.isPointerOverWindow(key: "###browser_\(session.id)")
    }

    private func findHoveredFolderIndex(at mousePos: ImVec2) -> Int {
        let count = min(session.iconCenters.count, session.items.count)
        for i in 0..<count {
            let item = session.items[i]
            guard item.isDirectory, !session.selectedNodeIDs.contains(item.nodeID) else { continue }
            let c = session.iconCenters[i]
            let cellOrigin = ImVec2(c.x - cellWidth / 2, c.y - cellHeight / 2)
            if hitTestIconCell(mousePos: mousePos, cellScreenPos: cellOrigin, item: item) {
                return i
            }
        }
        return -1
    }

    // MARK: - Freeform Layout

    /// Compute display coordinates for freeform layout, placing items with missing (0, 0)
    /// Finder positions into open grid slots instead of piling them at the origin.
    private func resolvedFreeformPositions() -> [ImVec2] {
        var result = Array(repeating: ImVec2(0, 0), count: session.items.count)
        var maxV: Float = 14
        var unpositionedIndices: [Int] = []

        for (i, item) in session.items.enumerated() {
            let loc = item.finderInfo?.location ?? (v: 0, h: 0)
            if loc.h == 0 && loc.v == 0 {
                unpositionedIndices.append(i)
            } else {
                result[i] = ImVec2(Float(loc.h), Float(loc.v))
                maxV = max(maxV, Float(loc.v))
            }
        }

        if !unpositionedIndices.isEmpty {
            let startY = maxV + cellHeight + 12
            let cols = 5
            for (slot, idx) in unpositionedIndices.enumerated() {
                let c = slot % cols
                let r = slot / cols
                result[idx] = ImVec2(24 + Float(c) * cellWidth, startY + Float(r) * cellHeight)
            }
        }
        return result
    }

    @UIBuilder private func renderFreeformLayout(availHeight: Float) -> Void {
        let positions = resolvedFreeformPositions()
        let bounds: (offsetH: Float, offsetV: Float, width: Float, height: Float) = {
            guard !positions.isEmpty else {
                return (0, 0, cellWidth, cellHeight)
            }
            var minH: Float = .greatestFiniteMagnitude
            var minV: Float = .greatestFiniteMagnitude
            var maxH: Float = 0
            var maxV: Float = 0
            for pos in positions {
                minH = min(minH, pos.x); minV = min(minV, pos.y)
                maxH = max(maxH, pos.x + cellWidth); maxV = max(maxV, pos.y + cellHeight)
            }
            let offsetH = minH - 8
            let offsetV = minV - 8
            return (offsetH, offsetV, max(cellWidth, maxH - offsetH), max(cellHeight, maxV - offsetV))
        }()

        let childFlags: ImGuiWindowFlags = {
            var f: ImGuiWindowFlags = 0
            if session.draggingIndex >= 0 || session.marqueeActive {
                f |= ImGuiWindowFlags(ImGuiWindowFlags_NoScrollWithMouse.rawValue)
            }
            return f
        }()

        Child("##icon_view", size: ImVec2(0, availHeight), childFlags: 0, windowFlags: childFlags) { [self] in
            let originScreen = UI.cursorScreenPos
            Dummy(size: ImVec2(bounds.width, bounds.height))
            let _ = { session.iconCenters = Array(repeating: ImVec2(0, 0), count: session.items.count) }()

            let selectedIDs = session.selectedNodeIDs
            let dragging = session.draggingIndex
            let dragDelta: ImVec2 = {
                guard dragging >= 0 && dragging < positions.count else { return ImVec2(0, 0) }
                let anchorPos = positions[dragging]
                let anchorLocalX = anchorPos.x - bounds.offsetH
                let anchorLocalY = anchorPos.y - bounds.offsetV
                let mousePos = UI.mousePos
                let targetX = mousePos.x - originScreen.x - session.dragOffset.x
                let targetY = mousePos.y - originScreen.y - session.dragOffset.y
                return ImVec2(targetX - anchorLocalX, targetY - anchorLocalY)
            }()

            // Unselected items first
            ForEachIndex(0..<session.items.count) { [self] i in
                let item = session.items[i]
                if !selectedIDs.contains(item.nodeID) {
                    let pos = positions[i]
                    SetCursorPos(ImVec2(pos.x - bounds.offsetH, pos.y - bounds.offsetV))
                    renderIconCell(i: i, item: item)
                }
            }
            // Selected items on top (move together if dragging)
            ForEachIndex(0..<session.items.count) { [self] i in
                let item = session.items[i]
                if selectedIDs.contains(item.nodeID) {
                    let pos = positions[i]
                    let baseX = pos.x - bounds.offsetH
                    let baseY = pos.y - bounds.offsetV
                    if dragging >= 0 {
                        SetCursorPos(ImVec2(max(0, baseX + dragDelta.x), max(0, baseY + dragDelta.y)))
                    } else {
                        SetCursorPos(ImVec2(baseX, baseY))
                    }
                    renderIconCell(i: i, item: item)
                }
            }

            let _ = handleEmptySpaceClick()
            Popup("##icon_empty_ctx") { [self] in
                actions.onEmptyContextMenu()
            }
            renderMarquee()
            renderCrossWindowDropHighlight()
            let _ = handleDragEnd(
                positions: positions, offsetH: bounds.offsetH, offsetV: bounds.offsetV, originScreen: originScreen
            )
        }
        .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
    }

    // MARK: - Grid Layout

    @UIBuilder private func renderGridLayout(availHeight: Float) -> Void {
        let gridChildFlags: ImGuiWindowFlags = {
            var f: ImGuiWindowFlags = 0
            if session.draggingIndex >= 0 || session.marqueeActive {
                f |= ImGuiWindowFlags(ImGuiWindowFlags_NoScrollWithMouse.rawValue)
            }
            return f
        }()

        Child("##icon_view", size: ImVec2(0, availHeight), childFlags: 0, windowFlags: gridChildFlags) { [self] in
            let availWidth = max(cellWidth, UI.contentRegionAvail.x)
            let columns = max(1, Int(availWidth / cellWidth))
            let totalRows = (session.items.count + columns - 1) / columns
            let originScreen = UI.cursorScreenPos
            Dummy(size: ImVec2(availWidth, Float(totalRows) * cellHeight))
            let _ = { session.iconCenters = Array(repeating: ImVec2(0, 0), count: session.items.count) }()

            let selectedIDs = session.selectedNodeIDs
            let dragging = session.draggingIndex
            let dragDelta: ImVec2 = {
                guard dragging >= 0 && dragging < session.items.count else { return ImVec2(0, 0) }
                let anchorCol = dragging % columns
                let anchorRow = dragging / columns
                let anchorLocalX = Float(anchorCol) * cellWidth
                let anchorLocalY = Float(anchorRow) * cellHeight
                let mousePos = UI.mousePos
                let targetX = mousePos.x - originScreen.x - session.dragOffset.x
                let targetY = mousePos.y - originScreen.y - session.dragOffset.y
                return ImVec2(targetX - anchorLocalX, targetY - anchorLocalY)
            }()

            ForEachIndex(0..<session.items.count) { [self] i in
                let item = session.items[i]
                if !selectedIDs.contains(item.nodeID) {
                    let row = i / columns
                    let col = i % columns
                    SetCursorPos(ImVec2(Float(col) * cellWidth, Float(row) * cellHeight))
                    renderIconCell(i: i, item: item)
                }
            }
            ForEachIndex(0..<session.items.count) { [self] i in
                let item = session.items[i]
                if selectedIDs.contains(item.nodeID) {
                    let row = i / columns
                    let col = i % columns
                    let baseX = Float(col) * cellWidth
                    let baseY = Float(row) * cellHeight
                    if dragging >= 0 {
                        SetCursorPos(ImVec2(max(0, baseX + dragDelta.x), max(0, baseY + dragDelta.y)))
                    } else {
                        SetCursorPos(ImVec2(baseX, baseY))
                    }
                    renderIconCell(i: i, item: item)
                }
            }

            let _ = handleEmptySpaceClick()
            Popup("##icon_empty_ctx") { [self] in
                actions.onEmptyContextMenu()
            }
            renderMarquee()
            renderCrossWindowDropHighlight()
            let _ = handleGridDragEnd(columns: columns, originScreen: originScreen)
        }
        .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
    }

    @UIBuilder private func renderCrossWindowDropHighlight() -> Void {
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

    // MARK: - Hit Testing

    private func hitTestIconCell(mousePos: ImVec2, cellScreenPos: ImVec2, item: AFPFileInfo) -> Bool {
        let localX = mousePos.x - cellScreenPos.x
        let localY = mousePos.y - cellScreenPos.y

        let iconX = (cellWidth - iconSize) / 2
        if localX >= iconX && localX < iconX + iconSize
            && localY >= 0 && localY < iconSize {
            if let (rgba, w, h) = session.iconCache.getHitTestRGBA(for: item), w > 0, h > 0 {
                let scaleX = Float(w) / iconSize
                let scaleY = Float(h) / iconSize
                let texX = min(max(Int((localX - iconX) * scaleX), 0), w - 1)
                let texY = min(max(Int(localY * scaleY), 0), h - 1)
                let alphaIdx = (texY * w + texX) * 4 + 3
                if alphaIdx < rgba.count {
                    return rgba[alphaIdx] > 0
                }
            }
            return true
        }

        let labelY = iconSize - 4
        if localY >= labelY {
            let nameSize = UI.calcTextSize(item.name, font: AppFonts.geneva)
            let labelOffsetX = (cellWidth - nameSize.x) / 2
            if localX >= labelOffsetX && localX < labelOffsetX + nameSize.x
                && localY < labelY + nameSize.y {
                return true
            }
        }

        return false
    }

    private func marqueeHitTestItem(
        marqueeMin: ImVec2, marqueeMax: ImVec2,
        cellScreenPos: ImVec2, item: AFPFileInfo
    ) -> Bool {
        let iconScreenX = cellScreenPos.x + (cellWidth - iconSize) / 2
        let iconScreenY = cellScreenPos.y

        let overlapMinX = max(marqueeMin.x, iconScreenX)
        let overlapMinY = max(marqueeMin.y, iconScreenY)
        let overlapMaxX = min(marqueeMax.x, iconScreenX + iconSize)
        let overlapMaxY = min(marqueeMax.y, iconScreenY + iconSize)

        if overlapMinX < overlapMaxX && overlapMinY < overlapMaxY {
            if let (rgba, w, h) = session.iconCache.getHitTestRGBA(for: item), w > 0, h > 0 {
                let scaleX = Float(w) / iconSize
                let scaleY = Float(h) / iconSize
                let texMinX = min(max(Int((overlapMinX - iconScreenX) * scaleX), 0), w - 1)
                let texMinY = min(max(Int((overlapMinY - iconScreenY) * scaleY), 0), h - 1)
                let texMaxX = min(max(Int(Foundation.ceil((overlapMaxX - iconScreenX) * scaleX)), 0), w - 1)
                let texMaxY = min(max(Int(Foundation.ceil((overlapMaxY - iconScreenY) * scaleY)), 0), h - 1)
                if texMinY <= texMaxY && texMinX <= texMaxX {
                    for texY in texMinY...texMaxY {
                        for texX in texMinX...texMaxX {
                            let alphaIdx = (texY * w + texX) * 4 + 3
                            if alphaIdx < rgba.count && rgba[alphaIdx] > 0 {
                                return true
                            }
                        }
                    }
                }
            } else {
                return true
            }
        }

        let labelScreenY = cellScreenPos.y + iconSize - 4
        let nameSize = UI.calcTextSize(item.name, font: AppFonts.geneva)
        let labelScreenX = cellScreenPos.x + (cellWidth - nameSize.x) / 2
        if marqueeMax.x > labelScreenX && marqueeMin.x < labelScreenX + nameSize.x
            && marqueeMax.y > labelScreenY && marqueeMin.y < labelScreenY + nameSize.y {
            return true
        }

        return false
    }

    // MARK: - Icon Cell

    private func iconTransform(item: AFPFileInfo, isSelected: Bool, isDropTarget: Bool) -> IconTransform {
        var t: IconTransform = []
        if actions.isFolderOpen(item) { t.insert(.open) }
        if isSelected || isDropTarget { t.insert(.selected) }
        return t
    }

    @UIBuilder private func renderIconCell(i: Int, item: AFPFileInfo) -> Void {
        let isSelected = session.selectedNodeIDs.contains(item.nodeID)
        let isDropTarget = (session.dragHoverFolderIndex == i)
        let cellScreenPos = UI.cursorScreenPos
        let _ = {
            if i < session.iconCenters.count {
                session.iconCenters[i] = ImVec2(
                    cellScreenPos.x + cellWidth / 2,
                    cellScreenPos.y + cellHeight / 2
                )
            }
        }()

        let cursorStart = UI.cursorPos

        TapArea("icon_\(item.nodeID)", size: ImVec2(cellWidth, cellHeight)) { [self] in
            Group {
                SetCursorPosX(cursorStart.x + (cellWidth - iconSize) / 2)
                Icon(
                    for: item,
                    size: iconSize,
                    cache: session.iconCache,
                    transform: iconTransform(item: item, isSelected: isSelected, isDropTarget: isDropTarget)
                )
                IconLabel(
                    name: item.name,
                    isSelected: isSelected || isDropTarget,
                    cellWidth: cellWidth,
                    labelColorIndex: item.finderInfo?.finderFlags.labelColor ?? 0
                )
            }
        }
        .onMouseDown { [self] in
            let mousePos = UI.mousePos
            guard hitTestIconCell(mousePos: mousePos, cellScreenPos: cellScreenPos, item: item) else {
                let io = UI.io
                if UI.isMultiSelectKeyDown || io.pointee.KeyShift {
                    session.preMarqueeSelection = session.selectedNodeIDs
                } else {
                    session.selectedNodeIDs.removeAll()
                    session.preMarqueeSelection = []
                }
                session.marqueeStart = mousePos
                session.marqueeMouseDown = true
                return
            }
            session.mouseDownIndex = i
            session.mouseDownPos = mousePos
            let io = UI.io
            if io.pointee.KeyShift,
               let anchorID = session.selectionAnchorNodeID,
               let anchorIdx = session.items.firstIndex(where: { $0.nodeID == anchorID }) {
                let lo = min(anchorIdx, i)
                let hi = max(anchorIdx, i)
                var ids: Set<UInt32> = UI.isMultiSelectKeyDown ? session.selectedNodeIDs : []
                for idx in lo...hi {
                    ids.insert(session.items[idx].nodeID)
                }
                session.selectedNodeIDs = ids
            } else if UI.isMultiSelectKeyDown {
                if session.selectedNodeIDs.contains(item.nodeID) {
                    session.selectedNodeIDs.remove(item.nodeID)
                } else {
                    session.selectedNodeIDs.insert(item.nodeID)
                }
                session.selectionAnchorNodeID = item.nodeID
            } else if !session.selectedNodeIDs.contains(item.nodeID) {
                session.selectedNodeIDs = [item.nodeID]
                session.selectionAnchorNodeID = item.nodeID
            }
        }
        .onDoubleTap { [self] in
            guard hitTestIconCell(mousePos: UI.mousePos, cellScreenPos: cellScreenPos, item: item) else { return }
            actions.onOpenItem(item)
        }
        .onRightClick { [self] in
            guard hitTestIconCell(mousePos: UI.mousePos, cellScreenPos: cellScreenPos, item: item) else {
                OpenPopup.now("##icon_empty_ctx")
                return
            }
            if !session.selectedNodeIDs.contains(item.nodeID) {
                session.selectedNodeIDs = [item.nodeID]
                session.selectionAnchorNodeID = item.nodeID
            }
            OpenPopup.now("##iconctx_\(item.nodeID)")
        }

        Popup("##iconctx_\(item.nodeID)") { [self] in
            actions.onContextMenu(item)
        }
    }

    // MARK: - Empty Space Click & Marquee

    private func handleEmptySpaceClick() {
        guard UI.isWindowHovered() else { return }

        if UI.isMouseClicked(ImGuiMouseButton(ImGuiMouseButton_Right.rawValue))
            && !UI.isAnyItemHovered {
            OpenPopup.now("##icon_empty_ctx")
            return
        }

        guard UI.isMouseClicked(ImGuiMouseButton(ImGuiMouseButton_Left.rawValue))
            && session.mouseDownIndex < 0
            && session.draggingIndex < 0
        else { return }

        let io = UI.io
        if UI.isMultiSelectKeyDown || io.pointee.KeyShift {
            session.preMarqueeSelection = session.selectedNodeIDs
        } else {
            session.selectedNodeIDs.removeAll()
            session.preMarqueeSelection = []
        }
        session.marqueeStart = UI.mousePos
        session.marqueeMouseDown = true
    }

    @UIBuilder private func renderMarquee() -> Void {
        if session.marqueeActive {
            let mousePos = UI.mousePos
            let minX = min(session.marqueeStart.x, mousePos.x)
            let minY = min(session.marqueeStart.y, mousePos.y)
            let maxX = max(session.marqueeStart.x, mousePos.x)
            let maxY = max(session.marqueeStart.y, mousePos.y)

            DrawList(.window) { drawList in
                drawList.pointee.AddRectFilled(
                    ImVec2(minX, minY), ImVec2(maxX, maxY),
                    UI.platinumHighlightU32(alpha: 38), 0, 0
                )
                drawList.pointee.AddRect(
                    ImVec2(minX, minY), ImVec2(maxX, maxY),
                    UI.platinumHighlightU32(alpha: 190), 0.0, Float(1.0), ImDrawFlags(0)
                )
            }

            let _ = updateMarqueeSelection(minX: minX, minY: minY, maxX: maxX, maxY: maxY)
        }
    }

    private func updateMarqueeSelection(minX: Float, minY: Float, maxX: Float, maxY: Float) {
        let halfW = cellWidth / 2
        let halfH = cellHeight / 2
        let mMin = ImVec2(minX, minY)
        let mMax = ImVec2(maxX, maxY)
        var newSelection = session.preMarqueeSelection
        let count = min(session.iconCenters.count, session.items.count)
        for i in 0..<count {
            let c = session.iconCenters[i]
            guard c.x + halfW >= minX && c.x - halfW <= maxX
                && c.y + halfH >= minY && c.y - halfH <= maxY else { continue }
            let cellTopLeft = ImVec2(c.x - halfW, c.y - halfH)
            if marqueeHitTestItem(
                marqueeMin: mMin, marqueeMax: mMax,
                cellScreenPos: cellTopLeft, item: session.items[i]
            ) {
                newSelection.insert(session.items[i].nodeID)
            }
        }
        session.selectedNodeIDs = newSelection
    }

    // MARK: - Drag End (Folder Drop, Cross-Window Drop, or Multi-Icon Reposition)

    /// - Returns: `false` if the icons get a new position in this window.
    private func tryHandleDropIntoTarget(mousePos: ImVec2) -> Bool {
        let draggedItems = session.selectedItems
        guard !draggedItems.isEmpty else { return false }

        // 1. Drop onto a Network Map node or another open writable AFP Finder window
        //    (same-volume move OR cross-server / cross-volume copy!)
        if let appState {
            let payload = ActiveDragPayload(
                sourceSession: session,
                items: draggedItems
            )
            if appState.completeInAppDragDrop(payload: payload) {
                return true
            }
        }

        // Nothing takes the icons there, so they stay where they were.
        guard isPointerOverIconArea else { return true }

        // 2. Drop onto a folder icon in this window
        let folderIdx = findHoveredFolderIndex(at: mousePos)
        if folderIdx >= 0 && folderIdx < session.items.count {
            let destFolder = session.items[folderIdx]
            session.moveItems(
                session.operationItems(draggedItems),
                to: destFolder.nodeID,
                sourceSession: session
            )
            return true
        }

        return false
    }

    private func handleGridDragEnd(columns: Int, originScreen: ImVec2) {
        let dragIdx = session.draggingIndex
        guard dragIdx >= 0, dragIdx < session.items.count,
              !UI.isMouseDown(ImGuiMouseButton(ImGuiMouseButton_Left.rawValue)) else {
            return
        }

        let mousePos = UI.mousePos
        defer {
            session.draggingIndex = -1
            session.dragHoverFolderIndex = -1
            session.mouseDownIndex = -1
            session.iconPositionOverrides.removeAll()
            appState?.activeDrag = nil
        }

        if tryHandleDropIntoTarget(mousePos: mousePos) {
            return
        }

        let anchorCol = dragIdx % columns
        let anchorRow = dragIdx / columns
        let deltaX = (mousePos.x - originScreen.x - session.dragOffset.x) - Float(anchorCol) * cellWidth
        let deltaY = (mousePos.y - originScreen.y - session.dragOffset.y) - Float(anchorRow) * cellHeight

        var indicesToSave: [Int] = []
        for j in 0..<session.items.count {
            let r = j / columns
            let c = j % columns
            var fi = session.items[j].finderInfo ?? FinderInfo(isDirectory: session.items[j].isDirectory)
            if session.selectedNodeIDs.contains(session.items[j].nodeID) {
                let newX = max(8, Float(c) * cellWidth + 8 + deltaX)
                let newY = max(8, Float(r) * cellHeight + 8 + deltaY)
                fi.location = (v: BrowserSession.clampInt16(newY), h: BrowserSession.clampInt16(newX))
                indicesToSave.append(j)
            } else {
                fi.location = (
                    v: BrowserSession.clampInt16(Float(r) * cellHeight + 8),
                    h: BrowserSession.clampInt16(Float(c) * cellWidth + 8)
                )
            }
            session.items[j].finderInfo = fi
        }
        saveIconPositions(indices: indicesToSave)
    }

    /// - Parameter positions: Where the icons were drawn, which for items without a Finder position
    ///   differs from the stored one.
    private func handleDragEnd(positions: [ImVec2], offsetH: Float, offsetV: Float, originScreen: ImVec2) {
        let dragIdx = session.draggingIndex
        guard dragIdx >= 0, dragIdx < session.items.count, positions.count == session.items.count else { return }
        guard !UI.isMouseDown(ImGuiMouseButton(ImGuiMouseButton_Left.rawValue)) else { return }

        let mousePos = UI.mousePos
        defer {
            session.draggingIndex = -1
            session.dragHoverFolderIndex = -1
            session.mouseDownIndex = -1
            session.iconPositionOverrides.removeAll()
            appState?.activeDrag = nil
        }

        if tryHandleDropIntoTarget(mousePos: mousePos) {
            return
        }

        let anchorLocalX = positions[dragIdx].x - offsetH
        let anchorLocalY = positions[dragIdx].y - offsetV
        let deltaX = (mousePos.x - originScreen.x - session.dragOffset.x) - anchorLocalX
        let deltaY = (mousePos.y - originScreen.y - session.dragOffset.y) - anchorLocalY

        var indicesToSave: [Int] = []
        for j in 0..<session.items.count where session.selectedNodeIDs.contains(session.items[j].nodeID) {
            var fi = session.items[j].finderInfo ?? FinderInfo(isDirectory: session.items[j].isDirectory)
            let newH = max(0, positions[j].x + deltaX)
            let newV = max(0, positions[j].y + deltaY)
            fi.location = (v: BrowserSession.clampInt16(newV), h: BrowserSession.clampInt16(newH))
            session.items[j].finderInfo = fi
            indicesToSave.append(j)
        }
        saveIconPositions(indices: indicesToSave)
    }

    private func saveIconPositions(indices: [Int]) {
        // Icons may be arranged on screen in a read-only window, but nothing is written back.
        guard !session.isReadOnly else { return }
        // The item's own folder: the window may already be on its way to another one.
        let payload: [(name: String, folder: UInt32, fi: FinderInfo)] = indices.compactMap { idx in
            guard idx >= 0, idx < session.items.count, let fi = session.items[idx].finderInfo else { return nil }
            return (session.items[idx].name, session.items[idx].parentDirectoryID, fi)
        }
        guard !payload.isEmpty else { return }

        Task { @MainActor in
            for entry in payload {
                try? await session.client.setFileDirParams(
                    volumeID: session.volumeID,
                    directoryID: entry.folder,
                    path: entry.name,
                    finderInfo: entry.fi
                )
            }
        }
    }

    /// Find the nearest icon in a given direction from the current selection.
    func findNearest(from currentIdx: Int, centers: [ImVec2], dx: Int, dy: Int) -> Int {
        guard !centers.isEmpty else { return 0 }
        guard currentIdx >= 0, currentIdx < centers.count else {
            return min(max(0, currentIdx), centers.count - 1)
        }

        let cur = centers[currentIdx]
        var bestIdx = currentIdx
        var bestDist: Float = .greatestFiniteMagnitude

        for i in 0..<centers.count {
            if i == currentIdx { continue }
            let c = centers[i]
            let relX = c.x - cur.x
            let relY = c.y - cur.y

            if dx > 0 && relX <= 5 { continue }
            if dx < 0 && relX >= -5 { continue }
            if dy > 0 && relY <= 5 { continue }
            if dy < 0 && relY >= -5 { continue }

            let alongDist: Float
            let crossDist: Float
            if dx != 0 {
                alongDist = abs(relX)
                crossDist = abs(relY)
            } else {
                alongDist = abs(relY)
                crossDist = abs(relX)
            }

            let dist = alongDist + crossDist * 3.0
            if dist < bestDist {
                bestDist = dist
                bestIdx = i
            }
        }

        return bestIdx
    }
}
