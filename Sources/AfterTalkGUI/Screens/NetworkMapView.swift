// NetworkMapView.swift
// AfterTalkGUI
//
// Live, interactive 3-Level Orthogonal Tree Network Map v2 rendered declaratively
// inside `MainWindowScreen` via SwiftImGui `Canvas`, `TapArea`, and `Popup`:
// - Two persisted orientations (`Top-Down` default + `Left-to-Right`) toggled via a
//   compact Platinum bevel control right beside `- | Fit | +` inside the canvas
// - Classic Mac 2x2 Dither canvas background (tiled 128x128 RGBA texture, crisp @1x & @2x)
// - Pixel-crisp 90° orthogonal wires (zero 1px corner notches, symmetric per-segment dashes,
//   dotted stub for Relayed P2P peers, crisp 5x5 tap dots on every fabric device tap)
// - Ultra-clean Platinum cards (zero subtext, zero thick left stripe, zero hover flash,
//   frameless 14x14/16x16 service icons with instant Platinum tooltips, OS-era Mac icons)
// - Accent-derived Platinum selection + keyboard-only `focus-visible` ring + full spatial
//   arrow/Tab/Enter/Cmd+I/Shift+F10/Esc/+/-/0 keyboard accessibility
// - Live 6x6 pixel square packet pulses & 5x5 transceiver LEDs (0% idle CPU when quiet)
// - #349 capability-aware right-click context menu + double-click / Cmd+I Platinum Get Info modal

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

// MARK: - Live Interactive Network Map v2 Screen Body

@MainActor
struct NetworkMapView: Screen {
    static let contextMenuPopupID = "##network_map_node_ctx"

    let state: AppState

    private var mapState: NetworkMapViewState { state.networkMapState }

