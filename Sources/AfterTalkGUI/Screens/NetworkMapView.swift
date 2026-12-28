// NetworkMapView.swift
// AfterTalkGUI
//
// Live, interactive Centered Orthogonal Bus Network Map rendered declaratively
// inside `MainWindowScreen` via SwiftImGui `Canvas` + `TapArea`:
// - Center (0, 0): AfterTalk ("This Mac") hub with active service summary
// - Strictly horizontal/vertical 90° fabric-colored bus connectors (zero diagonals)
// - Left side: Local ports (EtherTalk, TashTalk USB, LToUDP, TCP/IP) -> local devices
//   with crisp teal MacIP IPv4 lease badges
// - Right side: Remote gateways (P2P WebRTC peers, RTMP/AURP routers) -> remote devices/zones
// - Bottom center: ARAP / PPP Dial-In clients hanging straight down on dashed green lines
// - Floating bottom-left transport color legend chip + bottom-right `- | Fit | +` zoom controls
//   inside the map canvas
// - Single bottom footer bar with fixed-position `Map | Chooser` segmented toggle on the left,
//   live node inspector / summary in the center, and contextual 1-click actions on the right.

import Foundation
import SwiftImGui
import CImGui
import AfterTalkClient

// MARK: - Shared Bottom-Left `Map | Chooser` Platinum Segmented Toggle

/// Compact 2-segment Classic Mac OS 9 Platinum bevel switch (`Map | Chooser`).
/// Placed at the exact same bottom-left origin in both `NetworkMapView` and
/// `ChooserBodyView` so toggling back and forth never moves the mouse target.
@MainActor
struct MainWindowViewModeToggle: UIComponent {
    static let mapSegmentWidth: Float = 52
    static let chooserSegmentWidth: Float = 66
    static let totalWidth: Float = mapSegmentWidth + chooserSegmentWidth

    let state: AppState

    func render() {
        renderBody()
    }

    @UIBuilder private func renderBody() -> Void {
        let height = UI.frameHeight
        let mapW = Self.mapSegmentWidth
        let chooserW = Self.chooserSegmentWidth
        let totalW = Self.totalWidth
        let mode = state.mainWindowViewMode
        let isDark = UI.isDarkMode

        Group {
            let origin = UI.cursorPos
            Canvas(width: totalW, height: height) { dl, rect in
                let leftRect = (rect.minX, rect.minY, rect.minX + mapW, rect.maxY)
                let rightRect = (rect.minX + mapW, rect.minY, rect.maxX, rect.maxY)
                Self.drawSegment(
                    dl: dl,
                    bounds: leftRect,
                    label: "Map",
                    isSelected: mode == .map,
                    isLeftCap: true,
                    isDark: isDark
                )
                Self.drawSegment(
                    dl: dl,
                    bounds: rightRect,
                    label: "Chooser",
                    isSelected: mode == .chooser,
                    isLeftCap: false,
                    isDark: isDark
                )
            }
            SetCursorPos(origin)
            TapArea("##mw_toggle_map", size: ImVec2(mapW, height))
                .onTap { state.setMainWindowViewMode(.map) }
            SetCursorPos(ImVec2(origin.x + mapW, origin.y))
            TapArea("##mw_toggle_chooser", size: ImVec2(chooserW, height))
                .onTap { state.setMainWindowViewMode(.chooser) }
        }
    }

    private static func drawSegment(
        dl: UnsafeMutablePointer<ImDrawList>,
        bounds: (minX: Float, minY: Float, maxX: Float, maxY: Float),
        label: String,
        isSelected: Bool,
        isLeftCap: Bool,
        isDark: Bool
    ) {
        let x0 = bounds.minX.rounded(.down)
        let y0 = bounds.minY.rounded(.down)
        let x1 = bounds.maxX.rounded(.down)
        let y1 = bounds.maxY.rounded(.down)
        let width = x1 - x0
        let height = y1 - y0
        let font = AppFonts.charcoalSmall ?? AppFonts.charcoal
        let fontSize = font != nil ? (AppFonts.charcoalSmall != nil ? Float(13) : UI.fontSize) : UI.fontSize

        let borderCol: ImU32 = isDark ? IM_COL32(0x10, 0x10, 0x14, 0xFF) : IM_COL32(0x00, 0x00, 0x00, 0xFF)
        let fillCol: ImU32
        let topLeftBevel: ImU32
        let botRightBevel: ImU32
        let textCol: ImU32

        if isSelected {
            fillCol = isDark ? IM_COL32(0x20, 0x20, 0x26, 0xFF) : IM_COL32(0xBF, 0xBF, 0xBF, 0xFF)
            topLeftBevel = isDark ? IM_COL32(0x14, 0x14, 0x18, 0xFF) : IM_COL32(0x88, 0x88, 0x88, 0xFF)
            botRightBevel = isDark ? IM_COL32(0x3C, 0x3C, 0x46, 0xFF) : IM_COL32(0xE8, 0xE8, 0xE8, 0xFF)
            textCol = isDark ? IM_COL32(0xF4, 0xF4, 0xFA, 0xFF) : IM_COL32(0x00, 0x00, 0x00, 0xFF)
        } else {
            fillCol = isDark ? IM_COL32(0x34, 0x34, 0x3D, 0xFF) : IM_COL32(0xE2, 0xE2, 0xE2, 0xFF)
            topLeftBevel = isDark ? IM_COL32(0x4C, 0x4C, 0x58, 0xFF) : IM_COL32(0xFF, 0xFF, 0xFF, 0xFF)
            botRightBevel = isDark ? IM_COL32(0x1D, 0x1D, 0x22, 0xFF) : IM_COL32(0x99, 0x99, 0x99, 0xFF)
            textCol = isDark ? IM_COL32(0xDC, 0xDC, 0xE6, 0xFF) : IM_COL32(0x11, 0x11, 0x11, 0xFF)
        }

        CImGui_DrawListAddRectFilled(dl, x0, y0, x1, y1, fillCol)

        let bx0 = isLeftCap ? x0 + 1 : x0
        let bx1 = x1 - 1
        CImGui_DrawListAddLine(dl, bx0, y0 + 1.5, bx1, y0 + 1.5, topLeftBevel, 1.0)
        CImGui_DrawListAddLine(dl, bx0 + 0.5, y0 + 1, bx0 + 0.5, y1 - 1, topLeftBevel, 1.0)
        CImGui_DrawListAddLine(dl, bx0, y1 - 1.5, bx1, y1 - 1.5, botRightBevel, 1.0)
        CImGui_DrawListAddLine(dl, bx1 - 0.5, y0 + 1, bx1 - 0.5, y1 - 1, botRightBevel, 1.0)

        CImGui_DrawListAddLine(dl, x0, y0 + 0.5, x1, y0 + 0.5, borderCol, 1.0)
        CImGui_DrawListAddLine(dl, x0, y1 - 0.5, x1, y1 - 0.5, borderCol, 1.0)
        if isLeftCap {
            CImGui_DrawListAddLine(dl, x0 + 0.5, y0, x0 + 0.5, y1, borderCol, 1.0)
        }
        CImGui_DrawListAddLine(dl, x1 - 0.5, y0, x1 - 0.5, y1, borderCol, 1.0)

        let textSize = UI.calcTextSize(label, font: font)
        let tx = (x0 + (width - textSize.x) * 0.5).rounded()
        let ty = (y0 + (height - textSize.y) * 0.5 + (isSelected ? 0.5 : 0.0)).rounded()
        label.withCString { cstr in
            CImGui_DrawListAddText(dl, font, fontSize, tx, ty, textCol, cstr)
        }
    }
}

