// NetworkMapView.swift
// AfterTalkGUI
//
// Live, interactive 3-Level Orthogonal Tree Network Map v2 rendered declaratively
// inside `MainWindowScreen` via SwiftImGui `Canvas`, `TapArea`, and `Popup`:
// - Two persisted orientations (`Top-Down` default + `Left-to-Right`) toggled via a
//   compact Platinum bevel control right beside `- | Fit | +` inside the canvas
// - Classic Mac 2x2 Dither canvas background (tiled 128x128 RGBA texture, crisp @1x & @2x)
// - Pixel-crisp 90° orthogonal wires (zero 1px corner notches, dashed/dotted Hub -> remote
//   gateway/peer trunk stubs, solid colored fabric spines with crisp 5x5 tap dots)
// - Ultra-clean Platinum cards (zero subtext, zero thick left stripe, zero hover flash,
//   frameless 14x14/16x16 service icons with instant Platinum tooltips, OS-era Mac icons)
// - Accent-derived Platinum selection + keyboard-only `focus-visible` ring + full spatial
//   arrow/Tab/Enter/Cmd+I/Shift+F10/Esc/+/-/0 keyboard accessibility
// - Live 5x5pt (4x4pt bead + subtle theme-aware rim) packet pulses & transceiver LEDs (0% idle CPU when quiet)
// - #349 capability-aware right-click context menu + double-click / Cmd+I Platinum Get Info modal

