// IconGridView.swift
// AfterTalkGUI
//
// Icon grid view — handles freeform and auto-grid icon layout, drag-and-drop
// icon repositioning, marquee (rubber-band) selection, and per-icon rendering.

import SwiftImGui
import CImGui
import AFPProtocol

/// Callbacks for icon grid actions that bubble up to the parent screen.
@MainActor
struct IconGridActions {
    var onOpenItem: (AFPFileInfo) -> Void = { _ in }
    var onContextMenu: (AFPFileInfo) -> Void = { _ in }
    var isFolderOpen: (AFPFileInfo) -> Bool = { _ in false }
}

@MainActor
struct IconGridView {
    let session: BrowserSession
    let actions: IconGridActions

    private let iconSize: Float = 32
    private let cellWidth: Float = 90
    private let cellHeight: Float = 70

    func render() {
        if session.isLoading {
            TextDisabled("Loading...").render()
            return
        }
        if !session.error.isEmpty {
            TextWrapped(session.error)
                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(1, 0.2, 0.2, 1))
                .render()
            return
        }

        let availHeight = UI.contentRegionAvail.y

        // Global drag state machine
        updateDragState()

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

    // MARK: - Drag State Machine

    private func updateDragState() {
        let mouseDown = UI.isMouseDown(ImGuiMouseButton(ImGuiMouseButton_Left.rawValue))

        if session.draggingIndex < 0 && session.mouseDownIndex >= 0 && mouseDown {
            let mousePos = UI.mousePos
            let dx = mousePos.x - session.mouseDownPos.x
            let dy = mousePos.y - session.mouseDownPos.y
            if dx * dx + dy * dy > 16 {
                session.draggingIndex = session.mouseDownIndex
                if !session.selectedIndices.contains(session.mouseDownIndex) {
                    session.selectedIndices = [session.mouseDownIndex]
                }
                session.dragOffset = ImVec2(cellWidth / 2, cellHeight / 2)
            }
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

    // MARK: - Freeform Layout

    private func renderFreeformLayout(availHeight: Float) {
        var minH: Float = .greatestFiniteMagnitude
        var minV: Float = .greatestFiniteMagnitude
        var maxH: Float = 0
        var maxV: Float = 0
        for item in session.items {
            let pos = item.finderInfo?.location ?? (v: 0, h: 0)
            let h = Float(pos.h)
            let v = Float(pos.v)
            minH = min(minH, h); minV = min(minV, v)
            maxH = max(maxH, h + cellWidth); maxV = max(maxV, v + cellHeight)
        }
        let offsetH = minH - 8
        let offsetV = minV - 8
        let canvasWidth = maxH - offsetH
        let canvasHeight = maxV - offsetV

        var childFlags = ImGuiWindowFlags(
            ImGuiWindowFlags_AlwaysVerticalScrollbar.rawValue |
            ImGuiWindowFlags_AlwaysHorizontalScrollbar.rawValue
        )
        if session.draggingIndex >= 0 || session.marqueeActive {
            childFlags |= ImGuiWindowFlags(ImGuiWindowFlags_NoScrollWithMouse.rawValue)
        }
        if ImGui.BeginChild("##icon_view", ImVec2(-1, availHeight), 0, childFlags) {
            let originScreen = UI.cursorScreenPos
            ImGui.Dummy(ImVec2(canvasWidth, canvasHeight))
            session.iconCenters = Array(repeating: ImVec2(0, 0), count: session.items.count)

            func iconCursorPos(for i: Int) -> ImVec2 {
                let pos = session.items[i].finderInfo?.location ?? (v: 0, h: 0)
                return ImVec2(Float(pos.h) - offsetH, Float(pos.v) - offsetV)
            }

            let selected = session.selectedIndices
            let dragging = session.draggingIndex

            for i in 0..<session.items.count {
                if selected.contains(i) || dragging == i { continue }
                ImGui.SetCursorPos(iconCursorPos(for: i))
                renderIconCell(i: i, item: session.items[i])
            }
            for i in 0..<session.items.count {
                if !selected.contains(i) || dragging == i { continue }
                ImGui.SetCursorPos(iconCursorPos(for: i))
                renderIconCell(i: i, item: session.items[i])
            }
            if session.draggingIndex >= 0 {
                let mousePos = UI.mousePos
                let localX = mousePos.x - originScreen.x - session.dragOffset.x
                let localY = mousePos.y - originScreen.y - session.dragOffset.y
                ImGui.SetCursorPos(ImVec2(max(0, localX), max(0, localY)))
                renderIconCell(i: session.draggingIndex, item: session.items[session.draggingIndex])
            }

            handleEmptySpaceClick()
            renderMarquee()
            handleDragEnd(offsetH: offsetH, offsetV: offsetV, originScreen: originScreen)
        }
        ImGui.EndChild()
    }

    // MARK: - Grid Layout

    private func renderGridLayout(availHeight: Float) {
        var gridChildFlags = ImGuiWindowFlags(
            ImGuiWindowFlags_AlwaysVerticalScrollbar.rawValue |
            ImGuiWindowFlags_AlwaysHorizontalScrollbar.rawValue
        )
        if session.draggingIndex >= 0 || session.marqueeActive {
            gridChildFlags |= ImGuiWindowFlags(ImGuiWindowFlags_NoScrollWithMouse.rawValue)
        }
        if ImGui.BeginChild("##icon_view", ImVec2(-1, availHeight), 0, gridChildFlags) {
            let availWidth = UI.contentRegionAvail.x
            let columns = max(1, Int(availWidth / cellWidth))
            let totalRows = (session.items.count + columns - 1) / columns
            let originScreen = UI.cursorScreenPos
            ImGui.Dummy(ImVec2(availWidth, Float(totalRows) * cellHeight))
            session.iconCenters = Array(repeating: ImVec2(0, 0), count: session.items.count)

            func gridPos(for index: Int) -> ImVec2 {
                let row = index / columns
                let col = index % columns
                return ImVec2(Float(col) * cellWidth, Float(row) * cellHeight)
            }

            let selected = session.selectedIndices
            let dragging = session.draggingIndex

            for i in 0..<session.items.count {
                if selected.contains(i) || dragging == i { continue }
                ImGui.SetCursorPos(gridPos(for: i))
                renderIconCell(i: i, item: session.items[i])
            }
            for i in 0..<session.items.count {
                if !selected.contains(i) || dragging == i { continue }
                ImGui.SetCursorPos(gridPos(for: i))
                renderIconCell(i: i, item: session.items[i])
            }
            if session.draggingIndex >= 0 {
                let mousePos = UI.mousePos
                let localX = mousePos.x - originScreen.x - session.dragOffset.x
                let localY = mousePos.y - originScreen.y - session.dragOffset.y
                ImGui.SetCursorPos(ImVec2(max(0, localX), max(0, localY)))
                renderIconCell(i: session.draggingIndex, item: session.items[session.draggingIndex])
            }

            handleEmptySpaceClick()
            renderMarquee()

            // Grid drag end — assign positions to all items
            if session.draggingIndex >= 0 && !UI.isMouseDown(ImGuiMouseButton(ImGuiMouseButton_Left.rawValue)) {
                let dragIdx = session.draggingIndex
                let mousePos = UI.mousePos
                let newX = mousePos.x - originScreen.x - session.dragOffset.x
                let newY = mousePos.y - originScreen.y - session.dragOffset.y

                for j in 0..<session.items.count {
                    let r = j / columns
                    let c = j % columns
                    session.items[j].finderInfo?.location = (v: Int16(Float(r) * cellHeight + 8), h: Int16(Float(c) * cellWidth + 8))
                }
                session.items[dragIdx].finderInfo?.location = (v: Int16(max(0, newY)), h: Int16(max(0, newX)))
                saveIconPosition(index: dragIdx)
                session.draggingIndex = -1
                session.mouseDownIndex = -1
                session.iconPositionOverrides.removeAll()
            }
        }
        ImGui.EndChild()
    }

    // MARK: - Hit Testing

    /// Test whether a click position hits the icon image (non-transparent pixels) or the label text.
    /// Returns false for clicks on transparent/empty areas within the cell.
    private func hitTestIconCell(mousePos: ImVec2, cellScreenPos: ImVec2, item: AFPFileInfo) -> Bool {
        let localX = mousePos.x - cellScreenPos.x
        let localY = mousePos.y - cellScreenPos.y

        // Check icon image area (32x32, centered horizontally)
        let iconX = (cellWidth - iconSize) / 2
        if localX >= iconX && localX < iconX + iconSize
            && localY >= 0 && localY < iconSize {
            if let (rgba, w, h) = session.iconCache.getHitTestRGBA(for: item) {
                let scaleX = Float(w) / iconSize
                let scaleY = Float(h) / iconSize
                let texX = min(max(Int((localX - iconX) * scaleX), 0), w - 1)
                let texY = min(max(Int(localY * scaleY), 0), h - 1)
                let alpha = rgba[(texY * w + texX) * 4 + 3]
                return alpha > 0
            }
            return true  // Can't determine alpha, assume hit
        }

        // Check label area (below icon, centered text)
        let labelY = iconSize - 4  // IconLabel offsets cursor by -4 from icon bottom
        if localY >= labelY {
            if let geneva = AppFonts.geneva { ImGui.PushFont(geneva) }
            let nameSize = ImGui.CalcTextSize(item.name, nil, false, 0)
            if AppFonts.geneva != nil { ImGui.PopFont() }
            let labelOffsetX = (cellWidth - nameSize.x) / 2
            if localX >= labelOffsetX && localX < labelOffsetX + nameSize.x
                && localY < labelY + nameSize.y {
                return true
            }
        }

        return false
    }

    /// Test whether a marquee rectangle overlaps any non-transparent icon pixels or the label text.
    private func marqueeHitTestItem(
        marqueeMin: ImVec2, marqueeMax: ImVec2,
        cellScreenPos: ImVec2, item: AFPFileInfo
    ) -> Bool {
        // Check icon image area (32x32, centered horizontally in cell)
        let iconScreenX = cellScreenPos.x + (cellWidth - iconSize) / 2
        let iconScreenY = cellScreenPos.y

        let overlapMinX = max(marqueeMin.x, iconScreenX)
        let overlapMinY = max(marqueeMin.y, iconScreenY)
        let overlapMaxX = min(marqueeMax.x, iconScreenX + iconSize)
        let overlapMaxY = min(marqueeMax.y, iconScreenY + iconSize)

        if overlapMinX < overlapMaxX && overlapMinY < overlapMaxY {
            if let (rgba, w, h) = session.iconCache.getHitTestRGBA(for: item) {
                let scaleX = Float(w) / iconSize
                let scaleY = Float(h) / iconSize
                let texMinX = max(Int((overlapMinX - iconScreenX) * scaleX), 0)
                let texMinY = max(Int((overlapMinY - iconScreenY) * scaleY), 0)
                let texMaxX = min(Int(ceilf((overlapMaxX - iconScreenX) * scaleX)), w - 1)
                let texMaxY = min(Int(ceilf((overlapMaxY - iconScreenY) * scaleY)), h - 1)
                for texY in texMinY...texMaxY {
                    for texX in texMinX...texMaxX {
                        if rgba[(texY * w + texX) * 4 + 3] > 0 {
                            return true
                        }
                    }
                }
            } else {
                return true  // Can't determine, assume hit
            }
        }

        // Check label area
        let labelScreenY = cellScreenPos.y + iconSize - 4
        if let geneva = AppFonts.geneva { ImGui.PushFont(geneva) }
        let nameSize = ImGui.CalcTextSize(item.name, nil, false, 0)
        if AppFonts.geneva != nil { ImGui.PopFont() }
        let labelScreenX = cellScreenPos.x + (cellWidth - nameSize.x) / 2
        if marqueeMax.x > labelScreenX && marqueeMin.x < labelScreenX + nameSize.x
            && marqueeMax.y > labelScreenY && marqueeMin.y < labelScreenY + nameSize.y {
            return true
        }

        return false
    }

    // MARK: - Icon Cell

    private func iconTransform(item: AFPFileInfo, isSelected: Bool) -> IconTransform {
        var t: IconTransform = []
        if actions.isFolderOpen(item) { t.insert(.open) }
        if isSelected { t.insert(.selected) }
        return t
    }

    private func renderIconCell(i: Int, item: AFPFileInfo) {
        let isSelected = session.selectedIndices.contains(i)

        let cellScreenPos = UI.cursorScreenPos
        session.iconCenters[i] = ImVec2(
            cellScreenPos.x + cellWidth / 2,
            cellScreenPos.y + cellHeight / 2
        )

        let cursorStart = UI.cursorPos

        TapArea("icon_\(i)", size: ImVec2(cellWidth, cellHeight)) {
            Group {
                SetCursorPosX(cursorStart.x + (cellWidth - iconSize) / 2)
                Icon(for: item, size: iconSize, cache: session.iconCache, transform: iconTransform(item: item, isSelected: isSelected))
                IconLabel(name: item.name, isSelected: isSelected, cellWidth: cellWidth)
            }
        }
        .onMouseDown { [self] in
            let mousePos = UI.mousePos
            guard hitTestIconCell(mousePos: mousePos, cellScreenPos: cellScreenPos, item: item) else {
                // Missed icon/label — treat as empty space click
                let io = UI.io
                if io.pointee.KeySuper || io.pointee.KeyShift {
                    session.preMarqueeSelection = session.selectedIndices
                } else {
                    session.selectedIndices.removeAll()
                    session.preMarqueeSelection = []
                }
                session.marqueeStart = mousePos
                session.marqueeMouseDown = true
                return
            }
            session.mouseDownIndex = i
            session.mouseDownPos = mousePos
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
        .onDoubleTap { [self] in
            guard hitTestIconCell(mousePos: UI.mousePos, cellScreenPos: cellScreenPos, item: item) else { return }
            actions.onOpenItem(item)
        }
        .onRightClick { [self] in
            guard hitTestIconCell(mousePos: UI.mousePos, cellScreenPos: cellScreenPos, item: item) else { return }
            if !session.selectedIndices.contains(i) {
                session.selectedIndices = [i]
            }
            OpenPopup.now("##iconctx_\(i)")
        }
        .render()

        // Context menu popup
        Popup("##iconctx_\(i)") { [self] in
            actions.onContextMenu(item)
        }
    }

    // MARK: - Empty Space Click & Marquee

    private func handleEmptySpaceClick() {
        guard UI.isWindowHovered()
            && UI.isMouseClicked(ImGuiMouseButton(ImGuiMouseButton_Left.rawValue))
            && session.mouseDownIndex < 0
            && session.draggingIndex < 0
        else { return }

        let io = UI.io
        if io.pointee.KeySuper || io.pointee.KeyShift {
            session.preMarqueeSelection = session.selectedIndices
        } else {
            session.selectedIndices.removeAll()
            session.preMarqueeSelection = []
        }
        session.marqueeStart = UI.mousePos
        session.marqueeMouseDown = true
    }

    private func renderMarquee() {
        guard session.marqueeActive else { return }

        let mousePos = UI.mousePos
        let minX = min(session.marqueeStart.x, mousePos.x)
        let minY = min(session.marqueeStart.y, mousePos.y)
        let maxX = max(session.marqueeStart.x, mousePos.x)
        let maxY = max(session.marqueeStart.y, mousePos.y)

        let drawList = ImGui.GetWindowDrawList()!
        drawList.pointee.AddRectFilled(
            ImVec2(minX, minY), ImVec2(maxX, maxY),
            IM_COL32(0, 0, 153, 30), 0, 0
        )
        drawList.pointee.AddRect(
            ImVec2(minX, minY), ImVec2(maxX, maxY),
            IM_COL32(0, 0, 153, 180), 0, 0, 1
        )

        let halfW = cellWidth / 2
        let halfH = cellHeight / 2
        let mMin = ImVec2(minX, minY)
        let mMax = ImVec2(maxX, maxY)
        var newSelection = session.preMarqueeSelection
        for i in 0..<session.iconCenters.count {
            let c = session.iconCenters[i]
            // Quick reject: cell rect doesn't overlap marquee
            guard c.x + halfW >= minX && c.x - halfW <= maxX
                && c.y + halfH >= minY && c.y - halfH <= maxY else { continue }
            let cellTopLeft = ImVec2(c.x - halfW, c.y - halfH)
            if marqueeHitTestItem(
                marqueeMin: mMin, marqueeMax: mMax,
                cellScreenPos: cellTopLeft, item: session.items[i]
            ) {
                newSelection.insert(i)
            }
        }
        session.selectedIndices = newSelection
    }

    // MARK: - Drag End

    private func handleDragEnd(offsetH: Float, offsetV: Float, originScreen: ImVec2) {
        guard session.draggingIndex >= 0 else { return }
        guard !UI.isMouseDown(ImGuiMouseButton(ImGuiMouseButton_Left.rawValue)) else { return }

        let dragIdx = session.draggingIndex
        let mousePos = UI.mousePos
        let localX = mousePos.x - originScreen.x - session.dragOffset.x
        let localY = mousePos.y - originScreen.y - session.dragOffset.y

        let finderH = Int16(max(0, localX + offsetH))
        let finderV = Int16(max(0, localY + offsetV))
        session.items[dragIdx].finderInfo?.location = (v: finderV, h: finderH)

        saveIconPosition(index: dragIdx)
        session.draggingIndex = -1
        session.mouseDownIndex = -1
        session.iconPositionOverrides.removeAll()
    }

    private func saveIconPosition(index: Int) {
        guard index >= 0, index < session.items.count else { return }
        let item = session.items[index]
        guard let fi = item.finderInfo else { return }

        Task { @MainActor in
            try? await session.client.setFileDirParams(
                volumeID: session.volumeID,
                directoryID: session.currentDirectoryID,
                path: item.name,
                finderInfo: fi
            )
        }
    }

    /// Find the nearest icon in a given direction from the current selection.
    func findNearest(from currentIdx: Int, centers: [ImVec2], dx: Int, dy: Int) -> Int {
        guard currentIdx >= 0, currentIdx < centers.count else {
            return max(0, currentIdx)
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