// MARK: - Live Interactive Network Map Screen Body

@MainActor
struct NetworkMapView: Screen {
    let state: AppState

    private var mapState: NetworkMapViewState { state.networkMapState }

    private let nonScrollingChildFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue
    )

    @UIBuilder var body: Void {
        let snapshot = state.buildNetworkMapSnapshot()
        let layout = NetworkMapLayoutEngine.layout(snapshot: snapshot)

        // Keep selection valid across live refreshes
        let selectedNode: NetworkMapNode? = {
            guard let id = mapState.selectedNodeID else { return nil }
            if let found = snapshot.node(withID: id) {
                return found
            }
            mapState.selectedNodeID = nil
            return nil
        }()

        // Keyboard shortcuts while main window is focused in Map mode
        KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue), suppressWhenControlFocused: true) { [self] in
            mapState.selectedNodeID = nil
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_Enter.rawValue), suppressWhenControlFocused: true) { [self] in
            if let node = selectedNode {
                state.triggerPrimaryActionForNetworkMapNode(node)
            }
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_KeypadEnter.rawValue), suppressWhenControlFocused: true) { [self] in
            if let node = selectedNode {
                state.triggerPrimaryActionForNetworkMapNode(node)
            }
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_R.rawValue), modifiers: .command) { [self] in
            state.refreshNetworkMapDiscovery()
        }

        // Exact same height calculation as `ChooserBodyView` so the bottom Separator and
        // `Map | Chooser` toggle never shift by a single pixel when toggling views!
        ContentRegion { [self] avail in
            let itemGap = UI.itemSpacing.y
            let footerReserve = (itemGap * 4 + 1 + UI.frameHeight + 1).rounded(.up)
            let canvasH = max(180, avail.y - footerReserve)
            let canvasW = max(320, avail.x)

            renderMapCanvas(
                snapshot: snapshot,
                layout: layout,
                selectedNodeID: selectedNode?.id,
                width: canvasW,
                height: canvasH
            )
        }

        Spacing()
        Separator()
        Spacing()

        renderFooter(snapshot: snapshot, selectedNode: selectedNode)
    }

    // MARK: - Interactive Canvas Rendering & Hit-Testing

    @UIBuilder private func renderMapCanvas(
        snapshot: NetworkMapSnapshot,
        layout: NetworkMapLayout,
        selectedNodeID: String?,
        width: Float,
        height: Float
    ) -> Void {
        // Re-fit automatically when first opened or when topology changes (unless user panned/zoomed)
        let topoKey = snapshot.nodes.map(\.id).joined(separator: "|")
        let viewportSize = ImVec2(width, height)
        let resizedSignificantly = abs(viewportSize.x - mapState.lastViewportSize.x) > 8
            || abs(viewportSize.y - mapState.lastViewportSize.y) > 8

        if !mapState.hasFittedOnce || (!mapState.hasManualCamera && (topoKey != mapState.lastTopologyKey || resizedSignificantly)) {
            mapState.fit(bounds: layout.bounds, in: viewportSize)
            mapState.lastTopologyKey = topoKey
        }

        // Lightweight gated traffic pulse update (no-op when counters are steady)
        mapState.updateTrafficPulses(edges: layout.edges, deltaTime: UI.io.pointee.DeltaTime)

        let isDark = UI.isDarkMode
        let isActiveWindow = UI.isWindowActive
        let origin = UI.cursorScreenPos
        let viewportRect = ScreenRect(
            minX: origin.x,
            minY: origin.y,
            maxX: origin.x + viewportSize.x,
            maxY: origin.y + viewportSize.y
        )

        // Compute bottom-right `- | Fit | +` zoom strip rect and bottom-left legend rect in screen coords
        let zoomButtons = zoomButtonRects(in: viewportRect)
        let legendFabrics = snapshot.activeFabrics.isEmpty ? [NetworkMapFabric.etherTalk] : snapshot.activeFabrics
        let legendRect = computeLegendRect(fabrics: legendFabrics, in: viewportRect)

        // Precompute screen rects for every node card so both drawing and hit-testing use exact pixels
        let screenNodes: [(layout: NetworkMapNodeLayout, rect: ScreenRect)] = layout.nodes.map { item in
            (item, worldToScreen(item.rect, viewport: viewportRect))
        }

        Child(
            "##network_map_canvas_child",
            size: viewportSize,
            childFlags: 0,
            windowFlags: nonScrollingChildFlags
        ) { [self] in
            TapArea("##network_map_viewport", size: viewportSize, navFocusable: false) {
                Canvas(width: width, height: height) { dl, rect in
                    let canvasRect = ScreenRect(
                        minX: rect.minX,
                        minY: rect.minY,
                        maxX: rect.maxX,
                        maxY: rect.maxY
                    )
                    drawMap(
                        dl: dl,
                        rect: canvasRect,
                        snapshot: snapshot,
                        layout: layout,
                        screenNodes: screenNodes,
                        selectedNodeID: selectedNodeID,
                        legendFabrics: legendFabrics,
                        legendRect: legendRect,
                        zoomButtons: zoomButtons,
                        isDark: isDark,
                        isActiveWindow: isActiveWindow
                    )
                }
            }
            .onHover { [self] hovered in
                handleViewportHoverAndWheel(
                    hovered: hovered,
                    viewportRect: viewportRect,
                    screenNodes: screenNodes,
                    legendRect: legendRect,
                    zoomButtons: zoomButtons,
                    bounds: layout.bounds
                )
            }
            .onMouseDown { [self] in
                handleViewportMouseDown(
                    viewportRect: viewportRect,
                    screenNodes: screenNodes,
                    legendRect: legendRect,
                    zoomButtons: zoomButtons
                )
            }
            .onTap { [self] in
                handleViewportTap(
                    viewportRect: viewportRect,
                    screenNodes: screenNodes,
                    legendRect: legendRect,
                    zoomButtons: zoomButtons,
                    bounds: layout.bounds
                )
            }
            .onDoubleTap { [self] in
                handleViewportDoubleTap(
                    viewportRect: viewportRect,
                    screenNodes: screenNodes,
                    legendRect: legendRect,
                    zoomButtons: zoomButtons,
                    bounds: layout.bounds
                )
            }
        }
    }

    // MARK: - Pointer Interaction (Pan, Zoom, Select, Double-Click)

    private struct ScreenRect {
        let minX: Float
        let minY: Float
        let maxX: Float
        let maxY: Float

        var width: Float { maxX - minX }
        var height: Float { maxY - minY }
        var size: ImVec2 { ImVec2(width, height) }

        func contains(_ pt: ImVec2) -> Bool {
            pt.x >= minX && pt.x <= maxX && pt.y >= minY && pt.y <= maxY
        }
    }

    private struct ZoomButtonRects {
        let container: ScreenRect
        let zoomOut: ScreenRect
        let fit: ScreenRect
        let zoomIn: ScreenRect
    }

    private func zoomButtonRects(in rect: ScreenRect) -> ZoomButtonRects {
        let btnH: Float = 22
        let minusW: Float = 24
        let fitW: Float = 32
        let plusW: Float = 24
        let totalW = minusW + fitW + plusW
        let x0 = (rect.maxX - 10 - totalW).rounded(.down)
        let y0 = (rect.maxY - 10 - btnH).rounded(.down)
        return ZoomButtonRects(
            container: ScreenRect(minX: x0, minY: y0, maxX: x0 + totalW, maxY: y0 + btnH),
            zoomOut: ScreenRect(minX: x0, minY: y0, maxX: x0 + minusW, maxY: y0 + btnH),
            fit: ScreenRect(minX: x0 + minusW, minY: y0, maxX: x0 + minusW + fitW, maxY: y0 + btnH),
            zoomIn: ScreenRect(minX: x0 + minusW + fitW, minY: y0, maxX: x0 + totalW, maxY: y0 + btnH)
        )
    }

    private func computeLegendRect(fabrics: [NetworkMapFabric], in rect: ScreenRect) -> ScreenRect {
        let font = AppFonts.geneva ?? AppFonts.charcoalSmall
        let swatchW: Float = 14
        let swatchGap: Float = 5
        let itemGap: Float = 10
        var totalW: Float = 14 // 7pt horizontal padding on each side
        for (i, fab) in fabrics.enumerated() {
            let lblW = UI.calcTextSize(fab.legendLabel, font: font).x.rounded(.up)
            totalW += swatchW + swatchGap + lblW
            if i + 1 < fabrics.count { totalW += itemGap }
        }
        let maxAllowedW = max(120, rect.size.x - 110)
        let chipW = min(totalW, maxAllowedW).rounded(.up)
        let chipH: Float = 22
        let x0 = (rect.minX + 10).rounded(.down)
        let y0 = (rect.maxY - 10 - chipH).rounded(.down)
        return ScreenRect(minX: x0, minY: y0, maxX: x0 + chipW, maxY: y0 + chipH)
    }

    private func worldToScreen(_ pt: NetworkMapPoint, viewport: ScreenRect) -> ImVec2 {
        let cx = viewport.minX + viewport.size.x * 0.5
        let cy = viewport.minY + viewport.size.y * 0.5
        let sx = cx + (Float(pt.x) - mapState.panX) * mapState.zoom
        let sy = cy + (Float(pt.y) - mapState.panY) * mapState.zoom
        return ImVec2(sx, sy)
    }

    private func worldToScreen(_ rect: NetworkMapRect, viewport: ScreenRect) -> ScreenRect {
        let p0 = worldToScreen(NetworkMapPoint(x: rect.minX, y: rect.minY), viewport: viewport)
        let p1 = worldToScreen(NetworkMapPoint(x: rect.maxX, y: rect.maxY), viewport: viewport)
        return ScreenRect(
            minX: p0.x.rounded(.down),
            minY: p0.y.rounded(.down),
            maxX: p1.x.rounded(.down),
            maxY: p1.y.rounded(.down)
        )
    }

    private func hitTestNode(
        at mouse: ImVec2,
        screenNodes: [(layout: NetworkMapNodeLayout, rect: ScreenRect)]
    ) -> NetworkMapNode? {
        for entry in screenNodes.reversed() {
            if entry.rect.contains(mouse) {
                return entry.layout.node
            }
        }
        return nil
    }

    private func handleViewportHoverAndWheel(
        hovered: Bool,
        viewportRect: ScreenRect,
        screenNodes: [(layout: NetworkMapNodeLayout, rect: ScreenRect)],
        legendRect: ScreenRect,
        zoomButtons: ZoomButtonRects,
        bounds: NetworkMapRect
    ) {
        let mouse = UI.mousePos
        let leftDown = UI.isMouseDown(ImGuiMouseButton(ImGuiMouseButton_Left.rawValue))

        if mapState.isDraggingPan {
            if leftDown {
                let dx = mouse.x - mapState.dragStartMouse.x
                let dy = mouse.y - mapState.dragStartMouse.y
                if dx * dx + dy * dy > 9 {
                    mapState.didDragBeyondThreshold = true
                    mapState.hasManualCamera = true
                }
                if mapState.didDragBeyondThreshold {
                    mapState.panX = mapState.dragStartPan.x - dx / max(0.1, mapState.zoom)
                    mapState.panY = mapState.dragStartPan.y - dy / max(0.1, mapState.zoom)
                }
            } else {
                mapState.isDraggingPan = false
            }
        }

        guard hovered else {
            mapState.hoveredNodeID = nil
            return
        }

        // Hover tracking (suppress behind overlay chips)
        if zoomButtons.container.contains(mouse) || legendRect.contains(mouse) {
            mapState.hoveredNodeID = nil
        } else {
            mapState.hoveredNodeID = hitTestNode(at: mouse, screenNodes: screenNodes)?.id
        }

        // Scroll-wheel zoom anchored cleanly around the cursor position
        let wheel = UI.io.pointee.MouseWheel
        if abs(wheel) > 0.001 {
            let oldZoom = mapState.zoom
            let factor: Float = wheel > 0 ? 1.12 : (1.0 / 1.12)
            let newZoom = min(2.2, max(0.32, oldZoom * factor))
            if abs(newZoom - oldZoom) > 0.0001 {
                let cx = viewportRect.minX + viewportRect.size.x * 0.5
                let cy = viewportRect.minY + viewportRect.size.y * 0.5
                let worldMouseX = mapState.panX + (mouse.x - cx) / oldZoom
                let worldMouseY = mapState.panY + (mouse.y - cy) / oldZoom
                mapState.zoom = newZoom
                mapState.panX = worldMouseX - (mouse.x - cx) / newZoom
                mapState.panY = worldMouseY - (mouse.y - cy) / newZoom
                mapState.hasManualCamera = true
            }
        }
        _ = bounds
    }

    private func handleViewportMouseDown(
        viewportRect: ScreenRect,
        screenNodes: [(layout: NetworkMapNodeLayout, rect: ScreenRect)],
        legendRect: ScreenRect,
        zoomButtons: ZoomButtonRects
    ) {
        let mouse = UI.mousePos
        _ = viewportRect
        mapState.didDragBeyondThreshold = false
        if zoomButtons.container.contains(mouse) || legendRect.contains(mouse) {
            mapState.isDraggingPan = false
            return
        }
        if hitTestNode(at: mouse, screenNodes: screenNodes) != nil {
            mapState.isDraggingPan = false
            return
        }
        // Start empty-canvas pan drag
        mapState.isDraggingPan = true
        mapState.dragStartMouse = mouse
        mapState.dragStartPan = ImVec2(mapState.panX, mapState.panY)
    }

    private func handleViewportTap(
        viewportRect: ScreenRect,
        screenNodes: [(layout: NetworkMapNodeLayout, rect: ScreenRect)],
        legendRect: ScreenRect,
        zoomButtons: ZoomButtonRects,
        bounds: NetworkMapRect
    ) {
        let mouse = UI.mousePos
        if mapState.didDragBeyondThreshold {
            mapState.didDragBeyondThreshold = false
            return
        }
        if zoomButtons.zoomOut.contains(mouse) {
            mapState.zoom = max(0.32, mapState.zoom / 1.18)
            mapState.hasManualCamera = true
            return
        }
        if zoomButtons.fit.contains(mouse) {
            mapState.hasManualCamera = false
            mapState.fit(bounds: bounds, in: viewportRect.size)
            return
        }
        if zoomButtons.zoomIn.contains(mouse) {
            mapState.zoom = min(2.2, mapState.zoom * 1.18)
            mapState.hasManualCamera = true
            return
        }
        if legendRect.contains(mouse) {
            return
        }
        if let hit = hitTestNode(at: mouse, screenNodes: screenNodes) {
            mapState.selectedNodeID = hit.id
        } else {
            mapState.selectedNodeID = nil
        }
    }

    private func handleViewportDoubleTap(
        viewportRect: ScreenRect,
        screenNodes: [(layout: NetworkMapNodeLayout, rect: ScreenRect)],
        legendRect: ScreenRect,
        zoomButtons: ZoomButtonRects,
        bounds: NetworkMapRect
    ) {
        let mouse = UI.mousePos
        if zoomButtons.container.contains(mouse) || legendRect.contains(mouse) {
            return
        }
        if let hit = hitTestNode(at: mouse, screenNodes: screenNodes) {
            mapState.selectedNodeID = hit.id
            state.triggerPrimaryActionForNetworkMapNode(hit)
        } else {
            // Double-click empty canvas -> cleanly auto-fit topology
            mapState.hasManualCamera = false
            mapState.fit(bounds: bounds, in: viewportRect.size)
        }
    }

    // MARK: - ImDrawList Platinum Canvas Renderer

    private func fabricColor(_ fabric: NetworkMapFabric, dark: Bool) -> ImU32 {
        switch fabric {
        case .etherTalk:
            return dark ? IM_COL32(0x6C, 0x94, 0xFF, 0xFF) : IM_COL32(0x22, 0x44, 0xAA, 0xFF)
        case .localTalk:
            return dark ? IM_COL32(0x46, 0xCC, 0xD6, 0xFF) : IM_COL32(0x0C, 0x8B, 0x96, 0xFF)
        case .tcpIP:
            return dark ? IM_COL32(0x8F, 0xA0, 0xCC, 0xFF) : IM_COL32(0x4A, 0x56, 0x78, 0xFF)
        case .p2p:
            return dark ? IM_COL32(0x9E, 0xA4, 0xFF, 0xFF) : IM_COL32(0x5C, 0x62, 0xCC, 0xFF)
        case .router:
            return dark ? IM_COL32(0xF0, 0xA9, 0x44, 0xFF) : IM_COL32(0xC4, 0x7A, 0x14, 0xFF)
        case .arap:
            return dark ? IM_COL32(0x55, 0xCF, 0x70, 0xFF) : IM_COL32(0x1F, 0x8A, 0x36, 0xFF)
        }
    }

    private func iconTexture(for kind: NetworkMapIconKind, dark: Bool) -> ImTextureID {
        let icons = SystemIconTextures.shared
        switch kind {
        case .aftertalk:
            return icons.aftertalk32(dark: dark)
        case .etherTalkPort:
            return icons.appleTalk32
        case .localTalkPort:
            return icons.appleTalk32
        case .tcpIPPort:
            return icons.appleTalk32
        case .p2pPeer:
            return icons.peers32
        case .routerGateway:
            return icons.router32
        case .arapClient:
            return icons.modem32
        case .fileServer:
            return icons.appleShare32
        case .printer:
            return icons.laserWriter32
        case .remoteControl:
            return icons.remoteControl32
        case .workstation:
            return icons.monitor32
        }
    }

    private func drawMap(
        dl: UnsafeMutablePointer<ImDrawList>,
        rect: ScreenRect,
        snapshot: NetworkMapSnapshot,
        layout: NetworkMapLayout,
        screenNodes: [(layout: NetworkMapNodeLayout, rect: ScreenRect)],
        selectedNodeID: String?,
        legendFabrics: [NetworkMapFabric],
        legendRect: ScreenRect,
        zoomButtons: ZoomButtonRects,
        isDark: Bool,
        isActiveWindow: Bool
    ) {
        let x0 = rect.minX.rounded(.down)
        let y0 = rect.minY.rounded(.down)
        let x1 = rect.maxX.rounded(.down)
        let y1 = rect.maxY.rounded(.down)

        // 1. Recessed Platinum document well background
        let bgCol = UI.platinumDocumentBgU32
        CImGui_DrawListAddRectFilled(dl, x0, y0, x1, y1, bgCol)

        // Clip all map content strictly inside the recessed border
        CImGui_DrawListPushClipRect(dl, x0 + 2, y0 + 2, x1 - 2, y1 - 2, true)

        // 2. Subtle world-aligned Platinum dot grid (MacDraw / Network Map aesthetic)
        drawSubtleGrid(dl: dl, rect: rect, isDark: isDark)

        // 3. Strictly orthogonal 90° fabric connectors + elbows + active traffic pulse dots
        for edgeLayout in layout.edges {
            drawOrthogonalEdge(
                dl: dl,
                edgeLayout: edgeLayout,
                viewport: rect,
                isDark: isDark
            )
        }

        // 4. Crisp Platinum node cards
        for entry in screenNodes {
            let node = entry.layout.node
            let isSelected = (node.id == selectedNodeID)
            let isHovered = (node.id == mapState.hoveredNodeID)
            drawNodeCard(
                dl: dl,
                node: node,
                card: entry.rect,
                isSelected: isSelected,
                isHovered: isHovered,
                isDark: isDark,
                isActiveWindow: isActiveWindow
            )
        }

        // 5. Floating bottom-left transport color legend chip (inside canvas)
        drawLegendChip(dl: dl, fabrics: legendFabrics, rect: legendRect, isDark: isDark)

        // 6. Floating bottom-right `- | Fit | +` zoom controls (inside canvas)
        drawZoomControls(dl: dl, buttons: zoomButtons, isDark: isDark)

        CImGui_DrawListPopClipRect(dl)

        // 7. Authentic Classic Mac OS 9 recessed well outer bevel frame
        let shadowCol = UI.platinumRecessedBevelShadowU32
        let hiCol = UI.platinumRecessedBevelHighlightU32
        let innerBorder = UI.platinumRecessedBorderU32

        // Outer top/left shadow + bottom/right highlight
        CImGui_DrawListAddLine(dl, x0, y0 + 0.5, x1 - 1, y0 + 0.5, shadowCol, 1.0)
        CImGui_DrawListAddLine(dl, x0 + 0.5, y0, x0 + 0.5, y1 - 1, shadowCol, 1.0)
        CImGui_DrawListAddLine(dl, x0 + 1, y1 - 0.5, x1, y1 - 0.5, hiCol, 1.0)
        CImGui_DrawListAddLine(dl, x1 - 0.5, y0 + 1, x1 - 0.5, y1, hiCol, 1.0)

        // Crisp 1px inner frame
        CImGui_DrawListAddLine(dl, x0 + 1, y0 + 1.5, x1 - 1, y0 + 1.5, innerBorder, 1.0)
        CImGui_DrawListAddLine(dl, x0 + 1, y1 - 1.5, x1 - 1, y1 - 1.5, innerBorder, 1.0)
        CImGui_DrawListAddLine(dl, x0 + 1.5, y0 + 1, x0 + 1.5, y1 - 1, innerBorder, 1.0)
        CImGui_DrawListAddLine(dl, x1 - 1.5, y0 + 1, x1 - 1.5, y1 - 1, innerBorder, 1.0)
        _ = snapshot
    }

    private func drawSubtleGrid(
        dl: UnsafeMutablePointer<ImDrawList>,
        rect: ScreenRect,
        isDark: Bool
    ) {
        let stepWorld: Float = 24.0
        let stepScreen = stepWorld * mapState.zoom
        guard stepScreen >= 10.0 else { return }

        let dotCol: ImU32 = isDark
            ? IM_COL32(0x2E, 0x2E, 0x38, 0xFF)
            : IM_COL32(0xE2, 0xE2, 0xE6, 0xFF)

        let origin = worldToScreen(NetworkMapPoint(x: 0, y: 0), viewport: rect)
        let startX = origin.x - floor((origin.x - rect.minX) / stepScreen) * stepScreen
        let startY = origin.y - floor((origin.y - rect.minY) / stepScreen) * stepScreen

        var y = startY
        while y < rect.maxY - 2 {
            let py = y.rounded(.down)
            var x = startX
            while x < rect.maxX - 2 {
                let px = x.rounded(.down)
                CImGui_DrawListAddRectFilled(dl, px, py, px + 1, py + 1, dotCol)
                x += stepScreen
            }
            y += stepScreen
        }
    }

    private func drawOrthogonalEdge(
        dl: UnsafeMutablePointer<ImDrawList>,
        edgeLayout: NetworkMapEdgeLayout,
        viewport: ScreenRect,
        isDark: Bool
    ) {
        let pts = edgeLayout.points
        guard pts.count >= 2 else { return }
        let color = fabricColor(edgeLayout.edge.fabric, dark: isDark)
        let thickness = max(1.5, min(2.4, 2.0 * mapState.zoom))
        let screenPts = pts.map { p -> ImVec2 in
            let sp = worldToScreen(p, viewport: viewport)
            return ImVec2(sp.x.rounded() + 0.5, sp.y.rounded() + 0.5)
        }

        for i in 0..<(screenPts.count - 1) {
            let a = screenPts[i]
            let b = screenPts[i + 1]
            if edgeLayout.edge.isDashed {
                drawOrthogonalDashedSegment(dl: dl, a: a, b: b, color: color, thickness: thickness)
            } else {
                CImGui_DrawListAddLine(dl, a.x, a.y, b.x, b.y, color, thickness)
            }
        }

        // Crisp 3x3px port/elbow junction nodes on interior elbows and terminal port connections
        let elbowHalf: Float = max(1.0, (thickness * 0.65).rounded())
        for i in 1..<(screenPts.count - 1) {
            let p = screenPts[i]
            CImGui_DrawListAddRectFilled(dl, p.x - elbowHalf, p.y - elbowHalf, p.x + elbowHalf, p.y + elbowHalf, color)
        }
        if let first = screenPts.first, let last = screenPts.last {
            let capHalf: Float = max(1.5, (thickness * 0.9).rounded())
            CImGui_DrawListAddRectFilled(dl, first.x - capHalf, first.y - capHalf, first.x + capHalf, first.y + capHalf, color)
            CImGui_DrawListAddRectFilled(dl, last.x - capHalf, last.y - capHalf, last.x + capHalf, last.y + capHalf, color)
        }

        // Subtle animated traffic pulse dot when packet counter recently incremented
        if let pulseT = mapState.activeEdgePulses[edgeLayout.edge.id] {
            let worldPt = edgeLayout.point(atNormalized: pulseT)
            let sp = worldToScreen(worldPt, viewport: viewport)
            let r: Float = max(2.5, (3.2 * mapState.zoom).rounded())
            let haloCol: ImU32 = isDark ? IM_COL32(0xFF, 0xFF, 0xFF, 0xE0) : IM_COL32(0xFF, 0xFF, 0xFF, 0xFF)
            CImGui_DrawListAddRectFilled(dl, sp.x - r - 1, sp.y - r - 1, sp.x + r + 1, sp.y + r + 1, color)
            CImGui_DrawListAddRectFilled(dl, sp.x - r + 1, sp.y - r + 1, sp.x + r - 1, sp.y + r - 1, haloCol)
        }
    }

    private func drawOrthogonalDashedSegment(
        dl: UnsafeMutablePointer<ImDrawList>,
        a: ImVec2,
        b: ImVec2,
        color: ImU32,
        thickness: Float
    ) {
        let dx = b.x - a.x
        let dy = b.y - a.y
        let len = (dx * dx + dy * dy).squareRoot()
        guard len > 0.5 else { return }
        let ux = dx / len
        let uy = dy / len
        let dashLen = max(4.0, (6.0 * mapState.zoom).rounded())
        let gapLen = max(3.0, (4.0 * mapState.zoom).rounded())
        var dist: Float = 0
        while dist < len {
            let endDist = min(len, dist + dashLen)
            CImGui_DrawListAddLine(
                dl,
                a.x + ux * dist,
                a.y + uy * dist,
                a.x + ux * endDist,
                a.y + uy * endDist,
                color,
                thickness
            )
            dist += dashLen + gapLen
        }
    }

    private func drawNodeCard(
        dl: UnsafeMutablePointer<ImDrawList>,
        node: NetworkMapNode,
        card: ScreenRect,
        isSelected: Bool,
        isHovered: Bool,
        isDark: Bool,
        isActiveWindow: Bool
    ) {
        let x0 = card.minX
        let y0 = card.minY
        let x1 = card.maxX
        let y1 = card.maxY
        let w = card.width
        let h = card.height

        let isHub = (node.kind == .hub)
        let isGateway = (node.kind == .localPort || node.kind == .p2pPeer || node.kind == .routerGateway)

        // Authentic Platinum drop shadow (crisp 1px offset)
        let shadowOffset: Float = isHub ? 2.0 : 1.0
        let dropCol: ImU32 = isDark ? IM_COL32(0x00, 0x00, 0x00, 0x70) : IM_COL32(0x00, 0x00, 0x00, 0x26)
        CImGui_DrawListAddRectFilled(dl, x0 + shadowOffset, y0 + shadowOffset, x1 + shadowOffset, y1 + shadowOffset, dropCol)

        // Authentic Mac OS 9 Platinum card surface & 3D bevels
        let fillCol: ImU32
        if isHub {
            fillCol = isDark ? IM_COL32(0x32, 0x32, 0x3C, 0xFF) : IM_COL32(0xE2, 0xE2, 0xE2, 0xFF)
        } else if isGateway {
            fillCol = isDark ? IM_COL32(0x2B, 0x2B, 0x33, 0xFF) : IM_COL32(0xEB, 0xEB, 0xEB, 0xFF)
        } else {
            fillCol = isDark ? IM_COL32(0x23, 0x23, 0x2A, 0xFF) : IM_COL32(0xF8, 0xF8, 0xF8, 0xFF)
        }

        let topLeftBevel: ImU32 = isDark ? IM_COL32(0x48, 0x48, 0x54, 0xFF) : IM_COL32(0xFF, 0xFF, 0xFF, 0xFF)
        let botRightBevel: ImU32 = isDark ? IM_COL32(0x16, 0x16, 0x1C, 0xFF) : IM_COL32(0xAA, 0xAA, 0xAA, 0xFF)
        let frameCol: ImU32 = isDark ? IM_COL32(0x0B, 0x0B, 0x0E, 0xFF) : IM_COL32(0x00, 0x00, 0x00, 0xFF)

        CImGui_DrawListAddRectFilled(dl, x0, y0, x1, y1, fillCol)

        // 1px Platinum top/left highlight & bottom/right shadow bevel
        CImGui_DrawListAddLine(dl, x0 + 1, y0 + 1.5, x1 - 1, y0 + 1.5, topLeftBevel, 1.0)
        CImGui_DrawListAddLine(dl, x0 + 1.5, y0 + 1, x0 + 1.5, y1 - 1, topLeftBevel, 1.0)
        CImGui_DrawListAddLine(dl, x0 + 1, y1 - 1.5, x1 - 1, y1 - 1.5, botRightBevel, 1.0)
        CImGui_DrawListAddLine(dl, x1 - 1.5, y0 + 1, x1 - 1.5, y1 - 1, botRightBevel, 1.0)

        // Crisp 1px outer border
        CImGui_DrawListAddLine(dl, x0, y0 + 0.5, x1, y0 + 0.5, frameCol, 1.0)
        CImGui_DrawListAddLine(dl, x0, y1 - 0.5, x1, y1 - 0.5, frameCol, 1.0)
        CImGui_DrawListAddLine(dl, x0 + 0.5, y0, x0 + 0.5, y1, frameCol, 1.0)
        CImGui_DrawListAddLine(dl, x1 - 0.5, y0, x1 - 0.5, y1, frameCol, 1.0)

        // Selection / hover Appearance Manager ring (strictly authentic Platinum accent usage!)
        if isSelected {
            let accent = isActiveWindow ? UI.platinumHighlightU32() : (isDark ? IM_COL32(0x70, 0x70, 0x80, 0xFF) : IM_COL32(0x88, 0x88, 0x88, 0xFF))
            CImGui_DrawListAddLine(dl, x0 - 1, y0 - 1, x1 + 1, y0 - 1, accent, 2.0)
            CImGui_DrawListAddLine(dl, x0 - 1, y1 + 1, x1 + 1, y1 + 1, accent, 2.0)
            CImGui_DrawListAddLine(dl, x0 - 1, y0 - 1, x0 - 1, y1 + 1, accent, 2.0)
            CImGui_DrawListAddLine(dl, x1 + 1, y0 - 1, x1 + 1, y1 + 1, accent, 2.0)
        } else if isHovered {
            let hoverCol = UI.platinumHighlightU32(alpha: 150)
            CImGui_DrawListAddLine(dl, x0 - 0.5, y0 - 0.5, x1 + 0.5, y0 - 0.5, hoverCol, 1.0)
            CImGui_DrawListAddLine(dl, x0 - 0.5, y1 + 0.5, x1 + 0.5, y1 + 0.5, hoverCol, 1.0)
            CImGui_DrawListAddLine(dl, x0 - 0.5, y0 - 0.5, x0 - 0.5, y1 + 0.5, hoverCol, 1.0)
            CImGui_DrawListAddLine(dl, x1 + 0.5, y0 - 0.5, x1 + 0.5, y1 + 0.5, hoverCol, 1.0)
        }

        // Clip interior text/icon to the card bounds
        CImGui_DrawListPushClipRect(dl, x0 + 3, y0 + 3, x1 - 3, y1 - 3, true)

        // Left pixel-art icon (nearest-neighbor crisp scaling)
        let padX = max(5.0, (8.0 * mapState.zoom).rounded())
        let iconDim = max(16.0, min(32.0, ((isHub ? 32.0 : 28.0) * mapState.zoom).rounded()))
        let iconX = (x0 + padX).rounded()
        let iconY = (y0 + (h - iconDim) * 0.5).rounded()
        let tex = iconTexture(for: node.icon, dark: isDark)
        if tex != ImTextureID_Invalid {
            CImGui_DrawListAddImage(dl, tex, iconX, iconY, iconX + iconDim, iconY + iconDim, IM_COL32(0xFF, 0xFF, 0xFF, 0xFF))
        }

        // Text column to the right of the icon
        let textX = iconX + iconDim + max(5.0, (7.0 * mapState.zoom).rounded())
        let textAvailW = max(20.0, (x1 - padX) - textX)

        let titleFont = isHub ? (AppFonts.charcoalToolbar ?? AppFonts.charcoal) : (AppFonts.charcoalSmall ?? AppFonts.charcoal)
        let baseTitleFontSize: Float = isHub ? 14.0 : 13.0
        let titleFontSize = max(9.5, min(15.0, baseTitleFontSize * mapState.zoom))
        let subFont = AppFonts.geneva ?? AppFonts.charcoalSmall
        let subFontSize = max(8.5, min(12.5, 11.5 * mapState.zoom))

        let titleCol: ImU32 = isDark ? IM_COL32(0xF2, 0xF2, 0xF8, 0xFF) : IM_COL32(0x00, 0x00, 0x00, 0xFF)
        let subCol: ImU32 = isDark ? IM_COL32(0xB4, 0xB4, 0xC2, 0xFF) : IM_COL32(0x3C, 0x3C, 0x44, 0xFF)

        let hasMacIPPill = (node.macIPAddress != nil && !node.macIPAddress!.isEmpty)
        let pillH = hasMacIPPill ? max(12.0, (15.0 * mapState.zoom).rounded()) : 0
        let lineGap = max(1.5, (2.5 * mapState.zoom).rounded())
        let totalTextH = titleFontSize + lineGap + subFontSize + (hasMacIPPill ? (lineGap + pillH) : 0)
        let textStartY = (y0 + (h - totalTextH) * 0.5).rounded()

        // Truncate title & subtitle cleanly to fit `textAvailW`
        let scaleRatioTitle = titleFontSize / max(1.0, (isHub ? 15.0 : 13.0))
        let scaleRatioSub = subFontSize / 12.0
        let clippedTitle = truncateText(node.title, maxWidth: textAvailW / max(0.2, scaleRatioTitle), font: titleFont)
        let clippedSub = truncateText(node.subtitle, maxWidth: textAvailW / max(0.2, scaleRatioSub), font: subFont)

        clippedTitle.withCString { cstr in
            CImGui_DrawListAddText(dl, titleFont, titleFontSize, textX, textStartY, titleCol, cstr)
        }
        let subY = textStartY + titleFontSize + lineGap
        clippedSub.withCString { cstr in
            CImGui_DrawListAddText(dl, subFont, subFontSize, textX, subY, subCol, cstr)
        }

        // Crisp teal MacIP IPv4 lease pill right on matching LocalTalk / AppleTalk device cards
        if let ip = node.macIPAddress, !ip.isEmpty {
            let pillY = (subY + subFontSize + lineGap + 1).rounded()
            let pillLabel = "MacIP \(ip)"
            let pillFontSize = max(8.0, min(11.0, 10.5 * mapState.zoom))
            let rawTextW = UI.calcTextSize(pillLabel, font: subFont).x * (pillFontSize / 12.0)
            let pillPadX = max(3.0, (5.0 * mapState.zoom).rounded())
            let pillW = min(textAvailW, (rawTextW + pillPadX * 2).rounded(.up))
            let pillFill: ImU32 = isDark ? IM_COL32(0x16, 0x5A, 0x62, 0xFF) : IM_COL32(0x0C, 0x8B, 0x96, 0xFF)
            let pillBorder: ImU32 = isDark ? IM_COL32(0x46, 0xCC, 0xD6, 0xFF) : IM_COL32(0x06, 0x5A, 0x62, 0xFF)
            let pillTextCol: ImU32 = IM_COL32(0xFF, 0xFF, 0xFF, 0xFF)

            CImGui_DrawListAddRectFilled(dl, textX, pillY, textX + pillW, pillY + pillH, pillFill)
            CImGui_DrawListAddLine(dl, textX, pillY + 0.5, textX + pillW, pillY + 0.5, pillBorder, 1.0)
            CImGui_DrawListAddLine(dl, textX, pillY + pillH - 0.5, textX + pillW, pillY + pillH - 0.5, pillBorder, 1.0)
            CImGui_DrawListAddLine(dl, textX + 0.5, pillY, textX + 0.5, pillY + pillH, pillBorder, 1.0)
            CImGui_DrawListAddLine(dl, textX + pillW - 0.5, pillY, textX + pillW - 0.5, pillY + pillH, pillBorder, 1.0)

            let pillTextY = (pillY + (pillH - pillFontSize) * 0.5 - 0.5).rounded()
            pillLabel.withCString { cstr in
                CImGui_DrawListAddText(dl, subFont, pillFontSize, textX + pillPadX, pillTextY, pillTextCol, cstr)
            }
        }

        CImGui_DrawListPopClipRect(dl)
        _ = w
    }

    private func drawLegendChip(
        dl: UnsafeMutablePointer<ImDrawList>,
        fabrics: [NetworkMapFabric],
        rect: ScreenRect,
        isDark: Bool
    ) {
        let fillCol: ImU32 = isDark ? IM_COL32(0x28, 0x28, 0x30, 0xEB) : IM_COL32(0xE8, 0xE8, 0xE8, 0xF0)
        let hiCol: ImU32 = isDark ? IM_COL32(0x44, 0x44, 0x50, 0xFF) : IM_COL32(0xFF, 0xFF, 0xFF, 0xFF)
        let shCol: ImU32 = isDark ? IM_COL32(0x16, 0x16, 0x1C, 0xFF) : IM_COL32(0xAA, 0xAA, 0xAA, 0xFF)
        let borderCol: ImU32 = isDark ? IM_COL32(0x0D, 0x0D, 0x12, 0xFF) : IM_COL32(0x44, 0x44, 0x44, 0xFF)
        let textCol: ImU32 = isDark ? IM_COL32(0xE2, 0xE2, 0xEC, 0xFF) : IM_COL32(0x11, 0x11, 0x11, 0xFF)

        CImGui_DrawListAddRectFilled(dl, rect.minX, rect.minY, rect.maxX, rect.maxY, fillCol)
        CImGui_DrawListAddLine(dl, rect.minX + 1, rect.minY + 1.5, rect.maxX - 1, rect.minY + 1.5, hiCol, 1.0)
        CImGui_DrawListAddLine(dl, rect.minX + 1, rect.maxY - 1.5, rect.maxX - 1, rect.maxY - 1.5, shCol, 1.0)
        CImGui_DrawListAddLine(dl, rect.minX, rect.minY + 0.5, rect.maxX, rect.minY + 0.5, borderCol, 1.0)
        CImGui_DrawListAddLine(dl, rect.minX, rect.maxY - 0.5, rect.maxX, rect.maxY - 0.5, borderCol, 1.0)
        CImGui_DrawListAddLine(dl, rect.minX + 0.5, rect.minY, rect.minX + 0.5, rect.maxY, borderCol, 1.0)
        CImGui_DrawListAddLine(dl, rect.maxX - 0.5, rect.minY, rect.maxX - 0.5, rect.maxY, borderCol, 1.0)

        CImGui_DrawListPushClipRect(dl, rect.minX + 3, rect.minY + 2, rect.maxX - 3, rect.maxY - 2, true)
        let font = AppFonts.geneva ?? AppFonts.charcoalSmall
        let fontSize: Float = 12.0
        let midY = ((rect.minY + rect.maxY) * 0.5).rounded() + 0.5
        let textY = (rect.minY + (rect.height - fontSize) * 0.5).rounded()

        var cursorX = rect.minX + 7
        for fab in fabrics {
            let col = fabricColor(fab, dark: isDark)
            if fab.isDashed {
                CImGui_DrawListAddLine(dl, cursorX, midY, cursorX + 5, midY, col, 2.0)
                CImGui_DrawListAddLine(dl, cursorX + 8, midY, cursorX + 13, midY, col, 2.0)
            } else {
                CImGui_DrawListAddLine(dl, cursorX, midY, cursorX + 13, midY, col, 2.0)
            }
            cursorX += 19
            fab.legendLabel.withCString { cstr in
                CImGui_DrawListAddText(dl, font, fontSize, cursorX, textY, textCol, cstr)
            }
            cursorX += UI.calcTextSize(fab.legendLabel, font: font).x.rounded(.up) + 10
        }
        CImGui_DrawListPopClipRect(dl)
    }

    private func drawZoomControls(
        dl: UnsafeMutablePointer<ImDrawList>,
        buttons: ZoomButtonRects,
        isDark: Bool
    ) {
        let mouse = UI.mousePos
        let items: [(ScreenRect, String, Bool)] = [
            (buttons.zoomOut, "-", true),
            (buttons.fit, "Fit", false),
            (buttons.zoomIn, "+", false),
        ]
        let font = AppFonts.geneva ?? AppFonts.charcoalSmall
        let fontSize: Float = 12.0
        let borderCol: ImU32 = isDark ? IM_COL32(0x0D, 0x0D, 0x12, 0xFF) : IM_COL32(0x44, 0x44, 0x44, 0xFF)
        let textCol: ImU32 = isDark ? IM_COL32(0xEC, 0xEC, 0xF4, 0xFF) : IM_COL32(0x00, 0x00, 0x00, 0xFF)

        for (r, label, isFirst) in items {
            let hovered = r.contains(mouse)
            let fillCol: ImU32
            if hovered {
                fillCol = isDark ? IM_COL32(0x3D, 0x3D, 0x48, 0xF5) : IM_COL32(0xD8, 0xD8, 0xDE, 0xF5)
            } else {
                fillCol = isDark ? IM_COL32(0x2C, 0x2C, 0x35, 0xEB) : IM_COL32(0xE8, 0xE8, 0xE8, 0xF0)
            }
            let hiCol: ImU32 = isDark ? IM_COL32(0x4A, 0x4A, 0x56, 0xFF) : IM_COL32(0xFF, 0xFF, 0xFF, 0xFF)
            let shCol: ImU32 = isDark ? IM_COL32(0x18, 0x18, 0x20, 0xFF) : IM_COL32(0xAA, 0xAA, 0xAA, 0xFF)

            CImGui_DrawListAddRectFilled(dl, r.minX, r.minY, r.maxX, r.maxY, fillCol)
            CImGui_DrawListAddLine(dl, r.minX + 1, r.minY + 1.5, r.maxX - 1, r.minY + 1.5, hiCol, 1.0)
            CImGui_DrawListAddLine(dl, r.minX + 1, r.maxY - 1.5, r.maxX - 1, r.maxY - 1.5, shCol, 1.0)
            CImGui_DrawListAddLine(dl, r.minX, r.minY + 0.5, r.maxX, r.minY + 0.5, borderCol, 1.0)
            CImGui_DrawListAddLine(dl, r.minX, r.maxY - 0.5, r.maxX, r.maxY - 0.5, borderCol, 1.0)
            if isFirst {
                CImGui_DrawListAddLine(dl, r.minX + 0.5, r.minY, r.minX + 0.5, r.maxY, borderCol, 1.0)
            }
            CImGui_DrawListAddLine(dl, r.maxX - 0.5, r.minY, r.maxX - 0.5, r.maxY, borderCol, 1.0)

            let ts = UI.calcTextSize(label, font: font)
            let tx = (r.minX + (r.width - ts.x) * 0.5).rounded()
            let ty = (r.minY + (r.height - ts.y) * 0.5).rounded()
            label.withCString { cstr in
                CImGui_DrawListAddText(dl, font, fontSize, tx, ty, textCol, cstr)
            }
        }
    }

    private func truncateText(_ text: String, maxWidth: Float, font: UnsafeMutablePointer<ImFont>?) -> String {
        guard !text.isEmpty, maxWidth > 12 else { return "" }
        if UI.calcTextSize(text, font: font).x <= maxWidth {
            return text
        }
        let ellipsis = "..."
        let ellipsisW = UI.calcTextSize(ellipsis, font: font).x
        guard maxWidth > ellipsisW else { return ellipsis }
        var chars = Array(text)
        while chars.count > 1 {
            chars.removeLast()
            let candidate = String(chars)
            if UI.calcTextSize(candidate, font: font).x + ellipsisW <= maxWidth {
                return candidate + ellipsis
            }
        }
        return String(chars) + ellipsis
    }

    // MARK: - Single Bottom Inspector & Action Footer

    @UIBuilder private func renderFooter(
        snapshot: NetworkMapSnapshot,
        selectedNode: NetworkMapNode?
    ) -> Void {
        let trailingButtons = buildTrailingActions(for: selectedNode)

        // Exact same bottom-left `Map | Chooser` position as ChooserBodyView!
        MainWindowViewModeToggle(state: state)
        SameLine(spacing: 10)

        let originX = UI.cursorPos.x
        let remainingW = UI.contentRegionAvail.x
        let trailingWidths = trailingButtons.map { btn -> Float in
            let tw = UI.calcTextSize(btn.title).x.rounded(.up)
            return max(btn.minWidth, tw + 24)
        }
        let btnSpacing: Float = 8
        let trailingTotalW = trailingWidths.reduce(0, +) + Float(max(0, trailingButtons.count - 1)) * btnSpacing
        let hasDefault = trailingButtons.last?.isDefault == true && trailingButtons.last?.isEnabled == true
        let rightInset: Float = hasDefault ? 3 : 0
        let trailingStartX = max(
            originX,
            (originX + remainingW - rightInset - trailingTotalW).rounded(.down)
        )
        let infoAvailW = max(0, trailingStartX - originX - 12)

        // Concise inspector summary in the middle gap (between `Map | Chooser` and action buttons)
        if infoAvailW >= 60 {
            let summaryText = buildInspectorLine(snapshot: snapshot, selectedNode: selectedNode)
            let infoFont = AppFonts.genevaList ?? AppFonts.geneva
            let clipped = truncateText(summaryText, maxWidth: infoAvailW, font: infoFont)
            WithFont(infoFont) {
                Text(clipped).alignTextToFramePadding()
            }
        }

        // Right-aligned contextual action buttons
        var xCursor = trailingStartX
        ForEachIndex(trailingButtons.indices) { i in
            let btn = trailingButtons[i]
            let w = trailingWidths[i]
            SameLine(offsetFromStartX: xCursor)
            BeginDisabled(!btn.isEnabled) {
                Button(btn.title, size: ImVec2(w, 0), action: btn.action)
                    .isDefault(btn.isDefault && btn.isEnabled)
            }
            xCursor += w + btnSpacing
        }
    }

    private func buildInspectorLine(snapshot: NetworkMapSnapshot, selectedNode: NetworkMapNode?) -> String {
        guard let node = selectedNode else {
            let devText = PlatinumForm.plural(snapshot.deviceCount, "device")
            if snapshot.zoneCount > 0 {
                let zoneText = PlatinumForm.plural(snapshot.zoneCount, "zone")
                return "\(devText) · \(zoneText)"
            }
            if state.isDiscovering && snapshot.deviceCount == 0 {
                return "Scanning network..."
            }
            return devText
        }

        var parts: [String] = [node.title]
        if let addr = node.appleTalkAddress, !addr.isEmpty {
            parts.append(addr)
        } else if let host = node.tcpHost, !host.isEmpty {
            parts.append(host)
        }
        if !node.zone.isEmpty && node.zone != "*" {
            parts.append(node.zone)
        }
        if let ip = node.macIPAddress, !ip.isEmpty {
            parts.append("MacIP \(ip)")
        } else if let hop = node.hopCount {
            parts.append(hop == 1 ? "1 hop" : "\(hop) hops")
        } else if let ms = node.latencyMs {
            parts.append("\(ms) ms")
        } else if !node.services.isEmpty {
            let primary = node.services.filter { $0 != .workstation && $0 != .other }
            let list = (primary.isEmpty ? node.services : primary).map(\.shortLabel).joined(separator: ", ")
            if !list.isEmpty { parts.append(list) }
        } else if let stateLbl = node.connectionStateLabel, !stateLbl.isEmpty {
            parts.append(stateLbl)
        }
        return parts.joined(separator: " · ")
    }

    private func buildTrailingActions(for selectedNode: NetworkMapNode?) -> [DialogButton] {
        guard let node = selectedNode else {
            return [
                DialogButton("Refresh", minWidth: 74, enabled: !state.isDiscovering) { [self] in
                    state.refreshNetworkMapDiscovery()
                },
                DialogButton("Server Address...", minWidth: 122) { [self] in
                    state.openServerAddressModal()
                },
            ]
        }

        switch node.kind {
        case .hub:
            return [
                DialogButton("AppleTalk Tools", minWidth: 112) { [self] in
                    state.openAppleTalkToolsWindow()
                },
                DialogButton("File Sharing", minWidth: 96, isDefault: true) { [self] in
                    state.openAppleShareActivityWindow()
                },
            ]

        case .localPort:
            return [
                DialogButton("Settings...", minWidth: 84) { [self] in
                    state.openAppleTalkSettingsWindow()
                },
                DialogButton("AppleTalk Tools", minWidth: 114, isDefault: true) { [self] in
                    state.openAppleTalkToolsWindow()
                },
            ]

        case .p2pPeer:
            return [
                DialogButton("Peers Activity", minWidth: 108, isDefault: true) { [self] in
                    state.openP2PActivityWindow()
                },
            ]

        case .routerGateway:
            return [
                DialogButton("Router Activity", minWidth: 112, isDefault: true) { [self] in
                    state.openRouterActivityWindow()
                },
            ]

        case .arapClient:
            return [
                DialogButton("Dial-In Activity", minWidth: 112, isDefault: true) { [self] in
                    state.openARAPActivityWindow()
                },
            ]

        case .localDevice, .remoteDevice:
            var buttons: [DialogButton] = []
            if node.supportsAFP {
                if node.supportsPing {
                    buttons.append(DialogButton("Ping", minWidth: 58) { [self] in
                        state.pingNetworkMapNode(node)
                    })
                }
                if node.supportsRemoteControl {
                    buttons.append(DialogButton("Remote Control", minWidth: 108) { [self] in
                        state.openRemoteControlForNetworkMapNode(node)
                    })
                } else {
                    buttons.append(DialogButton("Server Address...", minWidth: 118) { [self] in
                        state.openServerAddressModal()
                    })
                }
                buttons.append(DialogButton("Browse Files", minWidth: 98, isDefault: true) { [self] in
                    state.connectNetworkMapNodeAFP(node)
                })
                return buttons
            }

            if node.supportsPrinting {
                if node.supportsPing {
                    buttons.append(DialogButton("Ping", minWidth: 58) { [self] in
                        state.pingNetworkMapNode(node)
                    })
                }
                buttons.append(DialogButton("Print...", minWidth: 78, isDefault: true) { [self] in
                    state.printToNetworkMapNode(node)
                })
                return buttons
            }

            if node.supportsRemoteControl {
                if node.supportsPing {
                    buttons.append(DialogButton("Ping", minWidth: 58) { [self] in
                        state.pingNetworkMapNode(node)
                    })
                }
                buttons.append(DialogButton("Remote Control", minWidth: 114, isDefault: true) { [self] in
                    state.openRemoteControlForNetworkMapNode(node)
                })
                return buttons
            }

            if node.supportsPing {
                return [
                    DialogButton("Ping", minWidth: 76, isDefault: true) { [self] in
                        state.pingNetworkMapNode(node)
                    },
                ]
            }

            if node.p2pPeerID != nil {
                return [
                    DialogButton("Peers Activity", minWidth: 108, isDefault: true) { [self] in
                        state.openP2PActivityWindow()
                    },
                ]
            }

            if node.routerPortID != nil {
                return [
                    DialogButton("Router Activity", minWidth: 112, isDefault: true) { [self] in
                        state.openRouterActivityWindow()
                    },
                ]
            }

            return [
                DialogButton("AppleTalk Tools", minWidth: 112, isDefault: true) { [self] in
                    state.openAppleTalkToolsWindow()
                },
            ]
        }
    }
}