    private let nonScrollingChildFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue
    )

    @UIBuilder var body: Void {
        let snapshot = state.buildNetworkMapSnapshot()
        let layout = NetworkMapLayoutEngine.layout(
            snapshot: snapshot,
            orientation: mapState.orientation
        )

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
        handleKeyboardNavigation(snapshot: snapshot, layout: layout, selectedNode: selectedNode)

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

        // #349 Capability-aware Platinum right-click & Shift+F10 context menu popup
        renderNodeContextMenu(snapshot: snapshot, layout: layout)

        Spacing()
        Separator()
        Spacing()

        renderFooter(snapshot: snapshot, layout: layout, selectedNode: selectedNode)
    }

    // MARK: - Keyboard Accessibility (Spatial Arrows, Tab, Enter, Cmd+I, Shift+F10, Esc, +/-/0)

    @UIBuilder private func handleKeyboardNavigation(
        snapshot: NetworkMapSnapshot,
        layout: NetworkMapLayout,
        selectedNode: NetworkMapNode?
    ) -> Void {
        KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue), suppressWhenControlFocused: true) { [self] in
            if mapState.selectedNodeID != nil {
                mapState.selectedNodeID = nil
                mapState.isKeyboardFocusVisible = false
            }
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_Enter.rawValue), suppressWhenControlFocused: true) { [self] in
            if let node = selectedNode {
                mapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
                state.triggerPrimaryActionForNetworkMapNode(node)
            }
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_KeypadEnter.rawValue), suppressWhenControlFocused: true) { [self] in
            if let node = selectedNode {
                mapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
                state.triggerPrimaryActionForNetworkMapNode(node)
            }
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_I.rawValue), modifiers: .command) { [self] in
            if let node = selectedNode {
                state.openNetworkMapInspector(for: node)
            }
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_R.rawValue), modifiers: .command) { [self] in
            state.refreshNetworkMapDiscovery()
        }

        // Context menu via Shift+F10 or Menu key
        KeyboardShortcut(ImGuiKey(ImGuiKey_F10.rawValue), modifiers: .shift, suppressWhenControlFocused: true) { [self] in
            if let node = selectedNode ?? snapshot.nodes.first {
                mapState.selectedNodeID = node.id
                mapState.isKeyboardFocusVisible = true
                mapState.contextMenuNodeID = node.id
                mapState.pendingOpenContextMenu = true
            }
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_Menu.rawValue), suppressWhenControlFocused: true) { [self] in
            if let node = selectedNode ?? snapshot.nodes.first {
                mapState.selectedNodeID = node.id
                mapState.isKeyboardFocusVisible = true
                mapState.contextMenuNodeID = node.id
                mapState.pendingOpenContextMenu = true
            }
        }

        // Spatial arrow navigation (orientation-aware!)
        KeyboardShortcut(ImGuiKey(ImGuiKey_UpArrow.rawValue), suppressWhenControlFocused: true) { [self] in
            navigateSpatially(direction: .up, layout: layout)
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_DownArrow.rawValue), suppressWhenControlFocused: true) { [self] in
            navigateSpatially(direction: .down, layout: layout)
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_LeftArrow.rawValue), suppressWhenControlFocused: true) { [self] in
            navigateSpatially(direction: .left, layout: layout)
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_RightArrow.rawValue), suppressWhenControlFocused: true) { [self] in
            navigateSpatially(direction: .right, layout: layout)
        }

        // Reading-order Tab / Shift+Tab cycling
        KeyboardShortcut(ImGuiKey(ImGuiKey_Tab.rawValue), suppressWhenControlFocused: true) { [self] in
            cycleSelection(forward: true, layout: layout)
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_Tab.rawValue), modifiers: .shift, suppressWhenControlFocused: true) { [self] in
            cycleSelection(forward: false, layout: layout)
        }

        // Zoom shortcuts (+, -, 0)
        KeyboardShortcut(ImGuiKey(ImGuiKey_Equal.rawValue), suppressWhenControlFocused: true) { [self] in
            mapState.zoom = min(2.2, mapState.zoom * 1.18)
            mapState.hasManualCamera = true
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_KeypadAdd.rawValue), suppressWhenControlFocused: true) { [self] in
            mapState.zoom = min(2.2, mapState.zoom * 1.18)
            mapState.hasManualCamera = true
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_Minus.rawValue), suppressWhenControlFocused: true) { [self] in
            mapState.zoom = max(0.32, mapState.zoom / 1.18)
            mapState.hasManualCamera = true
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_KeypadSubtract.rawValue), suppressWhenControlFocused: true) { [self] in
            mapState.zoom = max(0.32, mapState.zoom / 1.18)
            mapState.hasManualCamera = true
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_0.rawValue), suppressWhenControlFocused: true) { [self] in
            mapState.requestFit()
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_Keypad0.rawValue), suppressWhenControlFocused: true) { [self] in
            mapState.requestFit()
        }
    }

    private enum NavDirection { case up, down, left, right }

    private func cycleSelection(forward: Bool, layout: NetworkMapLayout) {
        let ordered = layout.nodes
        guard !ordered.isEmpty else { return }
        mapState.isKeyboardFocusVisible = true
        guard let curID = mapState.selectedNodeID,
              let idx = ordered.firstIndex(where: { $0.id == curID }) else {
            mapState.selectedNodeID = forward ? ordered.first?.id : ordered.last?.id
            return
        }
        let nextIdx = forward
            ? (idx + 1) % ordered.count
            : (idx - 1 + ordered.count) % ordered.count
        mapState.selectedNodeID = ordered[nextIdx].id
    }

    private func navigateSpatially(direction: NavDirection, layout: NetworkMapLayout) {
        guard !layout.nodes.isEmpty else { return }
        mapState.isKeyboardFocusVisible = true
        guard let curID = mapState.selectedNodeID,
              let current = layout.nodes.first(where: { $0.id == curID }) else {
            mapState.selectedNodeID = layout.nodes.first?.id
            return
        }

        // First try logical tree parent/child hops matching the active orientation
        let isTopDown = (layout.orientation == .topDown)
        let children = layout.nodes.filter { $0.node.parentID == current.id }
        let parent = current.node.parentID.flatMap { pid in layout.nodes.first(where: { $0.id == pid }) }

        if isTopDown {
            if direction == .down, let firstChild = children.first {
                mapState.selectedNodeID = firstChild.id
                return
            }
            if direction == .up, current.node.kind.isGateway, let parent {
                mapState.selectedNodeID = parent.id
                return
            }
        } else {
            if direction == .right, let firstChild = children.first {
                mapState.selectedNodeID = firstChild.id
                return
            }
            if direction == .left, let parent {
                mapState.selectedNodeID = parent.id
                return
            }
        }

        // Nearest directional neighbor in world coordinates (cone-weighted Euclidean metric)
        let cx = current.rect.midX
        let cy = current.rect.midY
        var bestID: String?
        var bestScore = Double.infinity

        for cand in layout.nodes where cand.id != current.id {
            let dx = cand.rect.midX - cx
            let dy = cand.rect.midY - cy
            let primary: Double
            let orthogonal: Double
            switch direction {
            case .up:    primary = -dy; orthogonal = abs(dx)
            case .down:  primary = dy;  orthogonal = abs(dx)
            case .left:  primary = -dx; orthogonal = abs(dy)
            case .right: primary = dx;  orthogonal = abs(dy)
            }
            guard primary > 8.0 else { continue }
            let score = primary + orthogonal * 2.4
            if score < bestScore {
                bestScore = score
                bestID = cand.id
            }
        }

        if let bestID {
            mapState.selectedNodeID = bestID
        }
    }

    // MARK: - Interactive Canvas Rendering & Hit-Testing

    @UIBuilder private func renderMapCanvas(
        snapshot: NetworkMapSnapshot,
        layout: NetworkMapLayout,
        selectedNodeID: String?,
        width: Float,
        height: Float
    ) -> Void {
        let topoKey = snapshot.nodes.map(\.id).joined(separator: "|")
        let viewportSize = ImVec2(width, height)
        let resizedSignificantly = abs(viewportSize.x - mapState.lastViewportSize.x) > 8
            || abs(viewportSize.y - mapState.lastViewportSize.y) > 8
        let orientationChanged = mapState.lastOrientation != layout.orientation

        if !mapState.hasFittedOnce
            || orientationChanged
            || (!mapState.hasManualCamera && (topoKey != mapState.lastTopologyKey || resizedSignificantly)) {
            mapState.fit(bounds: layout.bounds, in: viewportSize)
            mapState.lastTopologyKey = topoKey
            mapState.lastOrientation = layout.orientation
        }

        // Lightweight zero-idle-CPU packet pulse & LED update
        mapState.updateTrafficPulses(
            snapshot: snapshot,
            layout: layout,
            deltaTime: UI.io.pointee.DeltaTime
        )

        let isDark = UI.isDarkMode
        let isActiveWindow = UI.isWindowActive
        let origin = UI.cursorScreenPos
        let viewportRect = ScreenRect(
            minX: origin.x,
            minY: origin.y,
            maxX: origin.x + viewportSize.x,
            maxY: origin.y + viewportSize.y
        )

        // Compute bottom-right orientation toggle + crisp pixel-icon zoom controls inside canvas
        let zoomButtons = zoomButtonRects(in: viewportRect)
        let orientButtons = orientationButtonRects(leftOf: zoomButtons)

        // Precompute exact screen rects for every node card + every mini service icon inside it
        let screenNodes: [RenderedNodeInfo] = layout.nodes.map { item in
            let cardRect = worldToScreen(item.rect, viewport: viewportRect)
            let svcRects = computeServiceIconRects(for: item.node, in: cardRect)
            return RenderedNodeInfo(layout: item, rect: cardRect, serviceIconRects: svcRects)
        }

        // Anchor keyboard (Shift+F10 / Menu) & programmatic context menus cleanly beside the target node card
        if mapState.pendingOpenContextMenu,
           mapState.contextMenuAnchor == nil,
           let targetID = mapState.contextMenuNodeID,
           let entry = screenNodes.first(where: { $0.layout.id == targetID }) {
            let preferRightX = entry.rect.maxX + 6
            let anchorX = (preferRightX + 210 <= viewportRect.maxX) ? preferRightX : (entry.rect.minX + 16)
            let anchorY = (preferRightX + 210 <= viewportRect.maxX) ? entry.rect.minY : (entry.rect.maxY + 2)
            mapState.contextMenuAnchor = ImVec2(anchorX.rounded(), anchorY.rounded())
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
                        orientButtons: orientButtons,
                        zoomButtons: zoomButtons,
                        isDark: isDark,
                        isActiveWindow: isActiveWindow
                    )
                }
            }
            .onHover { [self] hovered in
                handleViewportHoverAndWheel(
                    hovered: hovered,
                    viewportRect: viewportRect
                )
            }
            .onMouseDown { [self] in
                handleViewportMouseDown(
                    screenNodes: screenNodes,
                    orientButtons: orientButtons,
                    zoomButtons: zoomButtons
                )
            }
            .onTap { [self] in
                handleViewportTap(
                    viewportRect: viewportRect,
                    screenNodes: screenNodes,
                    orientButtons: orientButtons,
                    zoomButtons: zoomButtons,
                    bounds: layout.bounds
                )
            }
            .onDoubleTap { [self] in
                handleViewportDoubleTap(
                    viewportRect: viewportRect,
                    screenNodes: screenNodes,
                    orientButtons: orientButtons,
                    zoomButtons: zoomButtons,
                    bounds: layout.bounds
                )
            }
            .onRightClick { [self] in
                handleViewportRightClick(
                    screenNodes: screenNodes,
                    orientButtons: orientButtons,
                    zoomButtons: zoomButtons
                )
            }
        }
    }

    // MARK: - #349 Capability-Aware Right-Click Context Menu

    private func openContextMenuIfPending() {
        guard mapState.pendingOpenContextMenu else { return }
        mapState.pendingOpenContextMenu = false
        let anchor = mapState.contextMenuAnchor
        mapState.contextMenuAnchor = nil
        if let anchor {
            if NativeWindowManager.shared.isEnabled && NativeWindowManager.shared.currentRenderingWindowKey != nil {
                NativeWindowManager.shared.openPopup(id: Self.contextMenuPopupID, anchor: anchor)
            } else {
                ImGui.SetNextWindowPos(anchor, Int32(ImGuiCond_Appearing.rawValue), ImVec2(0, 0))
                ImGui.OpenPopup(Self.contextMenuPopupID, 0)
            }
        } else {
            OpenPopup.now(Self.contextMenuPopupID)
        }
    }

    @UIBuilder private func renderNodeContextMenu(
        snapshot: NetworkMapSnapshot,
        layout: NetworkMapLayout
    ) -> Void {
        openContextMenuIfPending()
        Popup(Self.contextMenuPopupID) { [self] in
            if let targetID = mapState.contextMenuNodeID,
               let node = snapshot.node(withID: targetID) {
                WithFont(AppFonts.charcoalSmall ?? AppFonts.charcoal) {
                    TextDisabled(node.title)
                }
                Separator()

                switch node.kind {
                case .hub:
                    MenuItem("File Sharing Settings...") {
                        state.openAppleShareSettingsWindow()
                    }
                    MenuItem("Print Server...") {
                        state.openPrintersWindow()
                    }
                    MenuItem("Router Settings...") {
                        state.openRouterSettingsWindow()
                    }
                    MenuItem("MacIP Gateway...") {
                        state.openMacIPSettingsWindow()
                    }
                    MenuItem("P2P Peering...") {
                        state.openP2PSettingsWindow()
                    }
                    Separator()
                    MenuItem("Rescan All Networks") {
                        state.refreshNetworkMapDiscovery()
                    }
                    Separator()
                    MenuItem("Get Info", shortcut: "Cmd+I") {
                        state.openNetworkMapInspector(for: node)
                    }

                case .p2pPeer:
                    MenuItem("Rescan Remote Zones") {
                        mapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
                        state.rescanP2PPeerZonesFromNetworkMap(node)
                    }
                    MenuItem("Ping Peer") {
                        mapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
                        state.pingP2PPeerFromNetworkMap(node)
                    }
                    MenuItem("Peer Settings...") {
                        state.openSettingsForNetworkMapGateway(node)
                    }
                    Separator()
                    MenuItem("Disconnect Peer") {
                        state.disconnectP2PPeerFromNetworkMap(node)
                    }
                    Separator()
                    MenuItem("Get Info", shortcut: "Cmd+I") {
                        state.openNetworkMapInspector(for: node)
                    }

                case .localPort, .routerGateway, .arapGateway:
                    MenuItem("Rescan Network") {
                        state.refreshNetworkMapDiscovery()
                    }
                    MenuItem("Open Packet Monitor") {
                        state.showNetworkMapNodeInPacketMonitor(node)
                    }
                    MenuItem(gatewaySettingsMenuLabel(for: node)) {
                        state.openSettingsForNetworkMapGateway(node)
                    }
                    Separator()
                    MenuItem("Get Info", shortcut: "Cmd+I") {
                        state.openNetworkMapInspector(for: node)
                    }

                case .localDevice, .remoteDevice, .arapClient:
                    if node.isDedicatedPrinter {
                        MenuItem("Print Document...") {
                            mapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
                            state.printToNetworkMapNode(node)
                        }
                        if node.supportsPing {
                            MenuItem("Ping (AEP Echo)...") {
                                mapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
                                state.pingNetworkMapNode(node)
                            }
                        }
                        MenuItem("Show in Packet Monitor") {
                            state.showNetworkMapNodeInPacketMonitor(node)
                        }
                        Separator()
                        MenuItem("Get Info", shortcut: "Cmd+I") {
                            state.openNetworkMapInspector(for: node)
                        }
                    } else {
                        if node.supportsAFP {
                            MenuItem("Browse Files (AFP)") {
                                mapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
                                state.connectNetworkMapNodeAFP(node)
                            }
                        }
                        if node.supportsRemoteControl {
                            MenuItem("Remote Control") {
                                mapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
                                state.openRemoteControlForNetworkMapNode(node)
                            }
                        }
                        if node.supportsPrinting {
                            MenuItem("Print Document...") {
                                mapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
                                state.printToNetworkMapNode(node)
                            }
                        }
                        if node.supportsPing {
                            MenuItem("Ping (AEP Echo)...") {
                                mapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
                                state.pingNetworkMapNode(node)
                            }
                        }
                        MenuItem("Show in Packet Monitor") {
                            state.showNetworkMapNodeInPacketMonitor(node)
                        }
                        Separator()
                        MenuItem("Get Info", shortcut: "Cmd+I") {
                            state.openNetworkMapInspector(for: node)
                        }
                    }
                }
            }
        }
    }

    private func gatewaySettingsMenuLabel(for node: NetworkMapNode) -> String {
        switch node.kind {
        case .routerGateway: return "Router Settings..."
        case .arapGateway: return "Dial-In Settings..."
        default: return "Interface Settings..."
        }
    }

    // MARK: - Pointer Geometry & Interaction Helpers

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

    private struct RenderedNodeInfo {
        let layout: NetworkMapNodeLayout
        let rect: ScreenRect
        let serviceIconRects: [(capability: NetworkMapServiceCapability, rect: ScreenRect)]
    }

    private struct ZoomButtonRects {
        let container: ScreenRect
        let zoomOut: ScreenRect
        let fit: ScreenRect
        let zoomIn: ScreenRect
    }

    private struct OrientationButtonRects {
        let container: ScreenRect
        let topDown: ScreenRect
        let leftToRight: ScreenRect
    }

    private func zoomButtonRects(in rect: ScreenRect) -> ZoomButtonRects {
        let btnH: Float = 22
        let btnW: Float = 26
        let totalW = btnW * 3
        let x0 = (rect.maxX - 10 - totalW).rounded(.down)
        let y0 = (rect.maxY - 10 - btnH).rounded(.down)
        return ZoomButtonRects(
            container: ScreenRect(minX: x0, minY: y0, maxX: x0 + totalW, maxY: y0 + btnH),
            zoomOut: ScreenRect(minX: x0, minY: y0, maxX: x0 + btnW, maxY: y0 + btnH),
            fit: ScreenRect(minX: x0 + btnW, minY: y0, maxX: x0 + btnW * 2, maxY: y0 + btnH),
            zoomIn: ScreenRect(minX: x0 + btnW * 2, minY: y0, maxX: x0 + totalW, maxY: y0 + btnH)
        )
    }

    private func orientationButtonRects(leftOf zoom: ZoomButtonRects) -> OrientationButtonRects {
        let btnH: Float = zoom.container.height
        let segW: Float = 26
        let totalW = segW * 2
        let x0 = (zoom.container.minX - 6 - totalW).rounded(.down)
        let y0 = zoom.container.minY
        return OrientationButtonRects(
            container: ScreenRect(minX: x0, minY: y0, maxX: x0 + totalW, maxY: y0 + btnH),
            topDown: ScreenRect(minX: x0, minY: y0, maxX: x0 + segW, maxY: y0 + btnH),
            leftToRight: ScreenRect(minX: x0 + segW, minY: y0, maxX: x0 + totalW, maxY: y0 + btnH)
        )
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

    /// Computes exact screen bounding rects for the frameless 14x14/16x16 service icons inside a node card.
    private func computeServiceIconRects(
        for node: NetworkMapNode,
        in card: ScreenRect
    ) -> [(capability: NetworkMapServiceCapability, rect: ScreenRect)] {
        let svcs = node.visibleCardServices
        guard !svcs.isEmpty else { return [] }

        let z = mapState.zoom
        let isHub = (node.kind == .hub)
        let padX = max(5.0, (8.0 * z).rounded())
        let mainIconDim = max(16.0, min(32.0, ((isHub ? 30.0 : 26.0) * z).rounded()))
        let textX = (card.minX + padX + mainIconDim + max(5.0, (7.0 * z).rounded())).rounded()
        let titleFontSize = max(9.5, min(14.5, (isHub ? 13.5 : 12.5) * z))
        let svcDim = max(11.0, min(16.0, (14.0 * z).rounded()))
        let svcGap = max(3.0, (5.0 * z).rounded())
        let rowGap = max(2.0, (3.0 * z).rounded())
        let totalContentH = titleFontSize + rowGap + svcDim
        let startY = (card.minY + (card.height - totalContentH) * 0.5).rounded()
        let iconY = (startY + titleFontSize + rowGap).rounded()

        var out: [(NetworkMapServiceCapability, ScreenRect)] = []
        var cx = textX
        for cap in svcs {
            if cx + svcDim > card.maxX - 4 { break }
            out.append((cap, ScreenRect(minX: cx, minY: iconY, maxX: cx + svcDim, maxY: iconY + svcDim)))
            cx += svcDim + svcGap
        }
        return out
    }

    private func hitTestNode(
        at mouse: ImVec2,
        screenNodes: [RenderedNodeInfo]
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
        viewportRect: ScreenRect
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

        guard hovered else { return }

        // Trackpad & scroll-wheel ergonomics:
        // - Two-finger scroll (MouseWheel / MouseWheelH WITHOUT Ctrl/Cmd) PANS smoothly in X & Y!
        // - Pinch-to-zoom / Ctrl+Scroll / Cmd+Scroll ZOOMS anchored cleanly around the cursor!
        let io = UI.io.pointee
        let wheelY = io.MouseWheel
        let wheelX = io.MouseWheelH
        let isZoomGesture = io.KeyCtrl || io.KeySuper

        if isZoomGesture && abs(wheelY) > 0.001 {
            let oldZoom = mapState.zoom
            let clampedDelta = min(max(wheelY, -3.0), 3.0)
            let factor: Float = clampedDelta >= 0
                ? (1.0 + 0.12 * clampedDelta)
                : (1.0 / (1.0 - 0.12 * clampedDelta))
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
        } else if abs(wheelX) > 0.001 || abs(wheelY) > 0.001 {
            let panStep: Float = 40.0 / max(0.2, mapState.zoom)
            mapState.panX -= wheelX * panStep
            mapState.panY -= wheelY * panStep
            mapState.hasManualCamera = true
        }
    }

    private func handleViewportMouseDown(
        screenNodes: [RenderedNodeInfo],
        orientButtons: OrientationButtonRects,
        zoomButtons: ZoomButtonRects
    ) {
        let mouse = UI.mousePos
        mapState.didDragBeyondThreshold = false
        if zoomButtons.container.contains(mouse)
            || orientButtons.container.contains(mouse) {
            mapState.isDraggingPan = false
            return
        }
        if hitTestNode(at: mouse, screenNodes: screenNodes) != nil {
            mapState.isDraggingPan = false
            return
        }
        mapState.isDraggingPan = true
        mapState.dragStartMouse = mouse
        mapState.dragStartPan = ImVec2(mapState.panX, mapState.panY)
    }

    private func handleViewportTap(
        viewportRect: ScreenRect,
        screenNodes: [RenderedNodeInfo],
        orientButtons: OrientationButtonRects,
        zoomButtons: ZoomButtonRects,
        bounds: NetworkMapRect
    ) {
        let mouse = UI.mousePos
        // Pointer click always clears keyboard-only focus ring (`focus-visible`)!
        mapState.isKeyboardFocusVisible = false

        if mapState.didDragBeyondThreshold {
            mapState.didDragBeyondThreshold = false
            return
        }
        if orientButtons.topDown.contains(mouse) {
            state.setNetworkMapOrientation(.topDown)
            return
        }
        if orientButtons.leftToRight.contains(mouse) {
            state.setNetworkMapOrientation(.leftToRight)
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
        if let hit = hitTestNode(at: mouse, screenNodes: screenNodes) {
            mapState.selectedNodeID = hit.id
        } else {
            mapState.selectedNodeID = nil
        }
    }

    private func handleViewportDoubleTap(
        viewportRect: ScreenRect,
        screenNodes: [RenderedNodeInfo],
        orientButtons: OrientationButtonRects,
        zoomButtons: ZoomButtonRects,
        bounds: NetworkMapRect
    ) {
        let mouse = UI.mousePos
        mapState.isKeyboardFocusVisible = false
        if zoomButtons.container.contains(mouse)
            || orientButtons.container.contains(mouse) {
            return
        }
        if let hit = hitTestNode(at: mouse, screenNodes: screenNodes) {
            // Double-click any node opens the unified Platinum Get Info inspector modal!
            state.openNetworkMapInspector(for: hit)
        } else {
            mapState.hasManualCamera = false
            mapState.fit(bounds: bounds, in: viewportRect.size)
        }
    }

    private func handleViewportRightClick(
        screenNodes: [RenderedNodeInfo],
        orientButtons: OrientationButtonRects,
        zoomButtons: ZoomButtonRects
    ) {
        let mouse = UI.mousePos
        mapState.isKeyboardFocusVisible = false
        if zoomButtons.container.contains(mouse)
            || orientButtons.container.contains(mouse) {
            return
        }
        if let hit = hitTestNode(at: mouse, screenNodes: screenNodes) {
            mapState.selectedNodeID = hit.id
            mapState.contextMenuNodeID = hit.id
            mapState.contextMenuAnchor = mouse
            mapState.pendingOpenContextMenu = true
        }
    }

    // MARK: - ImDrawList Platinum Canvas Renderer

    private func trunkColor(dark: Bool) -> ImU32 {
        dark ? IM_COL32(0x8D, 0x93, 0xA8, 0xFF) : IM_COL32(0x44, 0x44, 0x44, 0xFF)
    }

    private func fabricColor(_ fabric: NetworkMapFabric, dark: Bool) -> ImU32 {
        switch fabric {
        case .etherTalk:
            return dark ? IM_COL32(0x66, 0x94, 0xFF, 0xFF) : IM_COL32(0x2A, 0x5B, 0xD7, 0xFF)
        case .localTalk:
            return dark ? IM_COL32(0xFF, 0x9C, 0x47, 0xFF) : IM_COL32(0xD9, 0x73, 0x16, 0xFF)
        case .tcpIP:
            return dark ? IM_COL32(0x9A, 0xA7, 0xBD, 0xFF) : IM_COL32(0x5C, 0x66, 0x78, 0xFF)
        case .p2p:
            return dark ? IM_COL32(0xB4, 0x93, 0xFF, 0xFF) : IM_COL32(0x7C, 0x4D, 0xFF, 0xFF)
        case .router:
            return dark ? IM_COL32(0xE8, 0xBE, 0x4A, 0xFF) : IM_COL32(0xB8, 0x86, 0x0B, 0xFF)
        case .arap:
            return dark ? IM_COL32(0x4F, 0xD1, 0x98, 0xFF) : IM_COL32(0x1C, 0x8C, 0x5C, 0xFF)
        }
    }

    static func iconTexture(for kind: NetworkMapIconKind, dark: Bool) -> ImTextureID {
        let icons = SystemIconTextures.shared
        switch kind {
        case .aftertalk:
            return icons.aftertalk32(dark: dark)
        case .etherTalkPort:
            return icons.devices32
        case .localTalkPort:
            return icons.appleTalk32
        case .tcpIPPort:
            return icons.macip32
        case .p2pPeer:
            return icons.peer32 != ImTextureID_Invalid ? icons.peer32 : icons.peers32
        case .routerGateway:
            return icons.router32
        case .arapClient:
            return icons.modem32
        case .macSystem6:
            return icons.macSystem6_32 != ImTextureID_Invalid ? icons.macSystem6_32 : icons.monitor32
        case .macSystem7:
            return icons.macSystem7_32 != ImTextureID_Invalid ? icons.macSystem7_32 : icons.monitor32
        case .macOS9:
            return icons.macOS9_32 != ImTextureID_Invalid ? icons.macOS9_32 : icons.monitor32
        case .fileServer:
            return icons.appleShare32
        case .printer:
            return icons.laserWriter32
        case .imageWriter:
            return icons.imageWriter32 != ImTextureID_Invalid ? icons.imageWriter32 : icons.laserWriter32
        case .remoteControl:
            return icons.remoteControl32
        case .workstation:
            return icons.macSystem7_32 != ImTextureID_Invalid ? icons.macSystem7_32 : icons.monitor32
        }
    }

    static func serviceIconTexture(
        for capability: NetworkMapServiceCapability,
        node: NetworkMapNode? = nil
    ) -> ImTextureID {
        let icons = SystemIconTextures.shared
        switch capability {
        case .afp: return icons.fileSharing16
        case .ana, .timbuktu: return icons.remoteControl16
        case .pap:
            if let node,
               node.rawServiceNames.contains(where: { NetworkMapSnapshot.isImageWriterNBPType($0) }),
               icons.imageWriter16 != ImTextureID_Invalid {
                return icons.imageWriter16
            }
            return icons.laserWriter16
        case .ppc: return icons.application16
        case .macIP: return icons.macip16
        case .time: return icons.time16
        case .router: return icons.router16
        case .p2p: return icons.peers16
        case .workstation, .other: return ImTextureID_Invalid
        }
    }

    private func drawMap(
        dl: UnsafeMutablePointer<ImDrawList>,
        rect: ScreenRect,
        snapshot: NetworkMapSnapshot,
        layout: NetworkMapLayout,
        screenNodes: [RenderedNodeInfo],
        selectedNodeID: String?,
        orientButtons: OrientationButtonRects,
        zoomButtons: ZoomButtonRects,
        isDark: Bool,
        isActiveWindow: Bool
    ) {
        let x0 = rect.minX.rounded(.down)
        let y0 = rect.minY.rounded(.down)
        let x1 = rect.maxX.rounded(.down)
        let y1 = rect.maxY.rounded(.down)

        // 1. Classic Mac 2x2 Dither canvas background (tiled 128x128 texture, zero per-pixel draw call spam)
        CImGui_DrawListPushClipRect(dl, x0 + 2, y0 + 2, x1 - 2, y1 - 2, true)
        drawClassicMacDitherBackground(dl: dl, x0: x0 + 2, y0: y0 + 2, x1: x1 - 2, y1: y1 - 2, isDark: isDark)

        // 2. Pixel-crisp 90° orthogonal wires (zero 1px corner notches, symmetric per-segment dashes/dots)
        for edgeLayout in layout.edges {
            drawOrthogonalEdge(
                dl: dl,
                edgeLayout: edgeLayout,
                viewport: rect,
                isDark: isDark
            )
        }

        // 3. Crisp 5x5 pixel square tap dots at EVERY device tap point along fabric spines (never on top trunk!)
        let dotSide = max(4.0, (5.0 * mapState.zoom).rounded())
        let dotHalf = (dotSide * 0.5).rounded(.down)
        for dot in layout.tapDots {
            let sp = worldToScreen(NetworkMapPoint(x: dot.x, y: dot.y), viewport: rect)
            let sx = sp.x.rounded()
            let sy = sp.y.rounded()
            let col = fabricColor(dot.fabric, dark: isDark)
            CImGui_DrawListAddRectFilled(
                dl,
                sx - dotHalf,
                sy - dotHalf,
                sx - dotHalf + dotSide,
                sy - dotHalf + dotSide,
                col
            )
        }

        // 4. Live hard-edged 6x6 pixel square packet pulses gliding along exact 90° wires
        for pulse in mapState.activePulses {
            let worldPt = NetworkMapLayout.interpolate(path: pulse.path, at: pulse.progress)
            let sp = worldToScreen(worldPt, viewport: rect)
            let px = sp.x.rounded()
            let py = sp.y.rounded()
            let col = fabricColor(pulse.fabric, dark: isDark)
            let white = IM_COL32(0xFF, 0xFF, 0xFF, 0xFF)
            // Hard-edged 6x6 square + crisp 1px white border (zero soft blur halo!)
            CImGui_DrawListAddRectFilled(dl, px - 4, py - 4, px + 4, py + 4, white)
            CImGui_DrawListAddRectFilled(dl, px - 3, py - 3, px + 3, py + 3, col)
        }

        // 5. Ultra-clean Platinum node cards (zero subtext, zero hover flash, frameless service icons, 5x5 LED)
        for entry in screenNodes {
            let node = entry.layout.node
            let isSelected = (node.id == selectedNodeID)
            let showKeyboardFocus = isSelected && mapState.isKeyboardFocusVisible && isActiveWindow
            drawNodeCard(
                dl: dl,
                entry: entry,
                isSelected: isSelected,
                showKeyboardFocus: showKeyboardFocus,
                ledMode: mapState.nodeLEDs[node.id]?.mode,
                isDark: isDark,
                isActiveWindow: isActiveWindow
            )
        }

        // 6. Compact Platinum orientation toggle (`Top-Down` | `Left-to-Right`) beside zoom strip
        drawOrientationControls(dl: dl, buttons: orientButtons, isDark: isDark)

        // 7. Crisp pixel-icon zoom controls (`Zoom Out` | `Fit to Window` | `Zoom In`) inside canvas
        drawZoomControls(dl: dl, buttons: zoomButtons, isDark: isDark)

        // 8. Instant Classic Mac Platinum tooltip for service icons, orientation, and zoom buttons
        drawHoverTooltipIfNeeded(
            dl: dl,
            canvasRect: rect,
            snapshot: snapshot,
            screenNodes: screenNodes,
            orientButtons: orientButtons,
            zoomButtons: zoomButtons,
            isDark: isDark
        )

        CImGui_DrawListPopClipRect(dl)

        // 10. Authentic Classic Mac OS 9 recessed well outer bevel frame
        let shadowCol = UI.platinumRecessedBevelShadowU32
        let hiCol = UI.platinumRecessedBevelHighlightU32
        let innerBorder = UI.platinumRecessedBorderU32

        CImGui_DrawListAddLine(dl, x0, y0 + 0.5, x1 - 1, y0 + 0.5, shadowCol, 1.0)
        CImGui_DrawListAddLine(dl, x0 + 0.5, y0, x0 + 0.5, y1 - 1, shadowCol, 1.0)
        CImGui_DrawListAddLine(dl, x0 + 1, y1 - 0.5, x1, y1 - 0.5, hiCol, 1.0)
        CImGui_DrawListAddLine(dl, x1 - 0.5, y0 + 1, x1 - 0.5, y1, hiCol, 1.0)

        CImGui_DrawListAddLine(dl, x0 + 1, y0 + 1.5, x1 - 1, y0 + 1.5, innerBorder, 1.0)
        CImGui_DrawListAddLine(dl, x0 + 1, y1 - 1.5, x1 - 1, y1 - 1.5, innerBorder, 1.0)
        CImGui_DrawListAddLine(dl, x0 + 1.5, y0 + 1, x0 + 1.5, y1 - 1, innerBorder, 1.0)
        CImGui_DrawListAddLine(dl, x1 - 1.5, y0 + 1, x1 - 1.5, y1 - 1, innerBorder, 1.0)
    }

    private func drawClassicMacDitherBackground(
        dl: UnsafeMutablePointer<ImDrawList>,
        x0: Float,
        y0: Float,
        x1: Float,
        y1: Float,
        isDark: Bool
    ) {
        let tex = SystemIconTextures.shared.ditherCanvas(dark: isDark)
        if tex != ImTextureID_Invalid {
            let tile = Float(SystemIconTextures.ditherTileSize)
            let white = IM_COL32(0xFF, 0xFF, 0xFF, 0xFF)
            var ty = y0.rounded(.down)
            while ty < y1 {
                var tx = x0.rounded(.down)
                while tx < x1 {
                    CImGui_DrawListAddImage(dl, tex, tx, ty, tx + tile, ty + tile, white)
                    tx += tile
                }
                ty += tile
            }
        } else {
            let fallback: ImU32 = isDark ? IM_COL32(0x1F, 0x21, 0x2A, 0xFF) : IM_COL32(0xE8, 0xE8, 0xEE, 0xFF)
            CImGui_DrawListAddRectFilled(dl, x0, y0, x1, y1, fallback)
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
        let color = edgeLayout.edge.isTrunk
            ? trunkColor(dark: isDark)
            : fabricColor(edgeLayout.edge.fabric, dark: isDark)
        let stroke = max(2.0, (2.0 * mapState.zoom).rounded())
        let halfLo = (stroke * 0.5).rounded(.down)
        let halfHi = stroke - halfLo

        for i in 0..<(pts.count - 1) {
            let sp0 = worldToScreen(pts[i], viewport: viewport)
            let sp1 = worldToScreen(pts[i + 1], viewport: viewport)
            let ax = sp0.x.rounded()
            let ay = sp0.y.rounded()
            let bx = sp1.x.rounded()
            let by = sp1.y.rounded()

            switch edgeLayout.edge.style {
            case .solid:
                // Exact half-stroke corner overlap via AddRectFilled -> ZERO 1px corner notches!
                if abs(ay - by) <= 0.5 {
                    let minX = min(ax, bx) - halfLo
                    let maxX = max(ax, bx) + halfHi
                    CImGui_DrawListAddRectFilled(dl, minX, ay - halfLo, maxX, ay + halfHi, color)
                } else {
                    let minY = min(ay, by) - halfLo
                    let maxY = max(ay, by) + halfHi
                    CImGui_DrawListAddRectFilled(dl, ax - halfLo, minY, ax + halfHi, maxY, color)
                }

            case .dashed:
                drawSymmetricPatternSegment(
                    dl: dl,
                    ax: ax, ay: ay, bx: bx, by: by,
                    targetPeriod: 8.0 * mapState.zoom,
                    gap: max(2.5, 3.5 * mapState.zoom),
                    minCount: 2,
                    minMark: 2.2,
                    halfLo: halfLo,
                    halfHi: halfHi,
                    color: color
                )

            case .dotted:
                drawSymmetricPatternSegment(
                    dl: dl,
                    ax: ax, ay: ay, bx: bx, by: by,
                    targetPeriod: 5.0 * mapState.zoom,
                    gap: max(2.0, 2.5 * mapState.zoom),
                    minCount: 3,
                    minMark: 1.5,
                    halfLo: halfLo,
                    halfHi: halfHi,
                    color: color
                )
            }
        }
    }

    /// Draws an exact integer number of symmetric dashes or dots along a strictly orthogonal segment
    /// so both endpoints anchor cleanly with zero awkward 1px stubs.
    private func drawSymmetricPatternSegment(
        dl: UnsafeMutablePointer<ImDrawList>,
        ax: Float, ay: Float, bx: Float, by: Float,
        targetPeriod: Float,
        gap: Float,
        minCount: Int,
        minMark: Float,
        halfLo: Float,
        halfHi: Float,
        color: ImU32
    ) {
        let isHorizontal = abs(ay - by) <= 0.5
        let len = isHorizontal ? abs(bx - ax) : abs(by - ay)
        guard len >= 1.0 else { return }

        let count = max(minCount, Int(((len + gap) / max(3.0, targetPeriod)).rounded()))
        let mark = (len - Float(count - 1) * gap) / Float(count)
        if mark < minMark {
            // Segment too short for clean dashes -> draw solid flush segment
            if isHorizontal {
                CImGui_DrawListAddRectFilled(dl, min(ax, bx), ay - halfLo, max(ax, bx), ay + halfHi, color)
            } else {
                CImGui_DrawListAddRectFilled(dl, ax - halfLo, min(ay, by), ax + halfHi, max(ay, by), color)
            }
            return
        }

        let start = isHorizontal ? min(ax, bx) : min(ay, by)
        for i in 0..<count {
            let s0 = (start + Float(i) * (mark + gap)).rounded()
            let s1 = (start + Float(i) * (mark + gap) + mark).rounded()
            guard s1 > s0 else { continue }
            if isHorizontal {
                CImGui_DrawListAddRectFilled(dl, s0, ay - halfLo, s1, ay + halfHi, color)
            } else {
                CImGui_DrawListAddRectFilled(dl, ax - halfLo, s0, ax + halfHi, s1, color)
            }
        }
    }

    // MARK: - Accent-Derived Platinum Selection & Ultra-Clean Node Card Drawing

    private func blendU32(
        base: (Float, Float, Float),
        tint: (Float, Float, Float),
        factor: Float
    ) -> ImU32 {
        let t = min(max(factor, 0.0), 1.0)
        let r = UInt8(min(255, max(0, Int(((base.0 * (1.0 - t) + tint.0 * t) * 255.0).rounded()))))
        let g = UInt8(min(255, max(0, Int(((base.1 * (1.0 - t) + tint.1 * t) * 255.0).rounded()))))
        let b = UInt8(min(255, max(0, Int(((base.2 * (1.0 - t) + tint.2 * t) * 255.0).rounded()))))
        return IM_COL32(r, g, b, 0xFF)
    }

    private func drawNodeCard(
        dl: UnsafeMutablePointer<ImDrawList>,
        entry: RenderedNodeInfo,
        isSelected: Bool,
        showKeyboardFocus: Bool,
        ledMode: NetworkMapLEDMode?,
        isDark: Bool,
        isActiveWindow: Bool
    ) {
        let node = entry.layout.node
        let card = entry.rect
        let x0 = card.minX
        let y0 = card.minY
        let x1 = card.maxX
        let y1 = card.maxY
        let h = card.height
        let z = mapState.zoom

        let isHub = (node.kind == .hub)
        let isGateway = node.kind.isGateway

        // 1px stepped pixel-notched Classic Mac OS 9 drop shadow (zero anti-aliased rounding!)
        let dropX: Float = 2.0
        let dropY: Float = 2.0
        let dropCol: ImU32
        if isHub && !isDark {
            dropCol = IM_COL32(0x22, 0x35, 0x77, 0x48)
        } else {
            dropCol = isDark ? IM_COL32(0x00, 0x00, 0x00, 0x72) : IM_COL32(0x00, 0x00, 0x00, 0x29)
        }
        // Notched shadow rectangle omitting the 4 single corner pixels
        CImGui_DrawListAddRectFilled(dl, x0 + dropX + 1, y0 + dropY, x1 + dropX - 1, y1 + dropY, dropCol)
        CImGui_DrawListAddRectFilled(dl, x0 + dropX, y0 + dropY + 1, x1 + dropX, y1 + dropY - 1, dropCol)

        // Surface fill, uniform 1px pixel-notched border, crisp 1px inner Platinum bevel, and title text color
        // (Zero hover flash! Selected state derives dynamically from PlatinumTheme's active accent!)
        let fillCol: ImU32
        let borderCol: ImU32
        let topLeftBevel: ImU32
        let botRightBevel: ImU32
        let titleCol: ImU32

        if isSelected {
            if isActiveWindow {
                let acc = UI.platinumHighlightColor
                let accentRGB = (acc.x, acc.y, acc.z)
                if isDark {
                    let darkSurface: (Float, Float, Float) = (0.165, 0.176, 0.220) // #2A2D38
                    let brightAccent: (Float, Float, Float) = (
                        min(1.0, acc.x * 1.15 + 0.22),
                        min(1.0, acc.y * 1.15 + 0.22),
                        min(1.0, acc.z * 1.15 + 0.22)
                    )
                    fillCol = blendU32(base: darkSurface, tint: accentRGB, factor: 0.28)
                    borderCol = blendU32(base: brightAccent, tint: brightAccent, factor: 1.0)
                    topLeftBevel = blendU32(base: darkSurface, tint: brightAccent, factor: 0.36)
                    botRightBevel = blendU32(base: (0.09, 0.10, 0.14), tint: accentRGB, factor: 0.22)
                    titleCol = IM_COL32(0xF2, 0xF5, 0xFF, 0xFF)
                } else {
                    let white: (Float, Float, Float) = (1.0, 1.0, 1.0)
                    fillCol = blendU32(base: white, tint: accentRGB, factor: 0.22)
                    borderCol = blendU32(base: (0.0, 0.0, 0.0), tint: accentRGB, factor: 0.85)
                    topLeftBevel = blendU32(base: white, tint: accentRGB, factor: 0.08)
                    botRightBevel = blendU32(base: white, tint: accentRGB, factor: 0.38)
                    titleCol = IM_COL32(0x0E, 0x16, 0x33, 0xFF)
                }
            } else {
                fillCol = isDark ? IM_COL32(0x34, 0x36, 0x42, 0xFF) : IM_COL32(0xDC, 0xDC, 0xE2, 0xFF)
                borderCol = isDark ? IM_COL32(0x6E, 0x72, 0x86, 0xFF) : IM_COL32(0x66, 0x66, 0x6E, 0xFF)
                topLeftBevel = isDark ? IM_COL32(0x48, 0x4B, 0x5A, 0xFF) : IM_COL32(0xF2, 0xF2, 0xF6, 0xFF)
                botRightBevel = isDark ? IM_COL32(0x22, 0x24, 0x2C, 0xFF) : IM_COL32(0xB4, 0xB4, 0xBE, 0xFF)
                titleCol = isDark ? IM_COL32(0xDC, 0xDF, 0xEA, 0xFF) : IM_COL32(0x22, 0x22, 0x28, 0xFF)
            }
        } else {
            if isHub {
                fillCol = isDark ? IM_COL32(0x2B, 0x32, 0x4D, 0xFF) : IM_COL32(0xE6, 0xE8, 0xF2, 0xFF)
                borderCol = isDark ? IM_COL32(0x7B, 0x9B, 0xFF, 0xFF) : IM_COL32(0x22, 0x35, 0x77, 0xFF)
                topLeftBevel = isDark ? IM_COL32(0xFF, 0xFF, 0xFF, 0x1A) : IM_COL32(0xFF, 0xFF, 0xFF, 0xBF)
                botRightBevel = isDark ? IM_COL32(0x00, 0x00, 0x00, 0x59) : IM_COL32(0x22, 0x35, 0x77, 0x40)
            } else if isGateway {
                fillCol = isDark ? IM_COL32(0x25, 0x27, 0x30, 0xFF) : IM_COL32(0xEC, 0xEC, 0xEF, 0xFF)
                borderCol = isDark ? IM_COL32(0x4E, 0x52, 0x66, 0xFF) : IM_COL32(0x55, 0x55, 0x55, 0xFF)
                topLeftBevel = isDark ? IM_COL32(0xFF, 0xFF, 0xFF, 0x1A) : IM_COL32(0xFF, 0xFF, 0xFF, 0xB3)
                botRightBevel = isDark ? IM_COL32(0x00, 0x00, 0x00, 0x59) : IM_COL32(0x00, 0x00, 0x00, 0x1F)
            } else {
                fillCol = isDark ? IM_COL32(0x2A, 0x2D, 0x38, 0xFF) : IM_COL32(0xFF, 0xFF, 0xFF, 0xFF)
                borderCol = isDark ? IM_COL32(0x55, 0x5A, 0x6E, 0xFF) : IM_COL32(0x22, 0x22, 0x22, 0xFF)
                topLeftBevel = isDark ? IM_COL32(0xFF, 0xFF, 0xFF, 0x1A) : IM_COL32(0xFF, 0xFF, 0xFF, 0xB3)
                botRightBevel = isDark ? IM_COL32(0x00, 0x00, 0x00, 0x59) : IM_COL32(0x00, 0x00, 0x00, 0x1F)
            }
            titleCol = isDark ? IM_COL32(0xEC, 0xEE, 0xF4, 0xFF) : IM_COL32(0x11, 0x11, 0x11, 0xFF)
        }

        // Fill card interior (strictly inside the 1px stepped pixel-notched border -> 4 single outer corner pixels omitted!)
        CImGui_DrawListAddRectFilled(dl, x0 + 1, y0 + 1, x1 - 1, y1 - 1, fillCol)

        // Crisp 1px inner Platinum bevel on ALL cards (top-left highlight, bottom-right shadow)
        CImGui_DrawListAddRectFilled(dl, x0 + 1, y0 + 1, x1 - 1, y0 + 2, topLeftBevel)
        CImGui_DrawListAddRectFilled(dl, x0 + 1, y0 + 1, x0 + 2, y1 - 1, topLeftBevel)
        CImGui_DrawListAddRectFilled(dl, x0 + 1, y1 - 2, x1 - 1, y1 - 1, botRightBevel)
        CImGui_DrawListAddRectFilled(dl, x1 - 2, y0 + 1, x1 - 1, y1 - 1, botRightBevel)

        // Classic Mac OS 9 1px stepped pixel-notched outer border (omits the 4 single outer corner pixels!)
        CImGui_DrawListAddRectFilled(dl, x0 + 1, y0, x1 - 1, y0 + 1, borderCol)
        CImGui_DrawListAddRectFilled(dl, x0 + 1, y1 - 1, x1 - 1, y1, borderCol)
        CImGui_DrawListAddRectFilled(dl, x0, y0 + 1, x0 + 1, y1 - 1, borderCol)
        CImGui_DrawListAddRectFilled(dl, x1 - 1, y0 + 1, x1, y1 - 1, borderCol)

        // Keyboard-only `focus-visible` 2px Platinum focus ring (NEVER shown on mouse clicks!)
        if showKeyboardFocus {
            let ringCol = UI.colorU32(UI.platinumFocusRingColor)
            CImGui_DrawListAddRectFilled(dl, x0 - 1, y0 - 2, x1 + 1, y0, ringCol)
            CImGui_DrawListAddRectFilled(dl, x0 - 1, y1, x1 + 1, y1 + 2, ringCol)
            CImGui_DrawListAddRectFilled(dl, x0 - 2, y0 - 1, x0, y1 + 1, ringCol)
            CImGui_DrawListAddRectFilled(dl, x1, y0 - 1, x1 + 2, y1 + 1, ringCol)
        }

        // 7x7 pixelated circle Classic Mac LED jewel in top-right corner (`led-pixelcircle`, zero anti-aliasing!)
        drawPixelCircleLED(
            dl: dl,
            x: (x1 - 5.0 - 7.0).rounded(),
            y: (y0 + 4.0).rounded(),
            mode: ledMode,
            isDark: isDark
        )

        // Clip interior icon + title + frameless service icons
        CImGui_DrawListPushClipRect(dl, x0 + 3, y0 + 2, x1 - 3, y1 - 2, true)

        // Left pixel-art 32x32 icon (uniform 24x24 for all Level-2 gateways, 8px horizontal padding, 7px gap!)
        let padX = max(5.0, (8.0 * z).rounded())
        let baseIconDim: Float = isHub ? 30.0 : (isGateway ? 24.0 : 26.0)
        let iconDim = max(16.0, min(32.0, (baseIconDim * z).rounded()))
        let iconX = (x0 + padX).rounded()
        let iconY = (y0 + (h - iconDim) * 0.5).rounded()
        let tex = Self.iconTexture(for: node.icon, dark: isDark)
        if tex != ImTextureID_Invalid {
            CImGui_DrawListAddImage(
                dl,
                tex,
                iconX,
                iconY,
                iconX + iconDim,
                iconY + iconDim,
                IM_COL32(0xFF, 0xFF, 0xFF, 0xFF)
            )
        }

        // Right column: Title ONLY + optional row of frameless 14x14/16x16 service icons (ZERO subtext!)
        let textX = (iconX + iconDim + max(5.0, (7.0 * z).rounded())).rounded()
        // Reserve 15px on top-right so title never collides with the 7x7 pixel-circle LED jewel
        let textAvailW = max(18.0, (x1 - 15.0) - textX)

        let titleFont = isHub ? (AppFonts.charcoalSmall ?? AppFonts.charcoal) : (AppFonts.charcoalSmall ?? AppFonts.charcoal)
        let titleFontSize = max(9.5, min(14.5, (isHub ? 13.5 : 12.5) * z))
        let hasSvcs = !entry.serviceIconRects.isEmpty

        let titleY: Float
        if hasSvcs, let firstSvc = entry.serviceIconRects.first {
            let rowGap = max(2.0, (3.0 * z).rounded())
            titleY = (firstSvc.rect.minY - rowGap - titleFontSize).rounded()
        } else {
            titleY = (y0 + (h - titleFontSize) * 0.5).rounded()
        }

        let scaleRatio = titleFontSize / 13.0
        let clippedTitle = truncateText(node.title, maxWidth: textAvailW / max(0.2, scaleRatio), font: titleFont)
        clippedTitle.withCString { cstr in
            CImGui_DrawListAddText(dl, titleFont, titleFontSize, textX, titleY, titleCol, cstr)
        }

        // Frameless 14x14/16x16 Platinum service icons (5px spacing, ZERO gray border box!)
        for (cap, sRect) in entry.serviceIconRects {
            let svcTex = Self.serviceIconTexture(for: cap, node: node)
            if svcTex != ImTextureID_Invalid {
                CImGui_DrawListAddImage(
                    dl,
                    svcTex,
                    sRect.minX,
                    sRect.minY,
                    sRect.maxX,
                    sRect.maxY,
                    IM_COL32(0xFF, 0xFF, 0xFF, 0xFF)
                )
            }
        }

        CImGui_DrawListPopClipRect(dl)
    }

    /// Draws the exact 7x7 pixelated circle Classic Mac LED jewel (`led-pixelcircle`, zero anti-aliasing):
    /// - Outer 7x7 stepped 1px ring (`2..4` on y=0 & y=6, `1` & `5` on y=1 & y=5, `0` & `6` on y=2..4)
    /// - Inner stepped fill (`2..4` on y=1 & y=5, `1..5` on y=2..4)
    /// - Crisp 1x1 specular highlight glint pixel at `(x+2, y+2)`
    private func drawPixelCircleLED(
        dl: UnsafeMutablePointer<ImDrawList>,
        x: Float,
        y: Float,
        mode: NetworkMapLEDMode?,
        isDark: Bool
    ) {
        let outline: ImU32
        let fill: ImU32
        let glint: ImU32
        switch mode {
        case .tx:
            outline = IM_COL32(0x0B, 0x59, 0x22, 0xFF)
            fill = IM_COL32(0x22, 0xD6, 0x5A, 0xFF)
            glint = IM_COL32(0xD4, 0xFF, 0xE0, 0xFF)
        case .rx:
            outline = IM_COL32(0x78, 0x48, 0x00, 0xFF)
            fill = IM_COL32(0xF5, 0xA6, 0x18, 0xFF)
            glint = IM_COL32(0xFF, 0xF2, 0xB8, 0xFF)
        case nil:
            if isDark {
                outline = IM_COL32(0x10, 0x12, 0x18, 0xBF)
                fill = IM_COL32(0x56, 0x5C, 0x70, 0xBF)
                glint = IM_COL32(0x8C, 0x93, 0xAB, 0xBF)
            } else {
                outline = IM_COL32(0x4A, 0x4E, 0x5C, 0xB8)
                fill = IM_COL32(0xB2, 0xB6, 0xC2, 0xB8)
                glint = IM_COL32(0xFF, 0xFF, 0xFF, 0xB8)
            }
        }

        // Outer 7x7 stepped 1px ring (exact `led-pixelcircle` geometry)
        CImGui_DrawListAddRectFilled(dl, x + 2, y + 0, x + 5, y + 1, outline) // y=0, x=2..4
        CImGui_DrawListAddRectFilled(dl, x + 2, y + 6, x + 5, y + 7, outline) // y=6, x=2..4
        CImGui_DrawListAddRectFilled(dl, x + 1, y + 1, x + 2, y + 2, outline) // (1,1)
        CImGui_DrawListAddRectFilled(dl, x + 5, y + 1, x + 6, y + 2, outline) // (5,1)
        CImGui_DrawListAddRectFilled(dl, x + 1, y + 5, x + 2, y + 6, outline) // (1,5)
        CImGui_DrawListAddRectFilled(dl, x + 5, y + 5, x + 6, y + 6, outline) // (5,5)
        CImGui_DrawListAddRectFilled(dl, x + 0, y + 2, x + 1, y + 5, outline) // x=0, y=2..4
        CImGui_DrawListAddRectFilled(dl, x + 6, y + 2, x + 7, y + 5, outline) // x=6, y=2..4

        // Inner stepped fill
        CImGui_DrawListAddRectFilled(dl, x + 2, y + 1, x + 5, y + 2, fill)    // y=1, x=2..4
        CImGui_DrawListAddRectFilled(dl, x + 1, y + 2, x + 6, y + 5, fill)    // y=2..4, x=1..5
        CImGui_DrawListAddRectFilled(dl, x + 2, y + 5, x + 5, y + 6, fill)    // y=5, x=2..4

        // Crisp 1x1 specular highlight glint at (x+2, y+2)
        CImGui_DrawListAddRectFilled(dl, x + 2, y + 2, x + 3, y + 3, glint)
    }

    // MARK: - Compact Orientation Toggle & Pixel-Icon Zoom Controls

    private enum ZoomIconKind {
        case zoomOut
        case fit
        case zoomIn
    }

    private func drawOrientationControls(
        dl: UnsafeMutablePointer<ImDrawList>,
        buttons: OrientationButtonRects,
        isDark: Bool
    ) {
        let items: [(ScreenRect, NetworkMapOrientation, Bool)] = [
            (buttons.topDown, .topDown, true),
            (buttons.leftToRight, .leftToRight, false),
        ]
        let borderCol: ImU32 = isDark ? IM_COL32(0x55, 0x5A, 0x6E, 0xFF) : IM_COL32(0x77, 0x77, 0x77, 0xFF)

        for (r, orient, isFirst) in items {
            let isSelected = (mapState.orientation == orient)
            let fillCol: ImU32
            let hiCol: ImU32
            let shCol: ImU32
            let glyphCol: ImU32

            if isSelected {
                fillCol = isDark ? IM_COL32(0x1C, 0x1E, 0x26, 0xF5) : IM_COL32(0xC4, 0xC4, 0xCC, 0xF5)
                hiCol = isDark ? IM_COL32(0x12, 0x14, 0x1A, 0xFF) : IM_COL32(0x88, 0x88, 0x90, 0xFF)
                shCol = isDark ? IM_COL32(0x3A, 0x3D, 0x4A, 0xFF) : IM_COL32(0xEC, 0xEC, 0xF0, 0xFF)
                glyphCol = isDark ? IM_COL32(0xFF, 0xFF, 0xFF, 0xFF) : IM_COL32(0x00, 0x00, 0x00, 0xFF)
            } else {
                fillCol = isDark ? IM_COL32(0x28, 0x2A, 0x32, 0xF0) : IM_COL32(0xEC, 0xEC, 0xEE, 0xF0)
                hiCol = isDark ? IM_COL32(0x46, 0x48, 0x54, 0xFF) : IM_COL32(0xFF, 0xFF, 0xFF, 0xFF)
                shCol = isDark ? IM_COL32(0x16, 0x18, 0x1E, 0xFF) : IM_COL32(0xAA, 0xAA, 0xB2, 0xFF)
                glyphCol = isDark ? IM_COL32(0xB8, 0xBD, 0xCE, 0xFF) : IM_COL32(0x33, 0x33, 0x3A, 0xFF)
            }

            CImGui_DrawListAddRectFilled(dl, r.minX, r.minY, r.maxX, r.maxY, fillCol)
            CImGui_DrawListAddLine(dl, r.minX + 1, r.minY + 1.5, r.maxX - 1, r.minY + 1.5, hiCol, 1.0)
            CImGui_DrawListAddLine(dl, r.minX + 1, r.maxY - 1.5, r.maxX - 1, r.maxY - 1.5, shCol, 1.0)
            CImGui_DrawListAddLine(dl, r.minX, r.minY + 0.5, r.maxX, r.minY + 0.5, borderCol, 1.0)
            CImGui_DrawListAddLine(dl, r.minX, r.maxY - 0.5, r.maxX, r.maxY - 0.5, borderCol, 1.0)
            if isFirst {
                CImGui_DrawListAddLine(dl, r.minX + 0.5, r.minY, r.minX + 0.5, r.maxY, borderCol, 1.0)
            }
            CImGui_DrawListAddLine(dl, r.maxX - 0.5, r.minY, r.maxX - 0.5, r.maxY, borderCol, 1.0)

            // Crisp integer-pixel-snapped mini tree icon (12x12)
            let cx = ((r.minX + r.maxX) * 0.5).rounded()
            let cy = ((r.minY + r.maxY) * 0.5).rounded() + (isSelected ? 1.0 : 0.0)
            if orient == .topDown {
                // Top node box
                CImGui_DrawListAddRectFilled(dl, cx - 3, cy - 6, cx + 3, cy - 3, glyphCol)
                // Vertical drop + horizontal bar + 2 vertical drops
                CImGui_DrawListAddRectFilled(dl, cx - 1, cy - 3, cx + 1, cy, glyphCol)
                CImGui_DrawListAddRectFilled(dl, cx - 5, cy, cx + 5, cy + 1, glyphCol)
                CImGui_DrawListAddRectFilled(dl, cx - 5, cy, cx - 4, cy + 3, glyphCol)
                CImGui_DrawListAddRectFilled(dl, cx + 4, cy, cx + 5, cy + 3, glyphCol)
                // Two bottom nodes
                CImGui_DrawListAddRectFilled(dl, cx - 6, cy + 3, cx - 2, cy + 6, glyphCol)
                CImGui_DrawListAddRectFilled(dl, cx + 2, cy + 3, cx + 6, cy + 6, glyphCol)
            } else {
                // Left node box
                CImGui_DrawListAddRectFilled(dl, cx - 6, cy - 3, cx - 3, cy + 3, glyphCol)
                // Horizontal stem + vertical bar + 2 horizontal taps
                CImGui_DrawListAddRectFilled(dl, cx - 3, cy - 1, cx, cy + 1, glyphCol)
                CImGui_DrawListAddRectFilled(dl, cx, cy - 5, cx + 1, cy + 5, glyphCol)
                CImGui_DrawListAddRectFilled(dl, cx, cy - 5, cx + 3, cy - 4, glyphCol)
                CImGui_DrawListAddRectFilled(dl, cx, cy + 4, cx + 3, cy + 5, glyphCol)
                // Two right nodes
                CImGui_DrawListAddRectFilled(dl, cx + 3, cy - 6, cx + 6, cy - 2, glyphCol)
                CImGui_DrawListAddRectFilled(dl, cx + 3, cy + 2, cx + 6, cy + 6, glyphCol)
            }
        }
    }

    private func drawZoomControls(
        dl: UnsafeMutablePointer<ImDrawList>,
        buttons: ZoomButtonRects,
        isDark: Bool
    ) {
        let items: [(ScreenRect, ZoomIconKind, Bool)] = [
            (buttons.zoomOut, .zoomOut, true),
            (buttons.fit, .fit, false),
            (buttons.zoomIn, .zoomIn, false),
        ]
        let borderCol: ImU32 = isDark ? IM_COL32(0x55, 0x5A, 0x6E, 0xFF) : IM_COL32(0x77, 0x77, 0x77, 0xFF)
        let glyphCol: ImU32 = isDark ? IM_COL32(0xEC, 0xEE, 0xF4, 0xFF) : IM_COL32(0x11, 0x11, 0x11, 0xFF)
        let fillCol: ImU32 = isDark ? IM_COL32(0x28, 0x2A, 0x32, 0xF0) : IM_COL32(0xEC, 0xEC, 0xEE, 0xF0)
        let hiCol: ImU32 = isDark ? IM_COL32(0x46, 0x48, 0x54, 0xFF) : IM_COL32(0xFF, 0xFF, 0xFF, 0xFF)
        let shCol: ImU32 = isDark ? IM_COL32(0x16, 0x18, 0x1E, 0xFF) : IM_COL32(0xAA, 0xAA, 0xB2, 0xFF)

        for (r, kind, isFirst) in items {
            CImGui_DrawListAddRectFilled(dl, r.minX, r.minY, r.maxX, r.maxY, fillCol)
            CImGui_DrawListAddLine(dl, r.minX + 1, r.minY + 1.5, r.maxX - 1, r.minY + 1.5, hiCol, 1.0)
            CImGui_DrawListAddLine(dl, r.minX + 1, r.maxY - 1.5, r.maxX - 1, r.maxY - 1.5, shCol, 1.0)
            CImGui_DrawListAddLine(dl, r.minX, r.minY + 0.5, r.maxX, r.minY + 0.5, borderCol, 1.0)
            CImGui_DrawListAddLine(dl, r.minX, r.maxY - 0.5, r.maxX, r.maxY - 0.5, borderCol, 1.0)
            if isFirst {
                CImGui_DrawListAddLine(dl, r.minX + 0.5, r.minY, r.minX + 0.5, r.maxY, borderCol, 1.0)
            }
            CImGui_DrawListAddLine(dl, r.maxX - 0.5, r.minY, r.maxX - 0.5, r.maxY, borderCol, 1.0)

            // Crisp 12x12 integer-pixel-snapped icon centered in the Platinum button
            let ix = ((r.minX + r.maxX) * 0.5 - 6.0).rounded()
            let iy = ((r.minY + r.maxY) * 0.5 - 6.0).rounded()

            switch kind {
            case .zoomOut, .zoomIn:
                // 9x9 stepped circular lens ring (center at (4, 4), 100% crisp integer pixels)
                CImGui_DrawListAddRectFilled(dl, ix + 2, iy + 0, ix + 7, iy + 1, glyphCol) // top
                CImGui_DrawListAddRectFilled(dl, ix + 2, iy + 8, ix + 7, iy + 9, glyphCol) // bottom
                CImGui_DrawListAddRectFilled(dl, ix + 0, iy + 2, ix + 1, iy + 7, glyphCol) // left
                CImGui_DrawListAddRectFilled(dl, ix + 8, iy + 2, ix + 9, iy + 7, glyphCol) // right
                CImGui_DrawListAddRectFilled(dl, ix + 1, iy + 1, ix + 2, iy + 2, glyphCol) // TL corner
                CImGui_DrawListAddRectFilled(dl, ix + 7, iy + 1, ix + 8, iy + 2, glyphCol) // TR corner
                CImGui_DrawListAddRectFilled(dl, ix + 1, iy + 7, ix + 2, iy + 8, glyphCol) // BL corner
                CImGui_DrawListAddRectFilled(dl, ix + 7, iy + 7, ix + 8, iy + 8, glyphCol) // BR corner
                // Crisp 45-degree stepped magnifying glass handle
                CImGui_DrawListAddRectFilled(dl, ix + 8, iy + 8, ix + 10, iy + 10, glyphCol)
                CImGui_DrawListAddRectFilled(dl, ix + 9, iy + 9, ix + 11, iy + 11, glyphCol)
                CImGui_DrawListAddRectFilled(dl, ix + 10, iy + 10, ix + 12, iy + 12, glyphCol)
                // Centered '-' bar inside lens (and vertical stem for '+')
                CImGui_DrawListAddRectFilled(dl, ix + 2, iy + 4, ix + 7, iy + 5, glyphCol)
                if kind == .zoomIn {
                    CImGui_DrawListAddRectFilled(dl, ix + 4, iy + 2, ix + 5, iy + 7, glyphCol)
                }

            case .fit:
                // 4-corner frame brackets (4px arms) + centered 2x2 focus square
                CImGui_DrawListAddRectFilled(dl, ix + 0, iy + 0, ix + 4, iy + 1, glyphCol)  // TL horiz
                CImGui_DrawListAddRectFilled(dl, ix + 0, iy + 0, ix + 1, iy + 4, glyphCol)  // TL vert
                CImGui_DrawListAddRectFilled(dl, ix + 8, iy + 0, ix + 12, iy + 1, glyphCol) // TR horiz
                CImGui_DrawListAddRectFilled(dl, ix + 11, iy + 0, ix + 12, iy + 4, glyphCol) // TR vert
                CImGui_DrawListAddRectFilled(dl, ix + 0, iy + 11, ix + 4, iy + 12, glyphCol) // BL horiz
                CImGui_DrawListAddRectFilled(dl, ix + 0, iy + 8, ix + 1, iy + 12, glyphCol)  // BL vert
                CImGui_DrawListAddRectFilled(dl, ix + 8, iy + 11, ix + 12, iy + 12, glyphCol) // BR horiz
                CImGui_DrawListAddRectFilled(dl, ix + 11, iy + 8, ix + 12, iy + 12, glyphCol) // BR vert
                CImGui_DrawListAddRectFilled(dl, ix + 5, iy + 5, ix + 7, iy + 7, glyphCol)   // center 2x2
            }
        }
    }

    // MARK: - Instant Classic Mac Platinum Tooltip (Service Icons, Orientation & Zoom Controls)

    private func drawHoverTooltipIfNeeded(
        dl: UnsafeMutablePointer<ImDrawList>,
        canvasRect: ScreenRect,
        snapshot: NetworkMapSnapshot,
        screenNodes: [RenderedNodeInfo],
        orientButtons: OrientationButtonRects,
        zoomButtons: ZoomButtonRects,
        isDark: Bool
    ) {
        let mouse = UI.mousePos
        guard canvasRect.contains(mouse) else { return }

        // Orientation button tooltips
        if orientButtons.topDown.contains(mouse) {
            drawPlatinumTooltip(
                dl: dl,
                anchor: orientButtons.topDown,
                bounds: canvasRect,
                icon: ImTextureID_Invalid,
                title: "Top-Down Layout",
                subtitle: "Switch layout orientation (Top-Down tree)",
                isDark: isDark
            )
            return
        }
        if orientButtons.leftToRight.contains(mouse) {
            drawPlatinumTooltip(
                dl: dl,
                anchor: orientButtons.leftToRight,
                bounds: canvasRect,
                icon: ImTextureID_Invalid,
                title: "Left-to-Right Layout",
                subtitle: "Switch layout orientation (Left-to-Right tree)",
                isDark: isDark
            )
            return
        }

        // Zoom control tooltips
        if zoomButtons.zoomOut.contains(mouse) {
            drawPlatinumTooltip(
                dl: dl,
                anchor: zoomButtons.zoomOut,
                bounds: canvasRect,
                icon: ImTextureID_Invalid,
                title: "Zoom Out (-)",
                subtitle: "Zoom out on the Network Map",
                isDark: isDark
            )
            return
        }
        if zoomButtons.fit.contains(mouse) {
            drawPlatinumTooltip(
                dl: dl,
                anchor: zoomButtons.fit,
                bounds: canvasRect,
                icon: ImTextureID_Invalid,
                title: "Fit to Window (0)",
                subtitle: "Center and fit all nodes in view",
                isDark: isDark
            )
            return
        }
        if zoomButtons.zoomIn.contains(mouse) {
            drawPlatinumTooltip(
                dl: dl,
                anchor: zoomButtons.zoomIn,
                bounds: canvasRect,
                icon: ImTextureID_Invalid,
                title: "Zoom In (+)",
                subtitle: "Zoom in on the Network Map",
                isDark: isDark
            )
            return
        }

        // Check if hovering any frameless 14x14/16x16 service icon inside any node card
        for entry in screenNodes.reversed() {
            guard entry.rect.contains(mouse) else { continue }
            for (cap, iconRect) in entry.serviceIconRects {
                if iconRect.contains(mouse) {
                    let detail = Self.serviceTooltipDetail(for: entry.layout.node, capability: cap, snapshot: snapshot)
                    drawPlatinumTooltip(
                        dl: dl,
                        anchor: iconRect,
                        bounds: canvasRect,
                        icon: Self.serviceIconTexture(for: cap, node: entry.layout.node),
                        title: detail.title,
                        subtitle: detail.subtitle,
                        isDark: isDark
                    )
                    return
                }
            }
            // Hit a card but not a mini service icon -> stop so underlying nodes aren't tested
            return
        }
    }

    static func serviceTooltipDetail(
        for node: NetworkMapNode,
        capability: NetworkMapServiceCapability,
        snapshot: NetworkMapSnapshot? = nil
    ) -> (title: String, subtitle: String) {
        switch capability {
        case .afp:
            if node.kind == .hub {
                return ("AFP File Sharing", "Hosting local shared volumes over AppleTalk & TCP :548")
            }
            if node.fabric == .tcpIP {
                let port = node.tcpPort ?? 548
                let ver = node.afpVersions.last ?? "AFP/TCP"
                return ("AFP File Sharing", "\(ver) over TCP/IP (:\(port))")
            }
            let ver = node.afpVersions.last ?? "AFP over AppleTalk (ASP/DDP)"
            return ("AFP File Sharing", ver)

        case .ana:
            if let os = node.osVersion, !os.isEmpty {
                return ("Remote Control (ANA)", "Apple Network Assistant · \(os)")
            }
            return ("Remote Control (ANA)", "Apple Network Assistant · Observe & Control")

        case .timbuktu:
            return ("Timbuktu Remote Control", "Observe & Control via Timbuktu")

        case .pap:
            if node.kind == .hub {
                return ("PAP Print Server", "Virtual LaserWriter & CUPS Bridge Active")
            }
            return ("PAP Printing", "AppleTalk Printer · Ready via PAP")

        case .ppc:
            return ("Program Linking (PPC)", "Remote Apple Events & Program Linking")

        case .macIP:
            if node.kind == .hub {
                return ("MacIP IPv4 Gateway", "Serving IPv4 over AppleTalk DDP")
            }
            if let ip = node.macIPAddress, !ip.isEmpty {
                return ("MacIP IPv4 Lease", "Active IPv4 Lease · \(ip)")
            }
            return ("MacIP IPv4 Lease", "IPv4 over AppleTalk DDP")

        case .time:
            return ("TimeLord Time Server", "Serving Classic Mac clock sync via ATP")

        case .router:
            return ("AppleTalk Phase 2 Router", "Routing local & bridged network segments")

        case .p2p:
            let peerCount = snapshot?.nodes.filter { $0.kind == .p2pPeer }.count ?? 0
            if peerCount > 0 {
                let word = peerCount == 1 ? "1 peer connected" : "\(peerCount) peers connected"
                return ("P2P Peering", "Active · \(word)")
            }
            return ("P2P Peering", "Active · Ready for WebRTC peers")

        case .workstation, .other:
            return (capability.displayName, node.fabric.displayName)
        }
    }

    private func drawPlatinumTooltip(
        dl: UnsafeMutablePointer<ImDrawList>,
        anchor: ScreenRect,
        bounds: ScreenRect,
        icon: ImTextureID,
        title: String,
        subtitle: String,
        isDark: Bool
    ) {
        let titleFont = AppFonts.charcoalSmall ?? AppFonts.charcoal
        let subFont = AppFonts.geneva ?? AppFonts.charcoalSmall
        let titleSize: Float = 12.0
        let subSize: Float = 11.0

        let hasIcon = (icon != ImTextureID_Invalid)
        let iconDim: Float = hasIcon ? 13.0 : 0.0
        let iconGap: Float = hasIcon ? 5.0 : 0.0
        let titleW = UI.calcTextSize(title, font: titleFont).x * (titleSize / 13.0) + iconDim + iconGap
        let subW = subtitle.isEmpty ? 0 : UI.calcTextSize(subtitle, font: subFont).x * (subSize / 12.0)

        let padX: Float = 8.0
        let padY: Float = 5.0
        let w = min(260.0, (max(titleW, subW) + padX * 2).rounded(.up))
        let h = (padY * 2 + titleSize + (subtitle.isEmpty ? 0 : (3.0 + subSize))).rounded(.up)

        var left = (anchor.minX + anchor.width * 0.5 - w * 0.5).rounded()
        var top = (anchor.minY - h - 6.0).rounded()
        if left < bounds.minX + 6 { left = bounds.minX + 6 }
        if left + w > bounds.maxX - 6 { left = bounds.maxX - 6 - w }
        if top < bounds.minY + 6 { top = (anchor.maxY + 6.0).rounded() }

        let ttRect = ScreenRect(minX: left, minY: top, maxX: left + w, maxY: top + h)
        let bgCol: ImU32 = isDark ? IM_COL32(0x38, 0x3B, 0x4A, 0xFA) : IM_COL32(0xFF, 0xFF, 0xD8, 0xFA)
        let borderCol: ImU32 = isDark ? IM_COL32(0x7B, 0x81, 0x99, 0xFF) : IM_COL32(0x22, 0x22, 0x22, 0xFF)
        let shadowCol: ImU32 = isDark ? IM_COL32(0x00, 0x00, 0x00, 0x88) : IM_COL32(0x00, 0x00, 0x00, 0x48)
        let titleCol: ImU32 = isDark ? IM_COL32(0xF0, 0xF2, 0xF8, 0xFF) : IM_COL32(0x11, 0x11, 0x11, 0xFF)
        let subCol: ImU32 = isDark ? IM_COL32(0xC8, 0xCC, 0xDC, 0xFF) : IM_COL32(0x38, 0x38, 0x38, 0xFF)

        CImGui_DrawListAddRectFilled(dl, left + 2, top + 2, left + w + 2, top + h + 2, shadowCol)
        CImGui_DrawListAddRectFilled(dl, left, top, left + w, top + h, bgCol)
        drawBorderRect(dl: dl, rect: ttRect, color: borderCol)

        var tx = left + padX
        let ty = top + padY
        if hasIcon {
            CImGui_DrawListAddImage(dl, icon, tx, ty, tx + iconDim, ty + iconDim, IM_COL32(0xFF, 0xFF, 0xFF, 0xFF))
            tx += iconDim + iconGap
        }
        title.withCString { cstr in
            CImGui_DrawListAddText(dl, titleFont, titleSize, tx, ty, titleCol, cstr)
        }
        if !subtitle.isEmpty {
            let sy = ty + titleSize + 3.0
            let clippedSub = truncateText(subtitle, maxWidth: (w - padX * 2) / (subSize / 12.0), font: subFont)
            clippedSub.withCString { cstr in
                CImGui_DrawListAddText(dl, subFont, subSize, left + padX, sy, subCol, cstr)
            }
        }
    }

    private func drawBorderRect(dl: UnsafeMutablePointer<ImDrawList>, rect: ScreenRect, color: ImU32) {
        CImGui_DrawListAddRectFilled(dl, rect.minX, rect.minY, rect.maxX, rect.minY + 1, color)
        CImGui_DrawListAddRectFilled(dl, rect.minX, rect.maxY - 1, rect.maxX, rect.maxY, color)
        CImGui_DrawListAddRectFilled(dl, rect.minX, rect.minY, rect.minX + 1, rect.maxY, color)
        CImGui_DrawListAddRectFilled(dl, rect.maxX - 1, rect.minY, rect.maxX, rect.maxY, color)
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
        layout: NetworkMapLayout,
        selectedNode: NetworkMapNode?
    ) -> Void {
        let trailingButtons = buildTrailingActions(for: selectedNode, layout: layout)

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

        // Live selected-node metadata summary (all addresses, zones, latency, Direct/Relayed live here & Get Info!)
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
        if node.kind == .p2pPeer {
            let mode = node.isRelayed ? "Relayed" : "Direct"
            if let ms = node.latencyMs {
                parts.append("\(mode) · \(ms) ms")
            } else {
                parts.append(mode)
            }
        } else if node.kind == .localPort {
            if let iface = node.interfaceName, !iface.isEmpty, node.fabric != .tcpIP {
                parts.append(iface)
            }
            if !node.subtitle.isEmpty {
                let clean = node.subtitle.replacingOccurrences(of: "\(node.interfaceName ?? "") · ", with: "")
                if !clean.isEmpty { parts.append(clean) }
            }
        } else {
            if let ip = node.macIPAddress, !ip.isEmpty {
                parts.append("MacIP \(ip)")
            }
            if let hop = node.hopCount {
                parts.append(hop == 1 ? "1 hop" : "\(hop) hops")
            } else if let stateLbl = node.connectionStateLabel, !stateLbl.isEmpty, node.kind != .localDevice {
                parts.append(stateLbl)
            }
        }
        return parts.joined(separator: " · ")
    }

    private func buildTrailingActions(
        for selectedNode: NetworkMapNode?,
        layout: NetworkMapLayout
    ) -> [DialogButton] {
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

        let infoBtn = DialogButton("Get Info...", minWidth: 84) { [self] in
            state.openNetworkMapInspector(for: node)
        }

        switch node.kind {
        case .hub:
            return [
                infoBtn,
                DialogButton("Settings...", minWidth: 88, isDefault: true) { [self] in
                    state.openSettingsWindow()
                },
            ]

        case .localPort:
            return [
                infoBtn,
                DialogButton("Settings...", minWidth: 88, isDefault: true) { [self] in
                    state.openSettingsForNetworkMapGateway(node)
                },
            ]

        case .p2pPeer:
            return [
                infoBtn,
                DialogButton("Ping Peer", minWidth: 84, isDefault: true) { [self] in
                    mapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
                    state.pingP2PPeerFromNetworkMap(node)
                },
            ]

        case .routerGateway:
            return [
                infoBtn,
                DialogButton("Router Activity", minWidth: 112, isDefault: true) { [self] in
                    state.openRouterActivityWindow()
                },
            ]

        case .arapGateway, .arapClient:
            return [
                infoBtn,
                DialogButton("Dial-In Activity", minWidth: 112, isDefault: true) { [self] in
                    state.openARAPActivityWindow()
                },
            ]

        case .localDevice, .remoteDevice:
            if node.supportsAFP {
                return [
                    infoBtn,
                    DialogButton("Browse Files", minWidth: 98, isDefault: true) { [self] in
                        mapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
                        state.connectNetworkMapNodeAFP(node)
                    },
                ]
            }
            if node.supportsPrinting {
                return [
                    infoBtn,
                    DialogButton("Print...", minWidth: 78, isDefault: true) { [self] in
                        mapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
                        state.printToNetworkMapNode(node)
                    },
                ]
            }
            if node.supportsRemoteControl {
                return [
                    infoBtn,
                    DialogButton("Remote Control", minWidth: 112, isDefault: true) { [self] in
                        mapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
                        state.openRemoteControlForNetworkMapNode(node)
                    },
                ]
            }
            if node.supportsPing {
                return [
                    infoBtn,
                    DialogButton("Ping", minWidth: 68, isDefault: true) { [self] in
                        mapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
                        state.pingNetworkMapNode(node)
                    },
                ]
            }
            return [
                DialogButton("Get Info...", minWidth: 92, isDefault: true) { [self] in
                    state.openNetworkMapInspector(for: node)
                },
            ]
        }
    }
}