import Foundation
import SwiftImGui
import CImGui
import AfterTalkClient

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
        let collapsedIDs = mapState.resolvedCollapsedNodeIDs(for: snapshot)
        let layout = NetworkMapLayoutEngine.layout(
            snapshot: snapshot,
            orientation: mapState.orientation,
            collapsedNodeIDs: collapsedIDs
        )

        // Keep selection & focused service icon valid across live refreshes and collapses
        let selectedNode: NetworkMapNode? = {
            guard let id = mapState.selectedNodeID else { return nil }
            let resolvedID = layout.visibleNodeID(for: id)
            if resolvedID != id {
                mapState.selectedNodeID = resolvedID
                mapState.focusedServiceCapability = nil
            }
            if let found = snapshot.node(withID: resolvedID) {
                if let cap = mapState.focusedServiceCapability,
                   !found.visibleCardServices.contains(cap) || layout.isNodeCollapsed(found.id) {
                    mapState.focusedServiceCapability = nil
                }
                return found
            }
            mapState.selectedNodeID = nil
            mapState.focusedServiceCapability = nil
            return nil
        }()

        // Frameless edge-to-edge 2x2 dither Network Map canvas filling the entire area
        // beneath the unified top toolbar (zero bottom footer bar, zero dividers!).
        ContentRegion { [self] avail in
            let canvasH = max(180, avail.y)
            let canvasW = max(320, avail.x)
            let viewportSize = ImVec2(canvasW, canvasH)

            // Keyboard accessibility (Arrows locked to Map; Tab/Shift+Tab cycle nodes + lil service icons & bridge cleanly to/from Toolbar)
            handleKeyboardNavigation(
                snapshot: snapshot,
                layout: layout,
                selectedNode: selectedNode,
                viewportSize: viewportSize
            )

            renderMapCanvas(
                snapshot: snapshot,
                layout: layout,
                selectedNodeID: selectedNode?.id,
                width: canvasW,
                height: canvasH
            )
        }

        // #349 + #348 Capability-aware Platinum right-click & Shift+F10 context menu popup
        renderNodeContextMenu(snapshot: snapshot, layout: layout)

        // #359 ANA Copy Items modal triggered when dropping onto an ANA-only Mac node
        let dropANATarget = mapState.dropANACopyTargetMachineID.flatMap { tid in
            state.anaService.machines.first(where: { $0.id == tid })
        }
        ANACopyItemsModal(
            appState: state,
            popupID: "Copy Items###network_map_drop_ana_copy",
            trigger: mapState.$showDropANACopyModal,
            targetMachine: dropANATarget
        )
    }

    // MARK: - Keyboard Accessibility (Spatial Arrows, Tab + Service Icons, Toolbar Handoff, Smooth-Scroll)

    private enum FocusTarget: Equatable {
        case node(String)
        case serviceIcon(nodeID: String, capability: NetworkMapServiceCapability)

        var nodeID: String {
            switch self {
            case .node(let id): return id
            case .serviceIcon(let id, _): return id
            }
        }

        var capability: NetworkMapServiceCapability? {
            switch self {
            case .node: return nil
            case .serviceIcon(_, let cap): return cap
            }
        }
    }

    /// Flat reading-order focus sequence: each visible node card followed by its clickable mini service icons.
    private func buildFocusTargets(layout: NetworkMapLayout) -> [FocusTarget] {
        var targets: [FocusTarget] = []
        targets.reserveCapacity(layout.nodes.count * 2)
        for item in layout.nodes {
            targets.append(.node(item.id))
            if !layout.isNodeCollapsed(item.id) {
                for cap in item.node.visibleCardServices {
                    targets.append(.serviceIcon(nodeID: item.id, capability: cap))
                }
            }
        }
        return targets
    }

    private func applyFocusTarget(
        _ target: FocusTarget,
        layout: NetworkMapLayout,
        viewportSize: ImVec2
    ) {
        mapState.selectedNodeID = target.nodeID
        mapState.focusedServiceCapability = target.capability
        mapState.isKeyboardFocusVisible = true
        mapState.ensureNodeVisible(target.nodeID, layout: layout, viewport: viewportSize)
    }

    @UIBuilder private func handleKeyboardNavigation(
        snapshot: NetworkMapSnapshot,
        layout: NetworkMapLayout,
        selectedNode: NetworkMapNode?,
        viewportSize: ImVec2
    ) -> Void {
        let popupOpen = ImGui.IsPopupOpen("", ImGuiPopupFlags(ImGuiPopupFlags_AnyPopupId.rawValue))
        let windowActive = UI.isWindowActive
        let toolbarHasFocus = CImGui_HasVisibleNavFocusOnControl()
            && (mapState.focusSentinelID == 0 || CImGui_GetNavId() != mapState.focusSentinelID)

        // When the Map owns keyboard focus (no toolbar widget focused, no popup open), claim Arrow keys & Tab
        // via SetKeyOwner so Dear ImGui's NavUpdate never steals Arrows up into the toolbar, while our
        // Tab handler can step through nodes + lil service icons and hand focus back to the toolbar at ends.
        let mapOwnsKeyboard = windowActive && !popupOpen && !toolbarHasFocus && mapState.justExitedMapFrames == 0
        let _ = {
            if mapState.justExitedMapFrames > 0 {
                mapState.justExitedMapFrames -= 1
            }
            if mapOwnsKeyboard {
                CImGui_ClaimNavKey(ImGuiKey_LeftArrow)
                CImGui_ClaimNavKey(ImGuiKey_RightArrow)
                CImGui_ClaimNavKey(ImGuiKey_UpArrow)
                CImGui_ClaimNavKey(ImGuiKey_DownArrow)
                CImGui_ClaimNavKey(ImGuiKey_Tab)
            }
        }()

        KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue), suppressWhenControlFocused: true) { [self] in
            if mapState.focusedServiceCapability != nil {
                mapState.focusedServiceCapability = nil
            } else if mapState.selectedNodeID != nil {
                mapState.selectedNodeID = nil
                mapState.isKeyboardFocusVisible = false
            }
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_Enter.rawValue), suppressWhenControlFocused: true) { [self] in
            if let node = selectedNode {
                if let cap = mapState.focusedServiceCapability {
                    mapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
                    triggerServiceIconAction(capability: cap, on: node)
                } else if node.isCollapsible {
                    mapState.toggleCollapsed(for: node, in: snapshot)
                } else {
                    mapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
                    state.triggerPrimaryActionForNetworkMapNode(node)
                }
            }
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_KeypadEnter.rawValue), suppressWhenControlFocused: true) { [self] in
            if let node = selectedNode {
                if let cap = mapState.focusedServiceCapability {
                    mapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
                    triggerServiceIconAction(capability: cap, on: node)
                } else if node.isCollapsible {
                    mapState.toggleCollapsed(for: node, in: snapshot)
                } else {
                    mapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
                    state.triggerPrimaryActionForNetworkMapNode(node)
                }
            }
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_Space.rawValue), suppressWhenControlFocused: true) { [self] in
            if let node = selectedNode {
                if let cap = mapState.focusedServiceCapability {
                    mapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
                    triggerServiceIconAction(capability: cap, on: node)
                } else if node.isCollapsible {
                    mapState.toggleCollapsed(for: node, in: snapshot)
                }
            }
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_I.rawValue), modifiers: .command) { [self] in
            if let node = selectedNode {
                state.openNetworkMapInspector(for: node)
            }
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_O.rawValue), modifiers: .command) { [self] in
            if let node = selectedNode {
                mapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
                if let cap = mapState.focusedServiceCapability {
                    triggerServiceIconAction(capability: cap, on: node)
                } else {
                    state.triggerPrimaryActionForNetworkMapNode(node)
                }
            }
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_R.rawValue), modifiers: .command) { [self] in
            state.refreshNetworkMapDiscovery()
        }

        // Context menu via Shift+F10 or Menu key
        KeyboardShortcut(ImGuiKey(ImGuiKey_F10.rawValue), modifiers: .shift, suppressWhenControlFocused: true) { [self] in
            if let node = selectedNode ?? snapshot.nodes.first {
                mapState.selectedNodeID = node.id
                mapState.focusedServiceCapability = nil
                mapState.isKeyboardFocusVisible = true
                mapState.contextMenuNodeID = node.id
                mapState.pendingOpenContextMenu = true
            }
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_Menu.rawValue), suppressWhenControlFocused: true) { [self] in
            if let node = selectedNode ?? snapshot.nodes.first {
                mapState.selectedNodeID = node.id
                mapState.focusedServiceCapability = nil
                mapState.isKeyboardFocusVisible = true
                mapState.contextMenuNodeID = node.id
                mapState.pendingOpenContextMenu = true
            }
        }

        // Spatial arrow navigation (orientation-aware, smooth-scrolls target into view, never leaves map!)
        KeyboardShortcut(ImGuiKey(ImGuiKey_UpArrow.rawValue), suppressWhenControlFocused: true) { [self] in
            if mapOwnsKeyboard {
                navigateSpatially(direction: .up, layout: layout, viewportSize: viewportSize)
            }
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_DownArrow.rawValue), suppressWhenControlFocused: true) { [self] in
            if mapOwnsKeyboard {
                navigateSpatially(direction: .down, layout: layout, viewportSize: viewportSize)
            }
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_LeftArrow.rawValue), suppressWhenControlFocused: true) { [self] in
            if mapOwnsKeyboard {
                navigateSpatially(direction: .left, layout: layout, viewportSize: viewportSize)
            }
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_RightArrow.rawValue), suppressWhenControlFocused: true) { [self] in
            if mapOwnsKeyboard {
                navigateSpatially(direction: .right, layout: layout, viewportSize: viewportSize)
            }
        }

        // Reading-order Tab / Shift+Tab cycling across nodes + lil service icons, exiting cleanly to Toolbar at ends!
        KeyboardShortcut(ImGuiKey(ImGuiKey_Tab.rawValue), suppressWhenControlFocused: true) { [self] in
            if mapOwnsKeyboard {
                stepTabTarget(forward: true, layout: layout, viewportSize: viewportSize)
            }
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_Tab.rawValue), modifiers: .shift, suppressWhenControlFocused: true) { [self] in
            if mapOwnsKeyboard {
                stepTabTarget(forward: false, layout: layout, viewportSize: viewportSize)
            }
        }

        // Zoom shortcuts (+, -, 0)
        KeyboardShortcut(ImGuiKey(ImGuiKey_Equal.rawValue), suppressWhenControlFocused: true) { [self] in
            mapState.cancelSmoothPan()
            mapState.zoom = min(2.2, mapState.zoom * 1.18)
            mapState.hasManualCamera = true
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_KeypadAdd.rawValue), suppressWhenControlFocused: true) { [self] in
            mapState.cancelSmoothPan()
            mapState.zoom = min(2.2, mapState.zoom * 1.18)
            mapState.hasManualCamera = true
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_Minus.rawValue), suppressWhenControlFocused: true) { [self] in
            mapState.cancelSmoothPan()
            mapState.zoom = max(0.32, mapState.zoom / 1.18)
            mapState.hasManualCamera = true
        }
        KeyboardShortcut(ImGuiKey(ImGuiKey_KeypadSubtract.rawValue), suppressWhenControlFocused: true) { [self] in
            mapState.cancelSmoothPan()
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

    private func stepTabTarget(forward: Bool, layout: NetworkMapLayout, viewportSize: ImVec2) {
        let targets = buildFocusTargets(layout: layout)
        guard !targets.isEmpty else { return }

        let currentTarget: FocusTarget? = {
            guard let id = mapState.selectedNodeID else { return nil }
            if let cap = mapState.focusedServiceCapability {
                return .serviceIcon(nodeID: id, capability: cap)
            }
            return .node(id)
        }()

        guard let cur = currentTarget, let idx = targets.firstIndex(of: cur) else {
            if let firstOrLast = forward ? targets.first : targets.last {
                applyFocusTarget(firstOrLast, layout: layout, viewportSize: viewportSize)
            }
            return
        }

        if forward {
            if idx + 1 < targets.count {
                applyFocusTarget(targets[idx + 1], layout: layout, viewportSize: viewportSize)
            } else {
                // Hit last map target -> hand keyboard focus directly to the first Toolbar button (`Connect...`)!
                mapState.isKeyboardFocusVisible = false
                mapState.focusedServiceCapability = nil
                mapState.justExitedMapFrames = 2
                if mapState.firstToolbarNavID != 0 {
                    CImGui_FocusControlInCurrentScope(mapState.firstToolbarNavID)
                }
            }
        } else {
            if idx > 0 {
                applyFocusTarget(targets[idx - 1], layout: layout, viewportSize: viewportSize)
            } else {
                // Hit first map target with Shift+Tab -> hand keyboard focus directly to the last Toolbar button (`Chooser`)!
                mapState.isKeyboardFocusVisible = false
                mapState.focusedServiceCapability = nil
                mapState.justExitedMapFrames = 2
                if mapState.lastToolbarNavID != 0 {
                    CImGui_FocusControlInCurrentScope(mapState.lastToolbarNavID)
                }
            }
        }
    }

    private func navigateSpatially(
        direction: NavDirection,
        layout: NetworkMapLayout,
        viewportSize: ImVec2
    ) {
        guard !layout.nodes.isEmpty else { return }
        mapState.isKeyboardFocusVisible = true
        mapState.focusedServiceCapability = nil
        guard let curID = mapState.selectedNodeID,
              let current = layout.nodes.first(where: { $0.id == curID }) else {
            if let first = layout.nodes.first {
                applyFocusTarget(.node(first.id), layout: layout, viewportSize: viewportSize)
            }
            return
        }

        // First try logical tree parent/child hops matching the active orientation
        let isTopDown = (layout.orientation == .topDown)
        let children = layout.nodes.filter { $0.node.parentID == current.id }
        let parent = current.node.parentID.flatMap { pid in layout.nodes.first(where: { $0.id == pid }) }

        if isTopDown {
            if direction == .down, let firstChild = children.first {
                applyFocusTarget(.node(firstChild.id), layout: layout, viewportSize: viewportSize)
                return
            }
            if direction == .up, current.node.depth == 1, let parent {
                applyFocusTarget(.node(parent.id), layout: layout, viewportSize: viewportSize)
                return
            }
            if direction == .right, current.node.depth >= 2, let firstChild = children.first {
                applyFocusTarget(.node(firstChild.id), layout: layout, viewportSize: viewportSize)
                return
            }
            if direction == .left, current.node.depth >= 2, let parent, parent.rect.minX < current.rect.minX - 4 {
                applyFocusTarget(.node(parent.id), layout: layout, viewportSize: viewportSize)
                return
            }
        } else {
            if direction == .right, let firstChild = children.first {
                applyFocusTarget(.node(firstChild.id), layout: layout, viewportSize: viewportSize)
                return
            }
            if direction == .left, let parent {
                applyFocusTarget(.node(parent.id), layout: layout, viewportSize: viewportSize)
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
            applyFocusTarget(.node(bestID), layout: layout, viewportSize: viewportSize)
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
        let topoKey = layout.nodes.map(\.id).joined(separator: "|")
            + "#" + layout.collapsedNodeIDs.sorted().joined(separator: ",")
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

        // Lightweight zero-idle-CPU packet pulse, LED & smooth keyboard-focus camera update
        let dt = UI.io.pointee.DeltaTime
        mapState.tickSmoothCamera(deltaTime: dt)
        mapState.updateTrafficPulses(
            snapshot: snapshot,
            layout: layout,
            deltaTime: dt
        )
        if mapState.needsAnimationFrame {
            Application.requestAnimationFrame()
        }

        let isDark = UI.isDarkMode
        let isActiveWindow = UI.isWindowActive
        let origin = UI.cursorScreenPos
        let viewportRect = ScreenRect(
            minX: origin.x,
            minY: origin.y,
            maxX: origin.x + viewportSize.x,
            maxY: origin.y + viewportSize.y
        )

        // Capture parent window draw list so the horizontal scrollbar can render cleanly
        // inside the Platinum WDEF 15pt bottom bar directly beside the bottom-right grow grippy!
        let parentDrawList = ImGui.GetWindowDrawList()

        // Compute live Platinum CDEF 24 scrollbar geometry (shown only when zoomed/panned content extends off-screen)
        let scrollbars = computeScrollbarLayout(bounds: layout.bounds, viewport: viewportRect)

        // Handle pointer interaction on the bottom WDEF horizontal scrollbar (outside Child's TapArea rect)
        handleBottomWDEFScrollbarInput(scrollbars: scrollbars, isActiveWindow: isActiveWindow)

        // Compute bottom-left orientation toggle + crisp pixel-icon zoom controls inside canvas
        let orientButtons = orientationButtonRects(in: viewportRect)
        let zoomButtons = zoomButtonRects(rightOf: orientButtons)

        // Precompute exact screen rects for every visible node card, disclosure triangle, and mini service icon
        let screenNodes: [RenderedNodeInfo] = layout.nodes.map { item in
            let cardRect = worldToScreen(item.rect, viewport: viewportRect)
            let isCollapsed = layout.isNodeCollapsed(item.id)
            let disclosureRect = computeDisclosureRect(for: item.node, in: cardRect)
            let svcRects = isCollapsed ? [] : computeServiceIconRects(for: item.node, in: cardRect)
            return RenderedNodeInfo(
                layout: item,
                rect: cardRect,
                disclosureRect: disclosureRect,
                serviceIconRects: svcRects
            )
        }

        // Record live transform & layout for OS-level and in-app drop hit-testing (#359)
        let currentTransform = NetworkMapViewportTransform(
            viewportRect: NetworkMapRect(
                x: Double(viewportRect.minX),
                y: Double(viewportRect.minY),
                width: Double(viewportRect.width),
                height: Double(viewportRect.height)
            ),
            panX: Double(mapState.panX),
            panY: Double(mapState.panY),
            zoom: Double(mapState.zoom)
        )
        mapState.lastViewportTransform = currentTransform
        mapState.lastRenderedSnapshot = snapshot
        mapState.lastRenderedLayout = layout

        let activeDropAction = resolveLiveDropHoverAction(
            layout: layout,
            transform: currentTransform
        )
        mapState.hoveredDropAction = activeDropAction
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
                        activeDropAction: activeDropAction,
                        orientButtons: orientButtons,
                        zoomButtons: zoomButtons,
                        scrollbars: scrollbars,
                        isDark: isDark,
                        isActiveWindow: isActiveWindow
                    )
                }
            }
            .onHover { [self] hovered in
                handleViewportHoverAndWheel(
                    hovered: hovered,
                    viewportRect: viewportRect,
                    scrollbars: scrollbars
                )
            }
            .onMouseDown { [self] in
                handleViewportMouseDown(
                    screenNodes: screenNodes,
                    orientButtons: orientButtons,
                    zoomButtons: zoomButtons,
                    scrollbars: scrollbars
                )
            }
            .onTap { [self] in
                handleViewportTap(
                    viewportRect: viewportRect,
                    snapshot: snapshot,
                    layout: layout,
                    screenNodes: screenNodes,
                    orientButtons: orientButtons,
                    zoomButtons: zoomButtons,
                    scrollbars: scrollbars,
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

            // 1x1 Tab focus sentinel bridging Toolbar <-> Network Map cleanly in BOTH directions.
            // When Tabbing past the last toolbar button (or Shift+Tabbing before Connect...), ImGui lands here;
            // we immediately intercept it and focus the first (or last) Network Map target!
            SetCursorPos(ImVec2(0, 0))
            let _ = {
                _ = ImGui.InvisibleButton(
                    "##network_map_focus_entry",
                    ImVec2(1, 1),
                    ImGuiButtonFlags(ImGuiButtonFlags_EnableNav.rawValue)
                )
                let sentinelID = ImGui.GetItemID()
                mapState.focusSentinelID = sentinelID
                if mapState.justExitedMapFrames == 0 && CImGui_IsNavFocusOnItem(sentinelID) {
                    let targets = buildFocusTargets(layout: layout)
                    let enterFromEnd = UI.io.pointee.KeyShift
                    CImGui_CancelNavMoveThisFrame()
                    if let target = enterFromEnd ? targets.last : targets.first {
                        applyFocusTarget(target, layout: layout, viewportSize: viewportSize)
                    }
                }
            }()
        }

        // Draw horizontal scrollbar directly inside the Platinum WDEF 15pt bottom bar next to the grow grippy
        if let h = scrollbars.horizontal, let pDL = parentDrawList {
            CImGui_DrawListPushClipRect(pDL, h.barRect.minX, h.barRect.minY, h.barRect.maxX, h.barRect.maxY, false)
            platinum_draw_scrollbar(
                pDL,
                Int32(h.barRect.minX.rounded()),
                Int32(h.barRect.minY.rounded()),
                Int32(h.barRect.maxX.rounded()),
                Int32(h.barRect.maxY.rounded()),
                1, // 1 = horizontal
                h.grabMin,
                h.grabMax,
                isActiveWindow,
                mapState.draggingScrollbarAxis == 1,
                0,
                isActiveWindow
            )
            CImGui_DrawListPopClipRect(pDL)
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
                MenuItem(node.title, enabled: false)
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
                    MenuItem("Switch Host...") {
                        state.openHostSwitcherDialog()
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
                    if node.isCollapsible {
                        let isCollapsed = layout.isNodeCollapsed(node.id)
                        MenuItem(isCollapsed ? "Expand Fabrics" : "Collapse Fabrics") {
                            mapState.toggleCollapsed(for: node, in: snapshot)
                        }
                        Separator()
                    }
                    if node.supportsAFP {
                        MenuItem("Browse Files (AFP)", shortcut: "Cmd+O") {
                            mapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
                            state.connectNetworkMapNodeAFP(node)
                        }
                    }
                    if node.supportsPrinting {
                        MenuItem("Print Document...") {
                            mapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
                            state.printToNetworkMapNode(node)
                        }
                    }
                    if node.supportsAFP || node.supportsPrinting {
                        Separator()
                    }
                    MenuItem("Rescan Remote Zones") {
                        mapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
                        state.rescanP2PPeerZonesFromNetworkMap(node)
                    }
                    MenuItem("Ping Peer") {
                        mapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
                        state.pingP2PPeerFromNetworkMap(node)
                    }
                    MenuItem("Invite Peer...") {
                        state.invitePeerFromNetworkMap()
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
                    if node.isCollapsible {
                        let isCollapsed = layout.isNodeCollapsed(node.id)
                        MenuItem(isCollapsed ? "Expand Branch" : "Collapse Branch") {
                            mapState.toggleCollapsed(for: node, in: snapshot)
                        }
                        Separator()
                    }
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

                case .zoneGroup:
                    if node.isCollapsible {
                        let isCollapsed = layout.isNodeCollapsed(node.id)
                        MenuItem(isCollapsed ? "Expand Zone" : "Collapse Zone") {
                            mapState.toggleCollapsed(for: node, in: snapshot)
                        }
                        Separator()
                    }
                    MenuItem("Rescan Network") {
                        state.refreshNetworkMapDiscovery()
                    }
                    MenuItem("Open Packet Monitor") {
                        state.showNetworkMapNodeInPacketMonitor(node)
                    }
                    Separator()
                    MenuItem("Get Info", shortcut: "Cmd+I") {
                        state.openNetworkMapInspector(for: node)
                    }

                case .localDevice, .remoteDevice, .arapClient:
                    if node.isDedicatedPrinter {
                        MenuItem("Print Document...", shortcut: "Cmd+O") {
                            mapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
                            state.printToNetworkMapNode(node)
                        }
                        if node.supportsPing {
                            let pingLabel = node.hasActiveGameLobby ? "Ping Host (AEP)..." : "Ping (AEP Echo)..."
                            MenuItem(pingLabel) {
                                mapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
                                state.pingNetworkMapNode(node)
                            }
                        }
                        let monitorLabel = node.hasActiveGameLobby ? "Filter in Packet Monitor" : "Show in Packet Monitor"
                        MenuItem(monitorLabel) {
                            state.showNetworkMapNodeInPacketMonitor(node)
                        }
                        if node.hasActiveGameLobby {
                            Separator()
                            MenuItem("Invite Peer...") {
                                state.invitePeerFromNetworkMap()
                            }
                        }
                        Separator()
                        MenuItem("Get Info", shortcut: "Cmd+I") {
                            state.openNetworkMapInspector(for: node)
                        }
                    } else {
                        if node.supportsAFP {
                            MenuItem("Browse Files (AFP)", shortcut: "Cmd+O") {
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
                        let clipCaps = state.networkMapClipboardCapabilities(for: node)
                        if clipCaps.hasAny {
                            Separator()
                            if clipCaps.canPull {
                                MenuItem("Pull Clipboard from Mac") {
                                    mapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
                                    state.pullClipboardFromNetworkMapNode(node)
                                }
                            }
                            if clipCaps.canPush {
                                MenuItem("Push Clipboard to Mac") {
                                    mapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
                                    state.pushClipboardToNetworkMapNode(node)
                                }
                            }
                            if clipCaps.canTypeKeystrokes {
                                MenuItem("Type Clipboard as Keystrokes") {
                                    mapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
                                    state.typeClipboardToNetworkMapNode(node)
                                }
                            }
                            Separator()
                        }
                        if node.supportsPrinting {
                            MenuItem("Print Document...") {
                                mapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
                                state.printToNetworkMapNode(node)
                            }
                        }
                        if node.supportsPing {
                            let pingLabel = node.hasActiveGameLobby ? "Ping Host (AEP)..." : "Ping (AEP Echo)..."
                            MenuItem(pingLabel) {
                                mapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
                                state.pingNetworkMapNode(node)
                            }
                        }
                        let monitorLabel = node.hasActiveGameLobby ? "Filter in Packet Monitor" : "Show in Packet Monitor"
                        MenuItem(monitorLabel) {
                            state.showNetworkMapNodeInPacketMonitor(node)
                        }
                        if node.hasActiveGameLobby {
                            Separator()
                            MenuItem("Invite Peer...") {
                                state.invitePeerFromNetworkMap()
                            }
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
        let disclosureRect: ScreenRect?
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

    private struct ScrollbarAxisLayout {
        let barRect: ScreenRect
        let grabMin: Float
        let grabMax: Float
        let unionMin: Float
        let unionMax: Float
        let viewSpan: Float
        let trackPixels: Float
    }

    private struct ScrollbarLayout {
        static let thickness: Float = 15
        let horizontal: ScrollbarAxisLayout?
        let vertical: ScrollbarAxisLayout?
        let cornerRect: ScreenRect?

        func contains(_ pt: ImVec2) -> Bool {
            (horizontal?.barRect.contains(pt) ?? false)
                || (vertical?.barRect.contains(pt) ?? false)
                || (cornerRect?.contains(pt) ?? false)
        }
    }

    private func computeScrollbarLayout(
        bounds: NetworkMapRect,
        viewport: ScreenRect
    ) -> ScrollbarLayout {
        // In Fit-to-Window auto-camera mode, the entire map is framed in view -> never show scrollbars!
        guard mapState.hasManualCamera else {
            return ScrollbarLayout(horizontal: nil, vertical: nil, cornerRect: nil)
        }
        let z = max(0.1, mapState.zoom)
        let marginWorld: Float = 14.0
        let contentMinX = Float(bounds.minX) - marginWorld
        let contentMaxX = Float(bounds.maxX) + marginWorld
        let contentMinY = Float(bounds.minY) - marginWorld
        let contentMaxY = Float(bounds.maxY) + marginWorld

        let viewW = viewport.width / z
        let viewH = viewport.height / z
        let viewMinX = mapState.panX - viewW * 0.5
        let viewMaxX = mapState.panX + viewW * 0.5
        let viewMinY = mapState.panY - viewH * 0.5
        let viewMaxY = mapState.panY + viewH * 0.5

        let showH = (contentMinX < viewMinX - 2.0) || (contentMaxX > viewMaxX + 2.0)
        let showV = (contentMinY < viewMinY - 2.0) || (contentMaxY > viewMaxY + 2.0)
        guard showH || showV else {
            return ScrollbarLayout(horizontal: nil, vertical: nil, cornerRect: nil)
        }

        let thick = ScrollbarLayout.thickness

        // Horizontal scrollbar lives directly inside the Platinum WDEF 15pt bottom bar,
        // flush to the left of the 15x15 bottom-right grow-box resizer grippy.
        var hLayout: ScrollbarAxisLayout? = nil
        if showH {
            let unionMinX = min(contentMinX, viewMinX)
            let unionMaxX = max(contentMaxX, viewMaxX)
            let totalX = max(1.0, unionMaxX - unionMinX)
            let bar = ScreenRect(
                minX: viewport.minX,
                minY: viewport.maxY,
                maxX: viewport.maxX - thick,
                maxY: viewport.maxY + thick
            )
            let trackPx = max(24.0, bar.width - 32.0)
            hLayout = ScrollbarAxisLayout(
                barRect: bar,
                grabMin: min(1.0, max(0.0, (viewMinX - unionMinX) / totalX)),
                grabMax: min(1.0, max(0.0, (viewMaxX - unionMinX) / totalX)),
                unionMin: unionMinX,
                unionMax: unionMaxX,
                viewSpan: viewW,
                trackPixels: trackPx
            )
        }

        // Vertical scrollbar hugs the right edge and stops flush on top of the 15x15 grow grippy.
        var vLayout: ScrollbarAxisLayout? = nil
        if showV {
            let unionMinY = min(contentMinY, viewMinY)
            let unionMaxY = max(contentMaxY, viewMaxY)
            let totalY = max(1.0, unionMaxY - unionMinY)
            let bar = ScreenRect(
                minX: viewport.maxX - thick,
                minY: viewport.minY,
                maxX: viewport.maxX,
                maxY: viewport.maxY
            )
            let trackPx = max(24.0, bar.height - 32.0)
            vLayout = ScrollbarAxisLayout(
                barRect: bar,
                grabMin: min(1.0, max(0.0, (viewMinY - unionMinY) / totalY)),
                grabMax: min(1.0, max(0.0, (viewMaxY - unionMinY) / totalY)),
                unionMin: unionMinY,
                unionMax: unionMaxY,
                viewSpan: viewH,
                trackPixels: trackPx
            )
        }

        return ScrollbarLayout(horizontal: hLayout, vertical: vLayout, cornerRect: nil)
    }

    private func handleBottomWDEFScrollbarInput(
        scrollbars: ScrollbarLayout,
        isActiveWindow: Bool
    ) {
        guard isActiveWindow else { return }
        let mouse = UI.mousePos
        let leftDown = UI.isMouseDown(ImGuiMouseButton(ImGuiMouseButton_Left.rawValue))
        let leftClicked = ImGui.IsMouseClicked(0, false)

        if mapState.draggingScrollbarAxis == 1 {
            if leftDown, let h = scrollbars.horizontal {
                let dx = mouse.x - mapState.scrollbarDragStartMouse.x
                let worldSpan = max(1.0, h.unionMax - h.unionMin)
                let minPan = h.unionMin + h.viewSpan * 0.5
                let maxPan = h.unionMax - h.viewSpan * 0.5
                let target = mapState.scrollbarDragStartPan.x + (dx / h.trackPixels) * worldSpan
                mapState.panX = min(maxPan, max(minPan, target))
                mapState.hasManualCamera = true
            } else if !leftDown {
                mapState.draggingScrollbarAxis = nil
            }
            return
        }

        if leftClicked, let h = scrollbars.horizontal, h.barRect.contains(mouse) {
            mapState.cancelSmoothPan()
            let arrowW: Float = 16
            let trackMin = h.barRect.minX + arrowW
            let trackMax = h.barRect.maxX - arrowW
            let thumbMin = trackMin + h.grabMin * max(1, trackMax - trackMin)
            let thumbMax = trackMin + h.grabMax * max(1, trackMax - trackMin)
            if mouse.x < trackMin {
                mapState.panX -= 56.0 / max(0.2, mapState.zoom)
                mapState.hasManualCamera = true
            } else if mouse.x > trackMax {
                mapState.panX += 56.0 / max(0.2, mapState.zoom)
                mapState.hasManualCamera = true
            } else if mouse.x >= thumbMin && mouse.x <= thumbMax {
                mapState.draggingScrollbarAxis = 1
                mapState.scrollbarDragStartMouse = mouse
                mapState.scrollbarDragStartPan = ImVec2(mapState.panX, mapState.panY)
            } else {
                let step = h.viewSpan * 0.75
                mapState.panX += (mouse.x < thumbMin ? -step : step)
                mapState.hasManualCamera = true
            }
        }
    }

    private func orientationButtonRects(in rect: ScreenRect) -> OrientationButtonRects {
        let btnH: Float = 24
        let segW: Float = 26
        let totalW = segW * 2
        let x0 = (rect.minX + 10).rounded(.down)
        let y0 = (rect.maxY - 10 - btnH).rounded(.down)
        return OrientationButtonRects(
            container: ScreenRect(minX: x0, minY: y0, maxX: x0 + totalW, maxY: y0 + btnH),
            topDown: ScreenRect(minX: x0, minY: y0, maxX: x0 + segW, maxY: y0 + btnH),
            leftToRight: ScreenRect(minX: x0 + segW, minY: y0, maxX: x0 + totalW, maxY: y0 + btnH)
        )
    }

    private func zoomButtonRects(rightOf orient: OrientationButtonRects) -> ZoomButtonRects {
        let btnH: Float = orient.container.height
        let btnW: Float = 26
        let totalW = btnW * 3
        let x0 = (orient.container.maxX + 6).rounded(.down)
        let y0 = orient.container.minY
        return ZoomButtonRects(
            container: ScreenRect(minX: x0, minY: y0, maxX: x0 + totalW, maxY: y0 + btnH),
            zoomOut: ScreenRect(minX: x0, minY: y0, maxX: x0 + btnW, maxY: y0 + btnH),
            fit: ScreenRect(minX: x0 + btnW, minY: y0, maxX: x0 + btnW * 2, maxY: y0 + btnH),
            zoomIn: ScreenRect(minX: x0 + btnW * 2, minY: y0, maxX: x0 + totalW, maxY: y0 + btnH)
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
        // Unified exact floating-point camera projection (zero per-edge rounding drift during pan & zoom!)
        let p0 = worldToScreen(NetworkMapPoint(x: rect.minX, y: rect.minY), viewport: viewport)
        let p1 = worldToScreen(NetworkMapPoint(x: rect.maxX, y: rect.maxY), viewport: viewport)
        return ScreenRect(minX: p0.x, minY: p0.y, maxX: p1.x, maxY: p1.y)
    }

    /// Computes the clickable screen bounding rect for a collapsible branch node's Classic Mac
    /// CDEF 4 disclosure triangle (nil when `!node.isCollapsible`).
    private func computeDisclosureRect(for node: NetworkMapNode, in card: ScreenRect) -> ScreenRect? {
        guard node.isCollapsible else { return nil }
        let z = mapState.zoom
        let minX = card.minX + 2.0 * z
        let maxX = card.minX + 20.0 * z
        let midY = (card.minY + card.maxY) * 0.5
        let halfH = min(card.height * 0.45, 14.0 * z)
        return ScreenRect(minX: minX, minY: midY - halfH, maxX: maxX, maxY: midY + halfH)
    }

    /// Computes exact screen bounding rects for the frameless service icons inside a node card
    /// using the exact same linear camera scale `z` as the card itself so nothing swims during zoom/pan.
    private func computeServiceIconRects(
        for node: NetworkMapNode,
        in card: ScreenRect
    ) -> [(capability: NetworkMapServiceCapability, rect: ScreenRect)] {
        let svcs = node.visibleCardServices
        guard !svcs.isEmpty else { return [] }

        let z = mapState.zoom
        let isHub = (node.kind == .hub)
        let isBranch = node.kind.isBranch
        let padX: Float = (node.isCollapsible ? 19.0 : 8.0) * z
        let mainIconDim: Float = (isHub ? 30.0 : (node.isCollapsible ? 22.0 : (isBranch ? 24.0 : 26.0))) * z
        let iconTextGap: Float = (node.isCollapsible ? 6.0 : 7.0) * z
        let textX = card.minX + padX + mainIconDim + iconTextGap
        let titleFontSize: Float = (isHub ? 13.5 : 12.5) * z
        let svcDim: Float = 14.0 * z
        let svcGap: Float = 5.0 * z
        let rowGap: Float = 3.0 * z
        let totalContentH = titleFontSize + rowGap + svcDim
        let startY = card.minY + (card.height - totalContentH) * 0.5
        let iconY = startY + titleFontSize + rowGap

        var out: [(NetworkMapServiceCapability, ScreenRect)] = []
        var cx = textX
        for cap in svcs {
            if cx + svcDim > card.maxX - 4.0 * z { break }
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
        viewportRect: ScreenRect,
        scrollbars: ScrollbarLayout
    ) {
        let mouse = UI.mousePos
        let leftDown = UI.isMouseDown(ImGuiMouseButton(ImGuiMouseButton_Left.rawValue))

        if let sbAxis = mapState.draggingScrollbarAxis {
            if leftDown {
                if sbAxis == 1, let h = scrollbars.horizontal {
                    let dx = mouse.x - mapState.scrollbarDragStartMouse.x
                    let worldSpan = max(1.0, h.unionMax - h.unionMin)
                    let minPan = h.unionMin + h.viewSpan * 0.5
                    let maxPan = h.unionMax - h.viewSpan * 0.5
                    let target = mapState.scrollbarDragStartPan.x + (dx / h.trackPixels) * worldSpan
                    mapState.panX = min(maxPan, max(minPan, target))
                    mapState.hasManualCamera = true
                } else if sbAxis == 0, let v = scrollbars.vertical {
                    let dy = mouse.y - mapState.scrollbarDragStartMouse.y
                    let worldSpan = max(1.0, v.unionMax - v.unionMin)
                    let minPan = v.unionMin + v.viewSpan * 0.5
                    let maxPan = v.unionMax - v.viewSpan * 0.5
                    let target = mapState.scrollbarDragStartPan.y + (dy / v.trackPixels) * worldSpan
                    mapState.panY = min(maxPan, max(minPan, target))
                    mapState.hasManualCamera = true
                }
            } else {
                mapState.draggingScrollbarAxis = nil
            }
            return
        }

        if mapState.isDraggingPan {
            if leftDown {
                let dx = mouse.x - mapState.dragStartMouse.x
                let dy = mouse.y - mapState.dragStartMouse.y
                if dx * dx + dy * dy > 9 {
                    mapState.didDragBeyondThreshold = true
                    mapState.hasManualCamera = true
                    mapState.cancelSmoothPan()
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
        // - Native macOS trackpad pinch-to-zoom (`NSEventTypeMagnify`) ZOOMS anchored around the cursor!
        // - Ctrl+Scroll / Cmd+Scroll ZOOMS anchored cleanly around the cursor!
        // - Two-finger scroll (MouseWheel / MouseWheelH WITHOUT Ctrl/Cmd) PANS smoothly in X & Y!
        let pinchDelta = UI.consumePinchMagnification()
        let io = UI.io.pointee
        let wheelY = io.MouseWheel
        let wheelX = io.MouseWheelH
        let isZoomGesture = io.KeyCtrl || io.KeySuper

        if abs(pinchDelta) > 0.0001 {
            mapState.cancelSmoothPan()
            let oldZoom = mapState.zoom
            let clamped = min(max(pinchDelta, -0.5), 0.5)
            let factor = max(0.5, min(2.0, 1.0 + clamped))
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
        } else if isZoomGesture && abs(wheelY) > 0.001 {
            mapState.cancelSmoothPan()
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
            mapState.cancelSmoothPan()
            let panStep: Float = 40.0 / max(0.2, mapState.zoom)
            mapState.panX -= wheelX * panStep
            mapState.panY -= wheelY * panStep
            mapState.hasManualCamera = true
        }
    }

    private func handleViewportMouseDown(
        screenNodes: [RenderedNodeInfo],
        orientButtons: OrientationButtonRects,
        zoomButtons: ZoomButtonRects,
        scrollbars: ScrollbarLayout
    ) {
        let mouse = UI.mousePos
        mapState.didDragBeyondThreshold = false
        if let h = scrollbars.horizontal, h.barRect.contains(mouse) {
            mapState.cancelSmoothPan()
            mapState.isDraggingPan = false
            let arrowW: Float = 16
            let trackMin = h.barRect.minX + arrowW
            let trackMax = h.barRect.maxX - arrowW
            let thumbMin = trackMin + h.grabMin * max(1, trackMax - trackMin)
            let thumbMax = trackMin + h.grabMax * max(1, trackMax - trackMin)
            if mouse.x < trackMin {
                mapState.panX -= 56.0 / max(0.2, mapState.zoom)
                mapState.hasManualCamera = true
            } else if mouse.x > trackMax {
                mapState.panX += 56.0 / max(0.2, mapState.zoom)
                mapState.hasManualCamera = true
            } else if mouse.x >= thumbMin && mouse.x <= thumbMax {
                mapState.draggingScrollbarAxis = 1
                mapState.scrollbarDragStartMouse = mouse
                mapState.scrollbarDragStartPan = ImVec2(mapState.panX, mapState.panY)
            } else {
                // Page scroll toward click point
                let step = h.viewSpan * 0.75
                mapState.panX += (mouse.x < thumbMin ? -step : step)
                mapState.hasManualCamera = true
            }
            return
        }
        if let v = scrollbars.vertical, v.barRect.contains(mouse) {
            mapState.cancelSmoothPan()
            mapState.isDraggingPan = false
            let arrowH: Float = 16
            let trackMin = v.barRect.minY + arrowH
            let trackMax = v.barRect.maxY - arrowH
            let thumbMin = trackMin + v.grabMin * max(1, trackMax - trackMin)
            let thumbMax = trackMin + v.grabMax * max(1, trackMax - trackMin)
            if mouse.y < trackMin {
                mapState.panY -= 56.0 / max(0.2, mapState.zoom)
                mapState.hasManualCamera = true
            } else if mouse.y > trackMax {
                mapState.panY += 56.0 / max(0.2, mapState.zoom)
                mapState.hasManualCamera = true
            } else if mouse.y >= thumbMin && mouse.y <= thumbMax {
                mapState.draggingScrollbarAxis = 0
                mapState.scrollbarDragStartMouse = mouse
                mapState.scrollbarDragStartPan = ImVec2(mapState.panX, mapState.panY)
            } else {
                let step = v.viewSpan * 0.75
                mapState.panY += (mouse.y < thumbMin ? -step : step)
                mapState.hasManualCamera = true
            }
            return
        }
        if scrollbars.cornerRect?.contains(mouse) == true
            || zoomButtons.container.contains(mouse)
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
        snapshot: NetworkMapSnapshot,
        layout: NetworkMapLayout,
        screenNodes: [RenderedNodeInfo],
        orientButtons: OrientationButtonRects,
        zoomButtons: ZoomButtonRects,
        scrollbars: ScrollbarLayout,
        bounds: NetworkMapRect
    ) {
        let mouse = UI.mousePos
        // Pointer click on the map clears keyboard-only focus ring, service-icon focus, and any toolbar widget NavFocus!
        mapState.isKeyboardFocusVisible = false
        mapState.focusedServiceCapability = nil
        CImGui_CancelNavMoveThisFrame()

        if scrollbars.contains(mouse) {
            return
        }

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
            mapState.cancelSmoothPan()
            mapState.zoom = max(0.32, mapState.zoom / 1.18)
            mapState.hasManualCamera = true
            return
        }
        if zoomButtons.fit.contains(mouse) {
            mapState.cancelSmoothPan()
            mapState.hasManualCamera = false
            mapState.fit(bounds: bounds, in: viewportRect.size)
            return
        }
        if zoomButtons.zoomIn.contains(mouse) {
            mapState.cancelSmoothPan()
            mapState.zoom = min(2.2, mapState.zoom * 1.18)
            mapState.hasManualCamera = true
            return
        }
        // Check disclosure triangles and mini 14x14 service icons inside node cards first
        for entry in screenNodes.reversed() {
            guard entry.rect.contains(mouse) else { continue }
            let node = entry.layout.node
            if let triRect = entry.disclosureRect, triRect.contains(mouse) {
                mapState.selectedNodeID = node.id
                mapState.toggleCollapsed(for: node, in: snapshot)
                return
            }
            for (cap, iconRect) in entry.serviceIconRects where iconRect.contains(mouse) {
                mapState.selectedNodeID = node.id
                mapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
                triggerServiceIconAction(capability: cap, on: node)
                return
            }
            break
        }
        if let hit = hitTestNode(at: mouse, screenNodes: screenNodes) {
            mapState.selectedNodeID = hit.id
        } else {
            mapState.selectedNodeID = nil
        }
    }

    /// Launches the default action for a clicked mini service icon inside a Network Map node card.
    private func triggerServiceIconAction(
        capability: NetworkMapServiceCapability,
        on node: NetworkMapNode
    ) {
        if node.kind == .hub {
            switch capability {
            case .afp: state.openAppleShareSettingsWindow()
            case .pap: state.openPrintersWindow()
            case .macIP: state.openMacIPSettingsWindow()
            case .time: state.openTimeSettingsWindow()
            case .router: state.openRouterSettingsWindow()
            case .p2p: state.openP2PSettingsWindow()
            case .ana, .timbuktu, .game, .ppc, .workstation, .other:
                state.openSettingsWindow()
            }
            return
        }

        switch capability {
        case .afp:
            state.connectNetworkMapNodeAFP(node)
        case .pap:
            state.printToNetworkMapNode(node)
        case .ana, .timbuktu:
            state.openRemoteControlForNetworkMapNode(node)
        case .ppc:
            state.openProgramLinkingForNetworkMapNode(node)
        case .game, .macIP, .time, .router, .p2p, .workstation, .other:
            state.openNetworkMapInspector(for: node)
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

    /// Theme-aware contrast knockout rim drawn behind a `5x5pt` packet pulse bead.
    /// Light Platinum uses a crisp `#FFFFFF` knockout; Dark Platinum uses a deep `#141820`
    /// dark-canvas knockout (avoiding a harsh white box on the dark dither canvas).
    private func pulseRimColor(dark: Bool) -> ImU32 {
        dark ? IM_COL32(0x14, 0x18, 0x20, 0xFF) : IM_COL32(0xFF, 0xFF, 0xFF, 0xFF)
    }

    /// Bright fabric-accent core color for a `4x4pt` traveling packet pulse bead.
    /// In Dark Platinum, the core is lifted slightly brighter than the wire's `fabricColor`
    /// so active beads glide cleanly as crisp glowing packets even along a same-fabric spine.
    private func pulseCoreColor(_ fabric: NetworkMapFabric, dark: Bool) -> ImU32 {
        guard dark else { return fabricColor(fabric, dark: false) }
        switch fabric {
        case .etherTalk: return IM_COL32(0x88, 0xB0, 0xFF, 0xFF)
        case .localTalk: return IM_COL32(0xFF, 0xB6, 0x6E, 0xFF)
        case .tcpIP:     return IM_COL32(0xC0, 0xCC, 0xDF, 0xFF)
        case .p2p:       return IM_COL32(0xCC, 0xB3, 0xFF, 0xFF)
        case .router:    return IM_COL32(0xF5, 0xD5, 0x72, 0xFF)
        case .arap:      return IM_COL32(0x74, 0xE6, 0xB4, 0xFF)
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
        case .zoneGroup:
            return icons.networkMap32 != ImTextureID_Invalid ? icons.networkMap32 : icons.appleTalk32
        case .arapClient:
            return icons.modem32
        case .macSystem6:
            return icons.macSystem6_32 != ImTextureID_Invalid ? icons.macSystem6_32 : icons.monitor32
        case .macSystem7:
            return icons.macSystem7_32 != ImTextureID_Invalid ? icons.macSystem7_32 : icons.monitor32
        case .macOS8:
            return icons.finder32 != ImTextureID_Invalid ? icons.finder32 : icons.macOS9_32
        case .macOS9:
            return icons.macOS9_32 != ImTextureID_Invalid ? icons.macOS9_32 : icons.monitor32
        case .macCompact:
            return icons.vintageHardwareIcon32(for: .macCompact)
        case .macPizzaBox:
            return icons.vintageHardwareIcon32(for: .macPizzaBox)
        case .macDesktop:
            return icons.vintageHardwareIcon32(for: .macDesktop)
        case .macBeigeTower:
            return icons.vintageHardwareIcon32(for: .macBeigeTower)
        case .macAllInOne:
            return icons.vintageHardwareIcon32(for: .macAllInOne)
        case .macPowerBook:
            return icons.vintageHardwareIcon32(for: .macPowerBook)
        case .macIMacG3:
            return icons.vintageHardwareIcon32(for: .macIMacG3)
        case .macIBook:
            return icons.vintageHardwareIcon32(for: .macIBook)
        case .macTowerG4:
            return icons.vintageHardwareIcon32(for: .macTowerG4)
        case .macMiniG4:
            return icons.vintageHardwareIcon32(for: .macMiniG4)
        case .appleIIgs:
            return icons.vintageHardwareIcon32(for: .appleIIgs)
        case .fileServer:
            return icons.appleShare32
        case .printer:
            return icons.laserWriter32
        case .imageWriter:
            return icons.imageWriter32 != ImTextureID_Invalid ? icons.imageWriter32 : icons.laserWriter32
        case .styleWriter:
            return icons.styleWriter32 != ImTextureID_Invalid ? icons.styleWriter32 : icons.laserWriter32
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
            if let node {
                if node.rawServiceNames.contains(where: { NetworkMapSnapshot.isImageWriterNBPType($0) }),
                   icons.imageWriter16 != ImTextureID_Invalid {
                    return icons.imageWriter16
                }
                if node.rawServiceNames.contains(where: { VintageHardwareIconCatalog.isStyleWriterOrDeskWriterNBPType($0) }),
                   icons.styleWriter16 != ImTextureID_Invalid {
                    return icons.styleWriter16
                }
            }
            return icons.laserWriter16
        case .ppc: return icons.application16
        case .game: return icons.gameLobby16 != ImTextureID_Invalid ? icons.gameLobby16 : icons.application16
        case .macIP: return icons.macip16
        case .time: return icons.time16
        case .router: return icons.router16
        case .p2p: return icons.peers16
        case .workstation, .other: return ImTextureID_Invalid
        }
    }

    /// Resolves the active droppable node action under the live OS file drag cursor or
    /// in-app drag cursor (from File Browser / Disk Image Browser), or the demo preview override.
    private func resolveLiveDropHoverAction(
        layout: NetworkMapLayout,
        transform: NetworkMapViewportTransform
    ) -> NetworkMapDropAction? {
        if let demo = mapState.demoHoveredDropAction {
            return demo
        }

        // 1. OS-level external file drag hovering over the Network Map canvas
        if let dragPos = UI.externalFileDragPositionInCurrentWindow() {
            let hitPt = NetworkMapPoint(x: Double(dragPos.x), y: Double(dragPos.y))
            guard let hit = NetworkMapDropHitTester.hitTestNode(
                atScreenPoint: hitPt,
                in: layout,
                transform: transform
            ) else {
                return nil
            }
            let dragState = UI.externalFileDragState
            let payload = NetworkMapDropPayloadSummary(
                source: .externalOSFiles,
                filenames: dragState.filenames,
                hasDirectory: dragState.hasDirectory
            )
            let context = state.networkMapDropContext(for: hit.node)
            return NetworkMapDropResolver.resolveAction(
                for: hit.node,
                payload: payload,
                context: context
            )
        }

        // 2. In-app drag from an open AFP File Browser or Disk Image Browser
        if let inAppDrag = state.activeDrag,
           let ptr = UI.pointerPositionInCurrentWindow() {
            let hitPt = NetworkMapPoint(x: Double(ptr.x), y: Double(ptr.y))
            guard let hit = NetworkMapDropHitTester.hitTestNode(
                atScreenPoint: hitPt,
                in: layout,
                transform: transform
            ) else {
                return nil
            }
            let context = state.networkMapDropContext(
                for: hit.node,
                sourceAFPSession: inAppDrag.sourceSession
            )
            return NetworkMapDropResolver.resolveAction(
                for: hit.node,
                payload: inAppDrag.networkMapPayloadSummary,
                context: context
            )
        }

        return nil
    }

    private func drawMap(
        dl: UnsafeMutablePointer<ImDrawList>,
        rect: ScreenRect,
        snapshot: NetworkMapSnapshot,
        layout: NetworkMapLayout,
        screenNodes: [RenderedNodeInfo],
        selectedNodeID: String?,
        activeDropAction: NetworkMapDropAction?,
        orientButtons: OrientationButtonRects,
        zoomButtons: ZoomButtonRects,
        scrollbars: ScrollbarLayout,
        isDark: Bool,
        isActiveWindow: Bool
    ) {
        let x0 = rect.minX.rounded(.down)
        let y0 = rect.minY.rounded(.down)
        let x1 = rect.maxX.rounded(.down)
        let y1 = rect.maxY.rounded(.down)

        // 1. Frameless edge-to-edge Classic Mac 2x2 Dither canvas background (crisp 1:1 screen-space dither)
        CImGui_DrawListPushClipRect(dl, x0, y0, x1, y1, true)
        drawClassicMacDitherBackground(dl: dl, x0: x0, y0: y0, x1: x1, y1: y1, isDark: isDark)

        // Emit ALL world-space map geometry (wires, tap dots, pulses, cards, icons, LEDs, AND text)
        // in crisp 1.0x world coordinates, then apply ONE unified GPU vertex affine transform so
        // every glyph and pixel pans & zooms as a single rigid sheet with zero jumping or swimming!
        let worldVtxStart = CImGui_DrawListGetVtxCount(dl)

        // 2. Pixel-crisp 90° orthogonal wires in 1.0x world space
        for edgeLayout in layout.edges {
            drawOrthogonalEdgeWorld(
                dl: dl,
                edgeLayout: edgeLayout,
                isDark: isDark
            )
        }

        // 3. Crisp 5x5 pixel square tap dots at fabric device taps and interior hub trunk splits (1.0x world space)
        let dotHalf: Float = 2.5
        for dot in layout.tapDots {
            let sx = Float(dot.x)
            let sy = Float(dot.y)
            let col = dot.isTrunk ? trunkColor(dark: isDark) : fabricColor(dot.fabric, dark: isDark)
            CImGui_DrawListAddRectFilled(
                dl,
                sx - dotHalf,
                sy - dotHalf,
                sx + dotHalf,
                sy + dotHalf,
                col
            )
        }

        // 4. Live sleek 5x5pt packet pulses (4x4pt fabric-accent bead + 0.5pt theme-aware rim)
        //    gliding along exact 90° wires in 1.0x world space (matches 5x5pt tap-dot scale)
        let pulseOuterHalf: Float = 2.5
        let pulseCoreHalf: Float = 2.0
        let pulseRim = pulseRimColor(dark: isDark)
        for pulse in mapState.activePulses {
            let worldPt = NetworkMapLayout.interpolate(path: pulse.path, at: pulse.progress)
            let px = Float(worldPt.x)
            let py = Float(worldPt.y)
            let col = pulseCoreColor(pulse.fabric, dark: isDark)
            CImGui_DrawListAddRectFilled(
                dl,
                px - pulseOuterHalf,
                py - pulseOuterHalf,
                px + pulseOuterHalf,
                py + pulseOuterHalf,
                pulseRim
            )
            CImGui_DrawListAddRectFilled(
                dl,
                px - pulseCoreHalf,
                py - pulseCoreHalf,
                px + pulseCoreHalf,
                py + pulseCoreHalf,
                col
            )
        }

        // 5. Ultra-clean Platinum node cards in 1.0x world space
        for entry in screenNodes {
            let node = entry.layout.node
            let isDropTarget = (activeDropAction?.targetNodeID == node.id)
            let isSelected = (node.id == selectedNodeID) || isDropTarget
            let focusedSvc: NetworkMapServiceCapability? =
                (isSelected && !isDropTarget && mapState.isKeyboardFocusVisible && isActiveWindow)
                ? mapState.focusedServiceCapability
                : nil
            let showCardFocus = (isSelected && mapState.isKeyboardFocusVisible && isActiveWindow && focusedSvc == nil)
                || isDropTarget
            drawNodeCardWorld(
                dl: dl,
                layoutNode: entry.layout,
                isCollapsed: layout.isNodeCollapsed(node.id),
                isSelected: isSelected,
                showKeyboardFocus: showCardFocus,
                isDropTarget: isDropTarget,
                focusedServiceCapability: focusedSvc,
                ledMode: mapState.nodeLEDs[node.id]?.mode,
                isDark: isDark,
                isActiveWindow: isActiveWindow || isDropTarget
            )
        }

        // Transform ALL world-space vertices (cards, borders, icons, LEDs, wires, AND text glyphs) together!
        let cx = rect.minX + rect.size.x * 0.5
        let cy = rect.minY + rect.size.y * 0.5
        CImGui_DrawListTransformVertices(dl, worldVtxStart, cx, cy, mapState.panX, mapState.panY, mapState.zoom)

        // 6. Compact Platinum orientation toggle (`Top-Down` | `Left-to-Right`) beside zoom strip
        drawOrientationControls(dl: dl, buttons: orientButtons, isDark: isDark, isActiveWindow: isActiveWindow)

        // 7. Crisp Classic Mac Platinum icon zoom controls (`Zoom Out` | `Fit to Window` | `Zoom In`) inside canvas
        drawZoomControls(dl: dl, buttons: zoomButtons, isDark: isDark, isActiveWindow: isActiveWindow)

        // 7b. Vertical CDEF 24 Platinum scrollbar hugs the right edge (horizontal lives in bottom WDEF bar)
        if let v = scrollbars.vertical {
            platinum_draw_scrollbar(
                dl,
                Int32(v.barRect.minX.rounded()),
                Int32(v.barRect.minY.rounded()),
                Int32(v.barRect.maxX.rounded()),
                Int32(v.barRect.maxY.rounded()),
                0, // 0 = vertical
                v.grabMin,
                v.grabMax,
                isActiveWindow,
                mapState.draggingScrollbarAxis == 0,
                0,
                isActiveWindow
            )
        }

        // 8. Classic Mac Platinum drag-target placard (takes precedence during active drag),
        //    or instant Platinum tooltip for service icons, orientation, and zoom buttons
        if let dropAction = activeDropAction,
           let targetEntry = screenNodes.first(where: { $0.layout.id == dropAction.targetNodeID }) {
            drawPlatinumTooltip(
                dl: dl,
                anchor: targetEntry.rect,
                bounds: rect,
                icon: ImTextureID_Invalid,
                title: dropAction.placardTitle,
                subtitle: "",
                isDark: isDark
            )
        } else {
            drawHoverTooltipIfNeeded(
                dl: dl,
                canvasRect: rect,
                snapshot: snapshot,
                layout: layout,
                screenNodes: screenNodes,
                orientButtons: orientButtons,
                zoomButtons: zoomButtons,
                isDark: isDark
            )
        }

        CImGui_DrawListPopClipRect(dl)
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

    private func drawOrthogonalEdgeWorld(
        dl: UnsafeMutablePointer<ImDrawList>,
        edgeLayout: NetworkMapEdgeLayout,
        isDark: Bool
    ) {
        let pts = edgeLayout.points
        guard pts.count >= 2 else { return }
        let color = edgeLayout.edge.isTrunk
            ? trunkColor(dark: isDark)
            : fabricColor(edgeLayout.edge.fabric, dark: isDark)
        let half: Float = 1.0

        for i in 0..<(pts.count - 1) {
            let ax = Float(pts[i].x)
            let ay = Float(pts[i].y)
            let bx = Float(pts[i + 1].x)
            let by = Float(pts[i + 1].y)

            switch edgeLayout.edge.style {
            case .solid:
                if abs(ay - by) <= 0.5 {
                    let minX = min(ax, bx) - half
                    let maxX = max(ax, bx) + half
                    CImGui_DrawListAddRectFilled(dl, minX, ay - half, maxX, ay + half, color)
                } else {
                    let minY = min(ay, by) - half
                    let maxY = max(ay, by) + half
                    CImGui_DrawListAddRectFilled(dl, ax - half, minY, ax + half, maxY, color)
                }

            case .dashed:
                // Direct remote/tunnel/dial-in link (Direct P2P, AURP Router, ARAP Dial-In):
                // Crisp ~5-6pt rectangular dashes with ~3.5pt gaps (clearly distinct from 2x2pt dots).
                drawSymmetricDashSegment(
                    dl: dl,
                    ax: ax, ay: ay, bx: bx, by: by,
                    targetPeriod: 8.5,
                    gap: 3.5,
                    minCount: 2,
                    minMark: 3.5,
                    halfLo: half,
                    halfHi: half,
                    color: color
                )

            case .dotted:
                // Indirect Relayed P2P peer (`isRelayed == true`):
                // Crisp 2x2pt square dots with ~3pt open gaps (flush on bar corner via tapStart).
                drawSquareDotSegment(
                    dl: dl,
                    ax: ax, ay: ay, bx: bx, by: by,
                    dotSize: 2.0,
                    targetPeriod: 5.0,
                    targetGap: 3.0,
                    minCount: 3,
                    alignStartToBar: edgeLayout.tapStart,
                    halfLo: half,
                    halfHi: half,
                    color: color
                )
            }
        }
    }

    /// Draws an exact integer count of symmetric rectangular dashes along a strictly orthogonal
    /// segment so both endpoints anchor cleanly with crisp 0.5pt-aligned Retina edges.
    private func drawSymmetricDashSegment(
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
        let start = isHorizontal ? min(ax, bx) : min(ay, by)
        let end = isHorizontal ? max(ax, bx) : max(ay, by)
        let len = end - start
        guard len >= 1.0 else { return }

        let count = max(minCount, Int(((len + gap) / max(3.0, targetPeriod)).rounded()))
        let mark = (len - Float(count - 1) * gap) / Float(count)
        if mark < minMark {
            if isHorizontal {
                CImGui_DrawListAddRectFilled(dl, start, ay - halfLo, end, ay + halfHi, color)
            } else {
                CImGui_DrawListAddRectFilled(dl, ax - halfLo, start, ax + halfHi, end, color)
            }
            return
        }

        for i in 0..<count {
            let rawS0 = start + Float(i) * (mark + gap)
            let rawS1 = (i == count - 1) ? end : (rawS0 + mark)
            let s0 = (rawS0 * 2.0).rounded() * 0.5
            let s1 = (rawS1 * 2.0).rounded() * 0.5
            guard s1 > s0 else { continue }
            if isHorizontal {
                CImGui_DrawListAddRectFilled(dl, s0, ay - halfLo, s1, ay + halfHi, color)
            } else {
                CImGui_DrawListAddRectFilled(dl, ax - halfLo, s0, ax + halfHi, s1, color)
            }
        }
    }

    /// Draws an exact integer count of crisp fixed-size square dots (`dotSize x dotSize`, e.g. 2x2pt)
    /// along a strictly orthogonal segment, adjusting only the open gap between dots so both endpoints
    /// align cleanly without stretching dots into rectangular dashes.
    ///
    /// When `alignStartToBar` is `true` (a stub branching off a perpendicular solid distribution bar),
    /// dot 0 aligns flush on the 2x2pt bar corner `[start - halfLo, start + halfHi]` so no awkward
    /// 1pt nub protrudes from the bar.
    private func drawSquareDotSegment(
        dl: UnsafeMutablePointer<ImDrawList>,
        ax: Float, ay: Float, bx: Float, by: Float,
        dotSize: Float,
        targetPeriod: Float,
        targetGap: Float,
        minCount: Int,
        alignStartToBar: Bool,
        halfLo: Float,
        halfHi: Float,
        color: ImU32
    ) {
        let isHorizontal = abs(ay - by) <= 0.5
        let rawStart = isHorizontal ? min(ax, bx) : min(ay, by)
        let rawEnd = isHorizontal ? max(ax, bx) : max(ay, by)
        let sStart = alignStartToBar ? (rawStart - halfLo) : rawStart
        let sEnd = rawEnd
        let span = sEnd - sStart
        guard span >= 1.0 else { return }

        // Ensure at least two dots with a visible >= 1pt gap can fit; otherwise draw a solid flush segment.
        let maxFittingCount = Int(((span + 1.0) / (dotSize + 1.0)).rounded(.down))
        guard maxFittingCount >= 2 else {
            if isHorizontal {
                CImGui_DrawListAddRectFilled(dl, rawStart, ay - halfLo, rawEnd, ay + halfHi, color)
            } else {
                CImGui_DrawListAddRectFilled(dl, ax - halfLo, rawStart, ax + halfHi, rawEnd, color)
            }
            return
        }

        let desiredCount = max(minCount, Int(((span + targetGap) / max(3.0, targetPeriod)).rounded()))
        let count = min(maxFittingCount, max(2, desiredCount))
        let actualGap = (span - Float(count) * dotSize) / Float(count - 1)

        for i in 0..<count {
            let rawS0: Float = (i == count - 1)
                ? (sEnd - dotSize)
                : (sStart + Float(i) * (dotSize + actualGap))
            // Snap to 0.5pt (exact 1px at 2x Retina) while keeping every dot a crisp dotSize x dotSize square.
            let s0 = (rawS0 * 2.0).rounded() * 0.5
            let s1 = s0 + dotSize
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

    private func drawNodeCardWorld(
        dl: UnsafeMutablePointer<ImDrawList>,
        layoutNode: NetworkMapNodeLayout,
        isCollapsed: Bool,
        isSelected: Bool,
        showKeyboardFocus: Bool,
        isDropTarget: Bool = false,
        focusedServiceCapability: NetworkMapServiceCapability?,
        ledMode: NetworkMapLEDMode?,
        isDark: Bool,
        isActiveWindow: Bool
    ) {
        let node = layoutNode.node
        let x0 = Float(layoutNode.rect.minX)
        let y0 = Float(layoutNode.rect.minY)
        let x1 = Float(layoutNode.rect.maxX)
        let y1 = Float(layoutNode.rect.maxY)
        let h = y1 - y0

        let isHub = (node.kind == .hub)
        let isGateway = node.kind.isBranch

        // 1px stepped pixel-notched Classic Mac OS 9 drop shadow (zero anti-aliased rounding!)
        let dropX: Float = 2.0
        let dropY: Float = 2.0
        let dropCol: ImU32 = isDark ? IM_COL32(0x00, 0x00, 0x00, 0x72) : IM_COL32(0x00, 0x00, 0x00, 0x29)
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
            if isGateway {
                // Preserve the gateway's fabric-tinted Platinum surface (slightly brightened when selected)
                // so LocalTalk stays warm amber, EtherTalk stays cool blue, and P2P stays soft violet!
                let fcU32 = fabricColor(node.fabric, dark: isDark)
                let fcRGB: (Float, Float, Float) = (
                    Float(fcU32 & 0xFF) / 255.0,
                    Float((fcU32 >> 8) & 0xFF) / 255.0,
                    Float((fcU32 >> 16) & 0xFF) / 255.0
                )
                let gwBase: (Float, Float, Float) = isDark
                    ? (0x2B as Float / 255.0, 0x2E as Float / 255.0, 0x38 as Float / 255.0)
                    : (0xF4 as Float / 255.0, 0xF4 as Float / 255.0, 0xF7 as Float / 255.0)
                fillCol = blendU32(base: gwBase, tint: fcRGB, factor: isDark ? 0.22 : 0.16)
                if isActiveWindow {
                    let acc = UI.platinumHighlightColor
                    let accentRGB = (acc.x, acc.y, acc.z)
                    if isDark {
                        let brightAccent: (Float, Float, Float) = (
                            min(1.0, acc.x * 1.15 + 0.22),
                            min(1.0, acc.y * 1.15 + 0.22),
                            min(1.0, acc.z * 1.15 + 0.22)
                        )
                        borderCol = blendU32(base: brightAccent, tint: brightAccent, factor: 1.0)
                        topLeftBevel = blendU32(base: gwBase, tint: brightAccent, factor: 0.32)
                        botRightBevel = IM_COL32(0x00, 0x00, 0x00, 0x66)
                        titleCol = IM_COL32(0xF6, 0xF8, 0xFF, 0xFF)
                    } else {
                        borderCol = blendU32(base: (0.0, 0.0, 0.0), tint: accentRGB, factor: 0.85)
                        topLeftBevel = IM_COL32(0xFF, 0xFF, 0xFF, 0xCC)
                        botRightBevel = blendU32(base: gwBase, tint: fcRGB, factor: 0.36)
                        titleCol = IM_COL32(0x0E, 0x16, 0x33, 0xFF)
                    }
                } else {
                    borderCol = isDark ? IM_COL32(0x6E, 0x72, 0x86, 0xFF) : IM_COL32(0x66, 0x66, 0x6E, 0xFF)
                    topLeftBevel = isDark ? IM_COL32(0xFF, 0xFF, 0xFF, 0x1A) : IM_COL32(0xFF, 0xFF, 0xFF, 0xB3)
                    botRightBevel = isDark ? IM_COL32(0x00, 0x00, 0x00, 0x59) : IM_COL32(0x00, 0x00, 0x00, 0x1F)
                    titleCol = isDark ? IM_COL32(0xDC, 0xDF, 0xEA, 0xFF) : IM_COL32(0x22, 0x22, 0x28, 0xFF)
                }
            } else if isActiveWindow {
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
                borderCol = isDark ? IM_COL32(0x55, 0x5A, 0x6E, 0xFF) : IM_COL32(0x22, 0x22, 0x22, 0xFF)
                topLeftBevel = isDark ? IM_COL32(0xFF, 0xFF, 0xFF, 0x1A) : IM_COL32(0xFF, 0xFF, 0xFF, 0xB3)
                botRightBevel = isDark ? IM_COL32(0x00, 0x00, 0x00, 0x59) : IM_COL32(0x00, 0x00, 0x00, 0x1F)
            } else if isGateway {
                // Subtle fabric-matched Platinum surface tint (11% Light / 15% Dark) with identical neutral border
                let fcU32 = fabricColor(node.fabric, dark: isDark)
                let fcRGB: (Float, Float, Float) = (
                    Float(fcU32 & 0xFF) / 255.0,
                    Float((fcU32 >> 8) & 0xFF) / 255.0,
                    Float((fcU32 >> 16) & 0xFF) / 255.0
                )
                let gwBase: (Float, Float, Float) = isDark
                    ? (0x25 as Float / 255.0, 0x27 as Float / 255.0, 0x30 as Float / 255.0)
                    : (0xEC as Float / 255.0, 0xEC as Float / 255.0, 0xEF as Float / 255.0)
                fillCol = blendU32(base: gwBase, tint: fcRGB, factor: isDark ? 0.15 : 0.11)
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

        // Keyboard-only `focus-visible` or active drag-drop target 2px Platinum Appearance Manager focus ring
        if showKeyboardFocus {
            let ringCol = UI.colorU32(UI.platinumFocusRingColor)
            CImGui_DrawListAddRectFilled(dl, x0 - 1, y0 - 2, x1 + 1, y0, ringCol)
            CImGui_DrawListAddRectFilled(dl, x0 - 1, y1, x1 + 1, y1 + 2, ringCol)
            CImGui_DrawListAddRectFilled(dl, x0 - 2, y0 - 1, x0, y1 + 1, ringCol)
            CImGui_DrawListAddRectFilled(dl, x1, y0 - 1, x1 + 2, y1 + 1, ringCol)
            if isDropTarget {
                // Authentic Mac OS 8/9 Appearance Manager 1px outer accent halo pixel-stepped cleanly outside the ring
                let outerHaloCol = UI.platinumHighlightU32(alpha: isDark ? 170 : 125)
                CImGui_DrawListAddRectFilled(dl, x0 - 2, y0 - 3, x1 + 2, y0 - 2, outerHaloCol)
                CImGui_DrawListAddRectFilled(dl, x0 - 2, y1 + 2, x1 + 2, y1 + 3, outerHaloCol)
                CImGui_DrawListAddRectFilled(dl, x0 - 3, y0 - 2, x0 - 2, y1 + 2, outerHaloCol)
                CImGui_DrawListAddRectFilled(dl, x1 + 2, y0 - 2, x1 + 3, y1 + 2, outerHaloCol)
            }
        }

        // 7x7 pixelated circle Classic Mac LED jewel in exact 1.0x world space (transformed with card!)
        drawPixelCircleLED(
            dl: dl,
            x: x1 - 12.0,
            y: y0 + 4.0,
            pixelScale: 1.0,
            mode: ledMode,
            isDark: isDark
        )

        // Optional Classic Mac OS 8/9 CDEF 4 disclosure triangle on collapsible branch cards
        if node.isCollapsible {
            let triLeft = Int32((x0 + 4.0).rounded())
            let triTop = Int32((y0 + (h - 12.0) * 0.5).rounded())
            platinum_draw_disclosure_triangle(
                dl,
                triLeft,
                triTop,
                triLeft + 12,
                triTop + 12,
                !isCollapsed,
                isActiveWindow,
                false
            )
        }

        // Left pixel-art 32x32 icon in 1.0x world space (transformed coherently with card!)
        let padX: Float = node.isCollapsible ? 19.0 : 8.0
        let baseIconDim: Float = isHub ? 30.0 : (node.isCollapsible ? 22.0 : (isGateway ? 24.0 : 26.0))
        let iconTextGap: Float = node.isCollapsible ? 6.0 : 7.0
        let iconX = x0 + padX
        let iconY = y0 + (h - baseIconDim) * 0.5
        let tex = Self.iconTexture(for: node.icon, dark: isDark)
        if tex != ImTextureID_Invalid {
            CImGui_DrawListAddImage(
                dl,
                tex,
                iconX,
                iconY,
                iconX + baseIconDim,
                iconY + baseIconDim,
                IM_COL32(0xFF, 0xFF, 0xFF, 0xFF)
            )
        }

        // Right column: Title + optional collapsed descendant summary OR frameless 14x14 service icons
        let textX = iconX + baseIconDim + iconTextGap
        let titleFont = AppFonts.charcoalSmall ?? AppFonts.charcoal
        let subFont = AppFonts.geneva ?? AppFonts.genevaList ?? titleFont
        let baseTitleSize: Float = isHub ? 13.5 : 12.5
        let collapsedSubText: String? = (isCollapsed && node.isCollapsible) ? node.collapsedSummary : nil
        let showCollapsedSummary = (collapsedSubText?.isEmpty == false)
        let svcs = showCollapsedSummary ? [] : node.visibleCardServices
        let hasSvcs = !svcs.isEmpty
        let svcDim: Float = 14.0
        let svcGap: Float = 5.0
        let rowGap: Float = 3.0
        let subFontSize: Float = 11.0
        let subRowGap: Float = 2.0

        let titleY: Float
        let svcIconY: Float
        let subY: Float
        if showCollapsedSummary {
            let totalContentH = baseTitleSize + subRowGap + subFontSize
            titleY = y0 + (h - totalContentH) * 0.5
            subY = titleY + baseTitleSize + subRowGap
            svcIconY = 0
        } else if hasSvcs {
            let totalContentH = baseTitleSize + rowGap + svcDim
            titleY = y0 + (h - totalContentH) * 0.5
            svcIconY = titleY + baseTitleSize + rowGap
            subY = 0
        } else {
            titleY = y0 + (h - baseTitleSize) * 0.5
            svcIconY = 0
            subY = 0
        }

        let worldTextAvailW = max(18.0, Float(layoutNode.rect.width) - padX - baseIconDim - iconTextGap - 15.0)
        let baseScaleRatio = baseTitleSize / 13.0
        let clippedTitle = truncateText(node.title, maxWidth: worldTextAvailW / baseScaleRatio, font: titleFont)
        clippedTitle.withCString { cstr in
            CImGui_DrawListAddTextUnclipped(dl, titleFont, baseTitleSize, textX, titleY, titleCol, cstr)
        }

        if let summary = collapsedSubText, !summary.isEmpty {
            let summaryCol: ImU32 = isSelected
                ? (isDark ? IM_COL32(0xD8, 0xDF, 0xF2, 0xFF) : IM_COL32(0x1E, 0x2A, 0x4E, 0xFF))
                : (isDark ? IM_COL32(0xB0, 0xB6, 0xC8, 0xFF) : IM_COL32(0x46, 0x48, 0x52, 0xFF))
            let subScaleRatio = subFontSize / 12.0
            let clippedSub = truncateText(summary, maxWidth: (worldTextAvailW + 6.0) / subScaleRatio, font: subFont)
            clippedSub.withCString { cstr in
                CImGui_DrawListAddTextUnclipped(dl, subFont, subFontSize, textX, subY, summaryCol, cstr)
            }
        }

        if hasSvcs {
            var sx = textX
            for cap in svcs {
                if sx + svcDim > x1 - 4.0 { break }
                let svcTex = Self.serviceIconTexture(for: cap, node: node)
                if svcTex != ImTextureID_Invalid {
                    if focusedServiceCapability == cap {
                        let ringCol = UI.colorU32(UI.platinumFocusRingColor)
                        CImGui_DrawListAddRectFilled(dl, sx - 2, svcIconY - 2, sx + svcDim + 2, svcIconY - 1, ringCol)
                        CImGui_DrawListAddRectFilled(dl, sx - 2, svcIconY + svcDim + 1, sx + svcDim + 2, svcIconY + svcDim + 2, ringCol)
                        CImGui_DrawListAddRectFilled(dl, sx - 2, svcIconY - 1, sx - 1, svcIconY + svcDim + 1, ringCol)
                        CImGui_DrawListAddRectFilled(dl, sx + svcDim + 1, svcIconY - 1, sx + svcDim + 2, svcIconY + svcDim + 1, ringCol)
                    }
                    CImGui_DrawListAddImage(
                        dl,
                        svcTex,
                        sx,
                        svcIconY,
                        sx + svcDim,
                        svcIconY + svcDim,
                        IM_COL32(0xFF, 0xFF, 0xFF, 0xFF)
                    )
                }
                sx += svcDim + svcGap
            }
        }
    }

    /// Draws the exact 7x7 pixelated circle Classic Mac LED jewel (`led-pixelcircle`, zero anti-aliasing):
    /// - Outer 7x7 stepped 1px ring (`2..4` on y=0 & y=6, `1` & `5` on y=1 & y=5, `0` & `6` on y=2..4)
    /// - Inner stepped fill (`2..4` on y=1 & y=5, `1..5` on y=2..4)
    /// - Crisp 1x1 specular highlight glint pixel at `(x+2, y+2)`
    private func drawPixelCircleLED(
        dl: UnsafeMutablePointer<ImDrawList>,
        x: Float,
        y: Float,
        pixelScale s: Float,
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

        // Outer 7x7 stepped ring scaled smoothly in exact lockstep with camera zoom
        CImGui_DrawListAddRectFilled(dl, x + 2 * s, y + 0 * s, x + 5 * s, y + 1 * s, outline)
        CImGui_DrawListAddRectFilled(dl, x + 2 * s, y + 6 * s, x + 5 * s, y + 7 * s, outline)
        CImGui_DrawListAddRectFilled(dl, x + 1 * s, y + 1 * s, x + 2 * s, y + 2 * s, outline)
        CImGui_DrawListAddRectFilled(dl, x + 5 * s, y + 1 * s, x + 6 * s, y + 2 * s, outline)
        CImGui_DrawListAddRectFilled(dl, x + 1 * s, y + 5 * s, x + 2 * s, y + 6 * s, outline)
        CImGui_DrawListAddRectFilled(dl, x + 5 * s, y + 5 * s, x + 6 * s, y + 6 * s, outline)
        CImGui_DrawListAddRectFilled(dl, x + 0 * s, y + 2 * s, x + 1 * s, y + 5 * s, outline)
        CImGui_DrawListAddRectFilled(dl, x + 6 * s, y + 2 * s, x + 7 * s, y + 5 * s, outline)

        // Inner stepped fill
        CImGui_DrawListAddRectFilled(dl, x + 2 * s, y + 1 * s, x + 5 * s, y + 2 * s, fill)
        CImGui_DrawListAddRectFilled(dl, x + 1 * s, y + 2 * s, x + 6 * s, y + 5 * s, fill)
        CImGui_DrawListAddRectFilled(dl, x + 2 * s, y + 5 * s, x + 5 * s, y + 6 * s, fill)

        // Crisp 1x1 specular highlight glint at (x+2, y+2)
        CImGui_DrawListAddRectFilled(dl, x + 2 * s, y + 2 * s, x + 3 * s, y + 3 * s, glint)
    }

    // MARK: - Compact Orientation Toggle & Classic Mac Platinum Icon Zoom Controls

    private func drawBevelIconSegment(
        dl: UnsafeMutablePointer<ImDrawList>,
        rect r: ScreenRect,
        icon: ImTextureID,
        isSelected: Bool,
        isLeftCap: Bool,
        isDark: Bool,
        isActiveWindow: Bool
    ) {
        let l = Int32(r.minX.rounded())
        let t = Int32(r.minY.rounded())
        let rr = Int32(r.maxX.rounded())
        let b = Int32(r.maxY.rounded())

        platinum_draw_bevel_button(dl, l, t, rr, b, isActiveWindow, isSelected && isActiveWindow, isSelected, 0)

        if isSelected && isActiveWindow {
            let accent = UI.platinumHighlightColor
            let acc = (accent.x, accent.y, accent.z)
            let fillCol: ImU32
            let tlShadow: ImU32
            let brHighlight: ImU32

            if isDark {
                let darkBase: (Float, Float, Float) = (0.145, 0.155, 0.200)
                let darkShade: (Float, Float, Float) = (0.075, 0.082, 0.110)
                let brightAcc: (Float, Float, Float) = (
                    min(1.0, acc.0 * 1.15 + 0.18),
                    min(1.0, acc.1 * 1.15 + 0.18),
                    min(1.0, acc.2 * 1.15 + 0.18)
                )
                fillCol = blendU32(base: darkBase, tint: acc, factor: 0.36)
                tlShadow = blendU32(base: darkShade, tint: acc, factor: 0.20)
                brHighlight = blendU32(base: darkBase, tint: brightAcc, factor: 0.44)
            } else {
                let lightPressed: (Float, Float, Float) = (0.76, 0.77, 0.80)
                let darkEdge: (Float, Float, Float) = (0.34, 0.35, 0.40)
                let lightEdge: (Float, Float, Float) = (0.94, 0.95, 0.98)
                fillCol = blendU32(base: lightPressed, tint: acc, factor: 0.36)
                tlShadow = blendU32(base: darkEdge, tint: acc, factor: 0.42)
                brHighlight = blendU32(base: lightEdge, tint: acc, factor: 0.20)
            }

            let ix0 = r.minX + 1
            let iy0 = r.minY + 1
            let ix1 = r.maxX - 1
            let iy1 = r.maxY - 1
            CImGui_DrawListAddRectFilled(dl, ix0, iy0, ix1, iy1, fillCol)
            CImGui_DrawListAddRectFilled(dl, ix0, iy0, ix1, iy0 + 1, tlShadow)
            CImGui_DrawListAddRectFilled(dl, ix0, iy0, ix0 + 1, iy1, tlShadow)
            CImGui_DrawListAddRectFilled(dl, ix0 + 1, iy1 - 1, ix1, iy1, brHighlight)
            CImGui_DrawListAddRectFilled(dl, ix1 - 1, iy0 + 1, ix1, iy1, brHighlight)
        }

        if !isLeftCap {
            let seamCol: ImU32 = !isActiveWindow
                ? (isDark ? IM_COL32(0x46, 0x48, 0x52, 0xFF) : IM_COL32(0x99, 0x99, 0x99, 0xFF))
                : (isDark ? IM_COL32(0x12, 0x13, 0x18, 0xFF) : IM_COL32(0x44, 0x44, 0x44, 0xFF))
            CImGui_DrawListAddRectFilled(dl, r.minX, r.minY + 1, r.minX + 1, r.maxY - 1, seamCol)
        }

        if icon != ImTextureID_Invalid {
            let iconSize: Float = 16
            let pressShift: Float = (isSelected && isActiveWindow) ? 1.0 : 0.0
            let ix = (r.minX + (r.width - iconSize) * 0.5).rounded() + pressShift
            let iy = (r.minY + (r.height - iconSize) * 0.5).rounded() + pressShift
            let iconTint: ImU32 = !isActiveWindow ? 0x99FFFFFF : 0xFFFFFFFF
            CImGui_DrawListAddImage(dl, icon, ix, iy, ix + iconSize, iy + iconSize, iconTint)
        }
    }

    private func drawOrientationControls(
        dl: UnsafeMutablePointer<ImDrawList>,
        buttons: OrientationButtonRects,
        isDark: Bool,
        isActiveWindow: Bool
    ) {
        let icons = SystemIconTextures.shared
        drawBevelIconSegment(
            dl: dl,
            rect: buttons.topDown,
            icon: icons.mapTopDown16(dark: isDark),
            isSelected: mapState.orientation == .topDown,
            isLeftCap: true,
            isDark: isDark,
            isActiveWindow: isActiveWindow
        )
        drawBevelIconSegment(
            dl: dl,
            rect: buttons.leftToRight,
            icon: icons.mapLeftRight16(dark: isDark),
            isSelected: mapState.orientation == .leftToRight,
            isLeftCap: false,
            isDark: isDark,
            isActiveWindow: isActiveWindow
        )
    }

    private func drawZoomControls(
        dl: UnsafeMutablePointer<ImDrawList>,
        buttons: ZoomButtonRects,
        isDark: Bool,
        isActiveWindow: Bool
    ) {
        let icons = SystemIconTextures.shared
        let mouse = UI.mousePos
        let leftDown = UI.isMouseDown(ImGuiMouseButton(ImGuiMouseButton_Left.rawValue))
        drawBevelIconSegment(
            dl: dl,
            rect: buttons.zoomOut,
            icon: icons.mapZoomOut16(dark: isDark),
            isSelected: leftDown && buttons.zoomOut.contains(mouse),
            isLeftCap: true,
            isDark: isDark,
            isActiveWindow: isActiveWindow
        )
        drawBevelIconSegment(
            dl: dl,
            rect: buttons.fit,
            icon: icons.mapZoomFit16(dark: isDark),
            isSelected: leftDown && buttons.fit.contains(mouse),
            isLeftCap: false,
            isDark: isDark,
            isActiveWindow: isActiveWindow
        )
        drawBevelIconSegment(
            dl: dl,
            rect: buttons.zoomIn,
            icon: icons.mapZoomIn16(dark: isDark),
            isSelected: leftDown && buttons.zoomIn.contains(mouse),
            isLeftCap: false,
            isDark: isDark,
            isActiveWindow: isActiveWindow
        )
    }

    // MARK: - Instant Classic Mac Platinum Tooltip (Service Icons, Orientation & Zoom Controls)

    private func drawHoverTooltipIfNeeded(
        dl: UnsafeMutablePointer<ImDrawList>,
        canvasRect: ScreenRect,
        snapshot: NetworkMapSnapshot,
        layout: NetworkMapLayout,
        screenNodes: [RenderedNodeInfo],
        orientButtons: OrientationButtonRects,
        zoomButtons: ZoomButtonRects,
        isDark: Bool
    ) {
        // When keyboard-tabbing onto a mini service icon, show its 1-line Platinum tooltip even without mouse hover!
        if mapState.isKeyboardFocusVisible,
           let selID = mapState.selectedNodeID,
           let focusedCap = mapState.focusedServiceCapability,
           let entry = screenNodes.first(where: { $0.layout.id == selID }),
           let (_, iconRect) = entry.serviceIconRects.first(where: { $0.capability == focusedCap }) {
            let detail = Self.serviceTooltipDetail(for: entry.layout.node, capability: focusedCap, snapshot: snapshot)
            drawPlatinumTooltip(
                dl: dl,
                anchor: iconRect,
                bounds: canvasRect,
                icon: ImTextureID_Invalid,
                title: detail.title,
                subtitle: "",
                isDark: isDark
            )
            return
        }

        let mouse = UI.mousePos
        guard canvasRect.contains(mouse) else { return }

        // Orientation button tooltips (concise 1-line text)
        if orientButtons.topDown.contains(mouse) {
            drawPlatinumTooltip(
                dl: dl,
                anchor: orientButtons.topDown,
                bounds: canvasRect,
                icon: ImTextureID_Invalid,
                title: "Top-Down Layout",
                subtitle: "",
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
                subtitle: "",
                isDark: isDark
            )
            return
        }

        // Zoom control tooltips (concise 1-line text)
        if zoomButtons.zoomOut.contains(mouse) {
            drawPlatinumTooltip(
                dl: dl,
                anchor: zoomButtons.zoomOut,
                bounds: canvasRect,
                icon: ImTextureID_Invalid,
                title: "Zoom Out (-)",
                subtitle: "",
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
                subtitle: "",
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
                subtitle: "",
                isDark: isDark
            )
            return
        }

        // Check if hovering a disclosure triangle or frameless 14x14 service icon inside any node card
        for entry in screenNodes.reversed() {
            guard entry.rect.contains(mouse) else { continue }
            let node = entry.layout.node
            if let triRect = entry.disclosureRect, triRect.contains(mouse) {
                ImGui.SetMouseCursor(ImGuiMouseCursor(ImGuiMouseCursor_Hand.rawValue))
                let isCollapsed = layout.isNodeCollapsed(node.id)
                let tipTitle: String
                if isCollapsed, let summary = node.collapsedSummary, !summary.isEmpty {
                    tipTitle = "Expand \(node.title) (\(summary))"
                } else {
                    tipTitle = isCollapsed ? "Expand \(node.title)" : "Collapse \(node.title)"
                }
                drawPlatinumTooltip(
                    dl: dl,
                    anchor: triRect,
                    bounds: canvasRect,
                    icon: ImTextureID_Invalid,
                    title: tipTitle,
                    subtitle: "",
                    isDark: isDark
                )
                return
            }
            for (cap, iconRect) in entry.serviceIconRects {
                if iconRect.contains(mouse) {
                    ImGui.SetMouseCursor(ImGuiMouseCursor(ImGuiMouseCursor_Hand.rawValue))
                    let detail = Self.serviceTooltipDetail(for: entry.layout.node, capability: cap, snapshot: snapshot)
                    drawPlatinumTooltip(
                        dl: dl,
                        anchor: iconRect,
                        bounds: canvasRect,
                        icon: ImTextureID_Invalid,
                        title: detail.title,
                        subtitle: "",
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
                return ("Remote Control (ANA)", "Apple Network Assistant, \(os)")
            }
            return ("Remote Control (ANA)", "Apple Network Assistant, Observe & Control")

        case .timbuktu:
            return ("Timbuktu Remote Control", "Observe & Control via Timbuktu")

        case .pap:
            if node.kind == .hub {
                return ("PAP Print Server", "Virtual LaserWriter & CUPS Bridge Active")
            }
            return ("PAP Printing", "AppleTalk Printer, Ready via PAP")

        case .ppc:
            return ("Program Linking (PPC)", "Remote Apple Events & Program Linking")

        case .game:
            if let first = node.gameLobbies.first {
                let extra = node.gameLobbies.count > 1 ? " (+\(node.gameLobbies.count - 1))" : ""
                let zoneSuffix = (!first.zone.isEmpty && first.zone != "*") ? " (\(first.zone))" : ""
                let title = "\(first.gameTitle)\(extra)\(zoneSuffix)"
                let allTitles = node.gameLobbies.map(\.gameTitle).joined(separator: ", ")
                let activeLatency = node.gameLatency ?? first.latency
                let subtitle: String
                if let lat = activeLatency {
                    let risk = lat.isLockstepStallRisk ? ", Lockstep risk" : ""
                    subtitle = "\(allTitles), \(lat.compactSummary)\(risk)"
                } else {
                    subtitle = "\(allTitles), Zone \(first.zone)"
                }
                return (title, subtitle)
            }
            return ("LAN Game Lobby", "Active AppleTalk Multiplayer Game")

        case .macIP:
            if node.kind == .hub {
                return ("MacIP IPv4 Gateway", "Serving IPv4 over AppleTalk DDP")
            }
            if let ip = node.macIPAddress, !ip.isEmpty {
                return ("MacIP IPv4 Lease", "Active IPv4 Lease, \(ip)")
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
                return ("P2P Peering", "Active, \(word)")
            }
            return ("P2P Peering", "Active, Ready for WebRTC peers")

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
        let w = min(340.0, (max(titleW, subW) + padX * 2).rounded(.up))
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
}
