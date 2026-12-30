// AppState+NetworkMap.swift
// AfterTalkGUI
//
// Live multi-fabric topology collector, camera/orientation/pulse/LED state,
// and capability-aware actions connecting `NetworkMapModel` to AfterTalk's live services.

import Foundation
import SwiftImGui
import CImGui
import AfterTalkClient
import AFPProtocol
import AppleTalkCore
import AppleTalkP2P
import AppleTalkRouter
import AppleNetworkAssistant
import MacIPGateway
import PAPProtocol
import ARAPServer
import PPCToolbox
import TimbuktuProtocol

/// Capability flags controlling which `#348` Classic Mac clipboard actions appear
/// in the Network Map right-click context menu and Get Info inspector modal.
struct NetworkMapClipboardCapabilities: Equatable {
    let canPull: Bool
    let canPush: Bool
    let canTypeKeystrokes: Bool

    var hasAny: Bool { canPull || canPush || canTypeKeystrokes }
}

/// Pixel-crisp 5x5 square transceiver LED state for a Network Map node card.
enum NetworkMapLEDMode: Equatable {
    /// Outgoing packet transmission (green `#22D65A`).
    case tx
    /// Incoming packet reception (amber `#F5A618`).
    case rx
}

/// Active 5x5pt square packet pulse traveling smoothly along an exact 90° orthogonal wire path.
struct NetworkMapPacketPulse {
    let path: [NetworkMapPoint]
    let fabric: NetworkMapFabric
    var progress: Double
    let duration: Double
    let sourceNodeID: String
    let destinationNodeID: String
    let isReverse: Bool

    /// True when this pulse represents direct `Node A -> Node B` traffic (neither endpoint is Hub).
    var isPeerToPeer: Bool {
        sourceNodeID != NetworkMapSnapshot.hubNodeID && destinationNodeID != NetworkMapSnapshot.hubNodeID
    }
}

/// Mutable interactive camera, orientation, focus, context menu, inspector, and
/// zero-idle-CPU packet-pulse/LED state for `NetworkMapView`.
@MainActor
final class NetworkMapViewState {
    var orientation: NetworkMapOrientation = NetworkMapOrientation.load()
    var selectedNodeID: String?
    /// Explicit per-node user collapse overrides (`true` = collapsed, `false` = expanded).
    /// Absent keys follow each node's smart `defaultCollapsed` state.
    var collapsedNodeOverrides: [String: Bool] = [:]
    /// Optional demo/QA extra downstream router/bridge definitions (empty in live runtime).
    var demoExtraRouterGateways: [NetworkMapRouterGatewayInput] = []
    /// Optional demo/QA remote fabric hints per P2P peer ID (empty in live runtime).
    var demoP2PRemoteFabricsByPeerID: [String: [String: NetworkMapFabric]] = [:]
    /// When non-nil alongside `selectedNodeID`, keyboard Tab focus is on that specific mini service icon inside the card.
    var focusedServiceCapability: NetworkMapServiceCapability?
    /// True only during keyboard navigation (`Tab`, arrows); cleared immediately on mouse click.
    var isKeyboardFocusVisible: Bool = false
    /// ImGui item ID of the 1x1 focus sentinel bridging Tab/Shift+Tab between Toolbar and Network Map.
    var focusSentinelID: ImGuiID = 0
    /// Exact ImGui item IDs of the first (`Connect...`) and last (`Chooser`) focusable toolbar controls.
    var firstToolbarNavID: ImGuiID = 0
    var lastToolbarNavID: ImGuiID = 0
    /// 1-frame guard preventing immediate re-capture on the exact frame we Tab out of the map to the Toolbar.
    var justExitedMapFrames: Int = 0

    // Context menu (#349) & Unified Platinum Get Info inspector modal state
    var contextMenuNodeID: String?
    var pendingOpenContextMenu: Bool = false
    var contextMenuAnchor: ImVec2?
    var inspectorNodeID: String?
    @State var isInspectorOpen: Bool = false
    /// Trigger flag that opens the Classic Mac Platinum **Choose Icon** modal inside Get Info.
    @State var pendingOpenIconPicker: Bool = false
    /// Persisted per-host manual hardware icon overrides keyed by stable identity (MAC / AppleTalk / TCP / hostname).
    var hardwareIconOverrides: [String: VintageHardwareIcon] = VintageHardwareIconOverrideStore().loadAll()
    /// Progressive multi-protocol Remote Computer Get Info controller (shared by Network Map & Chooser).
    let remoteHostInspector = RemoteHostInspectorController()
    /// Compact feedback string from the most recent Network Map clipboard action.
    var clipboardStatusText: String = ""
    /// Demo/mock-only FPGetSrvrInfo & OS metadata hints keyed by lowercased server name
    /// (empty in real live discovery; populated by `seedCanonicalMockTopology` so System 6 / 7 / OS 9 icons demo cleanly).
    var demoDeviceHints: [String: (osVersion: String?, machineType: String?, afpVersions: [String])] = [:]
    /// Live AEP Echo RTT/jitter snapshots keyed by AppleTalk `"net.node"` string for active game lobbies.
    var gameLatencyByNodeKey: [String: NetworkMapGameLatencyMetrics] = [:]
    /// Background zero-idle-CPU periodic AEP Echo pinger (created lazily and active ONLY when games exist).
    var gameLatencyMonitor: NetworkMapGameLatencyMonitor?
    /// True while offline demo/screenshot latency metrics are seeded (prevents live probing).
    var isGameLatencyDemoSeeded: Bool = false
    /// Change-detection keys so idle render frames perform zero work when game lobbies don't change.
    var lastMonitoredGameTargetsKey: String = ""
    var lastSyncedP2PGameKey: String = ""

    // Drag-and-drop state (#359): last rendered canvas transform/snapshot for drop hit-testing,
    // live hovered drop target action, and optional Platinum drop confirmation dialogs.
    var lastViewportTransform: NetworkMapViewportTransform?
    var lastRenderedSnapshot: NetworkMapSnapshot?
    var lastRenderedLayout: NetworkMapLayout?
    var hoveredDropAction: NetworkMapDropAction?
    /// Optional demo/QA override for deterministic Retina Light & Dark drag-hover screenshots.
    var demoHoveredDropAction: NetworkMapDropAction?
    /// Pre-targeted Print dialog state when dropping a printable file onto a printer node.
    var pendingPrintDrop: NetworkMapPendingPrintDrop?
    /// Volume picker state when dropping onto an AFP host with multiple open writable volumes.
    var pendingVolumePicker: NetworkMapPendingVolumePicker?
    /// Deferred AFP upload/copy queued while the user logs into or picks a volume on an AFP Mac node.
    var pendingAFPDropAfterConnect: NetworkMapPendingAFPDrop?
    /// Hub disk image drop prompt when File Sharing is active (Open in Browser vs Share via AppleShare).
    var pendingDiskImageDrop: NetworkMapPendingDiskImageDrop?
    /// Hub classic archive inspector modal (`.sit`, `.hqx`, `.bin`).
    var pendingArchiveDrop: NetworkMapPendingArchiveDrop?
    /// Trigger for opening the authentic ANA Copy Items modal directly from a Network Map drop.
    @State var showDropANACopyModal: Bool = false
    var dropANACopyTargetMachineID: String?

    // Camera (world coordinate at viewport center + zoom scale)
    var zoom: Float = 1.0
    var panX: Float = 0.0
    var panY: Float = 0.0
    /// Smooth-scroll target pan when keyboard-focusing an off-screen node (nil at rest -> 0% idle CPU).
    var targetPanX: Float? = nil
    var targetPanY: Float? = nil
    var hasFittedOnce: Bool = false
    var hasManualCamera: Bool = false
    var lastTopologyKey: String = ""
    var lastOrientation: NetworkMapOrientation?
    var lastViewportSize: ImVec2 = ImVec2(0, 0)

    // Canvas pan drag state
    var isDraggingPan: Bool = false
    var dragStartMouse: ImVec2 = ImVec2(0, 0)
    var dragStartPan: ImVec2 = ImVec2(0, 0)
    var didDragBeyondThreshold: Bool = false

    // Interactive Platinum CDEF 24 canvas scrollbar drag state (0 = horizontal, 1 = vertical)
    var draggingScrollbarAxis: Int? = nil
    var scrollbarDragStartMouse: ImVec2 = ImVec2(0, 0)
    var scrollbarDragStartPan: ImVec2 = ImVec2(0, 0)

    // Live packet pulses & 5x5 transceiver LEDs (strictly 0% idle CPU when counters are quiet)
    private var lastNodeCounters: [String: UInt64] = [:]
    private var lastNodeDirectionalCounters: [String: (rx: UInt64, tx: UInt64)] = [:]
    private var lastFlowCounters: [String: UInt64] = [:]
    private var hasInitializedFlowBaseline: Bool = false
    private(set) var activePulses: [NetworkMapPacketPulse] = []
    private(set) var nodeLEDs: [String: (mode: NetworkMapLEDMode, remaining: Double)] = [:]
    private var pendingReturnPulses: [(delay: Double, nodeID: String, fabric: NetworkMapFabric, path: [NetworkMapPoint])] = []
    private static let ledBlinkSeconds: Double = 0.26
    private static let pulseSpeedWorldPerSecond: Double = 260.0

    /// True whenever an active pulse, LED blink, or smooth camera pan needs animation frames; false at rest (0% idle CPU).
    var needsAnimationFrame: Bool {
        !activePulses.isEmpty
            || !nodeLEDs.isEmpty
            || !pendingReturnPulses.isEmpty
            || targetPanX != nil
            || targetPanY != nil
    }

    /// Backwards-compatible alias for `needsAnimationFrame`.
    var hasActiveAnimations: Bool { needsAnimationFrame }

    /// Cancels any active smooth-scroll camera transition (called on manual pan, scroll, pinch, or Fit).
    func cancelSmoothPan() {
        targetPanX = nil
        targetPanY = nil
    }

    /// Smoothly pans the camera (when zoomed/scrolled) so `nodeID` is comfortably visible inside `viewport`.
    /// Does nothing if the node is already completely visible inside the safe viewport margin.
    func ensureNodeVisible(_ nodeID: String, layout: NetworkMapLayout, viewport: ImVec2) {
        guard viewport.x > 60, viewport.y > 60,
              let item = layout.nodes.first(where: { $0.id == nodeID }) else { return }
        let z = max(0.1, zoom)
        let curPanX = targetPanX ?? panX
        let curPanY = targetPanY ?? panY

        let padLeft: Float = 28 / z
        let padRight: Float = 36 / z // Room for right vertical scrollbar
        let padTop: Float = 28 / z
        let padBottom: Float = 56 / z // Room for bottom-left map controls

        let halfW = (viewport.x * 0.5) / z
        let halfH = (viewport.y * 0.5) / z
        let visMinX = curPanX - halfW + padLeft
        let visMaxX = curPanX + halfW - padRight
        let visMinY = curPanY - halfH + padTop
        let visMaxY = curPanY + halfH - padBottom

        let nodeMinX = Float(item.rect.minX)
        let nodeMaxX = Float(item.rect.maxX)
        let nodeMinY = Float(item.rect.minY)
        let nodeMaxY = Float(item.rect.maxY)

        var nextPanX = curPanX
        var nextPanY = curPanY

        if visMaxX > visMinX {
            if nodeMinX < visMinX {
                nextPanX -= (visMinX - nodeMinX)
            } else if nodeMaxX > visMaxX {
                nextPanX += (nodeMaxX - visMaxX)
            }
        } else {
            nextPanX = Float(item.rect.midX)
        }

        if visMaxY > visMinY {
            if nodeMinY < visMinY {
                nextPanY -= (visMinY - nodeMinY)
            } else if nodeMaxY > visMaxY {
                nextPanY += (nodeMaxY - visMaxY)
            }
        } else {
            nextPanY = Float(item.rect.midY)
        }

        if abs(nextPanX - curPanX) > 1.0 || abs(nextPanY - curPanY) > 1.0 {
            targetPanX = nextPanX
            targetPanY = nextPanY
            hasManualCamera = true
        }
    }

    /// Advances smooth keyboard-focus camera panning toward `(targetPanX, targetPanY)`, settling cleanly to zero idle CPU.
    func tickSmoothCamera(deltaTime: Float) {
        guard targetPanX != nil || targetPanY != nil else { return }
        let dt = min(max(deltaTime, 0.001), 0.1)
        let alpha = min(1.0, 1.0 - exp(-15.0 * dt))

        if let tx = targetPanX {
            let dx = tx - panX
            if abs(dx) < 0.4 {
                panX = tx
                targetPanX = nil
            } else {
                panX += dx * alpha
            }
        }
        if let ty = targetPanY {
            let dy = ty - panY
            if abs(dy) < 0.4 {
                panY = ty
                targetPanY = nil
            } else {
                panY += dy * alpha
            }
        }
    }

    /// Returns the effective collapsed set for `snapshot`, combining smart defaults and user overrides.
    func resolvedCollapsedNodeIDs(for snapshot: NetworkMapSnapshot) -> Set<String> {
        snapshot.resolvedCollapsedNodeIDs(overrides: collapsedNodeOverrides)
    }

    /// True when `node` is collapsible and currently collapsed.
    func isNodeCollapsed(_ node: NetworkMapNode) -> Bool {
        guard node.isCollapsible else { return false }
        return collapsedNodeOverrides[node.id] ?? node.defaultCollapsed
    }

    /// Sets the explicit collapsed state of a collapsible node and keeps selection visible.
    func setCollapsed(_ collapsed: Bool, for nodeID: String, in snapshot: NetworkMapSnapshot? = nil) {
        collapsedNodeOverrides[nodeID] = collapsed
        if collapsed, let snapshot, let selID = selectedNodeID, selID != nodeID {
            let hiddenIDs = Set(snapshot.descendants(of: nodeID).map(\.id))
            if hiddenIDs.contains(selID) {
                selectedNodeID = nodeID
                focusedServiceCapability = nil
            }
        }
        clearInFlightPulses()
    }

    /// Toggles the collapsed state of a collapsible intermediate branch node.
    @discardableResult
    func toggleCollapsed(for node: NetworkMapNode, in snapshot: NetworkMapSnapshot) -> Bool {
        guard node.isCollapsible else { return false }
        let next = !isNodeCollapsed(node)
        setCollapsed(next, for: node.id, in: snapshot)
        return next
    }

    /// Clears all explicit collapse overrides, restoring smart defaults.
    func resetCollapsedOverrides() {
        collapsedNodeOverrides.removeAll()
        clearInFlightPulses()
    }

    /// Drops any in-flight packet pulses whose world coordinates belong to a previous layout geometry.
    func clearInFlightPulses() {
        activePulses.removeAll()
        pendingReturnPulses.removeAll()
    }

    /// Resets in-flight pulses, LEDs, and traffic baselines cleanly (used when swapping demo topologies).
    func resetTrafficState() {
        activePulses.removeAll()
        pendingReturnPulses.removeAll()
        nodeLEDs.removeAll()
        lastNodeCounters.removeAll()
        lastNodeDirectionalCounters.removeAll()
        lastFlowCounters.removeAll()
    }

    /// Requests a clean auto-fit on the next render frame.
    func requestFit() {
        cancelSmoothPan()
        hasFittedOnce = false
        hasManualCamera = false
    }

    /// Computes and applies an exact auto-fit camera framing `bounds` cleanly inside `viewport`.
    func fit(bounds: NetworkMapRect, in viewport: ImVec2) {
        guard viewport.x > 40, viewport.y > 40 else { return }
        cancelSmoothPan()
        let padX: Float = 26
        let padTop: Float = 20
        let padBottom: Float = 44 // Leave comfortable breathing room above the bottom legend & zoom controls
        let usableW = max(80, viewport.x - padX * 2)
        let usableH = max(80, viewport.y - padTop - padBottom)
        let scaleX = usableW / Float(max(1.0, bounds.width))
        let scaleY = usableH / Float(max(1.0, bounds.height))
        let targetZoom = min(1.08, max(0.36, min(scaleX, scaleY)))

        zoom = targetZoom
        panX = Float(bounds.midX)
        let verticalBias = (padBottom - padTop) * 0.5 / targetZoom
        panY = Float(bounds.midY) + verticalBias
        hasFittedOnce = true
        lastViewportSize = viewport
    }

    /// Blinks a node's pixel-crisp 5x5 square transceiver LED (green TX or amber RX).
    func blinkLED(nodeID: String, mode: NetworkMapLEDMode) {
        nodeLEDs[nodeID] = (mode: mode, remaining: Self.ledBlinkSeconds)
    }

    /// Spawns a traveling 5x5pt square packet pulse from Hub -> target node (or its nearest visible
    /// collapsed ancestor) with an optional return reply.
    func firePulse(toNodeID nodeID: String, layout: NetworkMapLayout, roundTrip: Bool = true) {
        let visibleTargetID = layout.visibleNodeID(for: nodeID)
        guard let rawPath = layout.wirePath(fromHubTo: visibleTargetID), rawPath.count >= 2 else { return }
        let targetNode = layout.nodes.first(where: { $0.id == visibleTargetID })?.node
        let fabric = targetNode?.fabric ?? .etherTalk
        spawnPulse(path: rawPath, fabric: fabric, fromID: NetworkMapSnapshot.hubNodeID, toID: visibleTargetID, reverse: false)
        if roundTrip {
            pendingReturnPulses.append((delay: 0.34, nodeID: visibleTargetID, fabric: fabric, path: rawPath))
        }
    }

    private func spawnPulse(
        path: [NetworkMapPoint],
        fabric: NetworkMapFabric,
        fromID: String,
        toID: String,
        reverse: Bool
    ) {
        let orderedPath = reverse ? Array(path.reversed()) : path
        var totalLen = 0.0
        for i in 0..<(orderedPath.count - 1) {
            let dx = orderedPath[i + 1].x - orderedPath[i].x
            let dy = orderedPath[i + 1].y - orderedPath[i].y
            totalLen += (dx * dx + dy * dy).squareRoot()
        }
        guard totalLen > 1.0 else { return }
        let duration = max(0.42, min(1.35, totalLen / Self.pulseSpeedWorldPerSecond))
        blinkLED(nodeID: fromID, mode: .tx)
        // Bound simultaneous pulses so bursts stay buttery smooth
        if activePulses.count >= 16 {
            activePulses.removeFirst()
        }
        activePulses.append(NetworkMapPacketPulse(
            path: orderedPath,
            fabric: fabric,
            progress: 0.0,
            duration: duration,
            sourceNodeID: fromID,
            destinationNodeID: toID,
            isReverse: reverse
        ))
    }

    /// Updates live packet pulses & transceiver LEDs from real node `packetCounter` increments.
    /// Completely zero-work when counters are unchanged and no pulse/LED is active.
    func updateTrafficPulses(
        snapshot: NetworkMapSnapshot,
        layout: NetworkMapLayout,
        deltaTime: Float
    ) {
        let dt = Double(min(max(deltaTime, 0.0), 0.1))

        // 1. Advance queued return-trip pulses
        if !pendingReturnPulses.isEmpty {
            var remaining: [(delay: Double, nodeID: String, fabric: NetworkMapFabric, path: [NetworkMapPoint])] = []
            for var item in pendingReturnPulses {
                item.delay -= dt
                if item.delay <= 0 {
                    spawnPulse(
                        path: item.path,
                        fabric: item.fabric,
                        fromID: item.nodeID,
                        toID: NetworkMapSnapshot.hubNodeID,
                        reverse: true
                    )
                } else {
                    remaining.append(item)
                }
            }
            pendingReturnPulses = remaining
        }

        // 2. Advance active traveling pulses and blink RX LED on arrival
        if !activePulses.isEmpty {
            var next: [NetworkMapPacketPulse] = []
            next.reserveCapacity(activePulses.count)
            for var p in activePulses {
                p.progress += dt / max(0.05, p.duration)
                if p.progress >= 1.0 {
                    blinkLED(nodeID: p.destinationNodeID, mode: .rx)
                } else {
                    next.append(p)
                }
            }
            activePulses = next
        }

        // 3. Decay active 5x5 transceiver LEDs cleanly back to idle
        if !nodeLEDs.isEmpty {
            var nextLEDs: [String: (mode: NetworkMapLEDMode, remaining: Double)] = [:]
            for (id, entry) in nodeLEDs {
                let left = entry.remaining - dt
                if left > 0 {
                    nextLEDs[id] = (entry.mode, left)
                }
            }
            nodeLEDs = nextLEDs
        }

        // 4. Spawn new pulses ONLY when real `packetCounter` / directional RX/TX counters increment.
        // Process leaf device nodes first so ancestor branches know which child pulses already
        // traversed their path (avoiding stacked duplicate pulses while blinking intermediate LEDs).
        // Any device inside a collapsed subtree redirects cleanly to its nearest visible collapsed ancestor.
        var childTrafficByParent: [String: (rx: UInt64, tx: UInt64, total: UInt64)] = [:]
        let nodeByID = Dictionary(uniqueKeysWithValues: snapshot.nodes.map { ($0.id, $0) })

        func ancestorChain(of nodeID: String) -> [String] {
            var chain: [String] = []
            var visited: Set<String> = [nodeID]
            var cur = nodeByID[nodeID]?.parentID
            while let pid = cur, pid != NetworkMapSnapshot.hubNodeID, visited.insert(pid).inserted {
                chain.append(pid)
                cur = nodeByID[pid]?.parentID
            }
            return chain
        }

        for node in snapshot.nodes where node.kind.isDevice {
            let total = node.packetCounter
            let rx = node.rxPacketCounter
            let tx = node.txPacketCounter
            let prevTotal = lastNodeCounters[node.id]
            let prevDir = lastNodeDirectionalCounters[node.id]

            if let prevTotal, total > prevTotal {
                let totalDelta = total - prevTotal
                let rxDelta = (prevDir != nil && rx > prevDir!.rx) ? (rx - prevDir!.rx) : 0
                let txDelta = (prevDir != nil && tx > prevDir!.tx) ? (tx - prevDir!.tx) : 0
                let visibleTargetID = layout.visibleNodeID(for: node.id)

                for ancestorID in ancestorChain(of: node.id) {
                    var acc = childTrafficByParent[ancestorID] ?? (0, 0, 0)
                    acc.rx &+= rxDelta
                    acc.tx &+= txDelta
                    acc.total &+= totalDelta
                    childTrafficByParent[ancestorID] = acc
                }

                if let path = layout.wirePath(fromHubTo: visibleTargetID), path.count >= 2 {
                    let visibleAncestors = ancestorChain(of: visibleTargetID)
                    if txDelta > 0 || rxDelta > 0 {
                        if txDelta > 0 {
                            spawnPulse(
                                path: path,
                                fabric: node.fabric,
                                fromID: NetworkMapSnapshot.hubNodeID,
                                toID: visibleTargetID,
                                reverse: false
                            )
                            for aid in visibleAncestors {
                                blinkLED(nodeID: aid, mode: .tx)
                            }
                        }
                        if rxDelta > 0 {
                            spawnPulse(
                                path: path,
                                fabric: node.fabric,
                                fromID: visibleTargetID,
                                toID: NetworkMapSnapshot.hubNodeID,
                                reverse: true
                            )
                            for aid in visibleAncestors {
                                blinkLED(nodeID: aid, mode: .rx)
                            }
                        }
                    } else {
                        let reverse = (totalDelta & 1) == 1
                        spawnPulse(
                            path: path,
                            fabric: node.fabric,
                            fromID: reverse ? visibleTargetID : NetworkMapSnapshot.hubNodeID,
                            toID: reverse ? NetworkMapSnapshot.hubNodeID : visibleTargetID,
                            reverse: reverse
                        )
                        for aid in visibleAncestors {
                            blinkLED(nodeID: aid, mode: reverse ? .rx : .tx)
                        }
                    }
                } else {
                    blinkLED(nodeID: visibleTargetID, mode: rxDelta > 0 ? .rx : .tx)
                }
            }

            lastNodeCounters[node.id] = total
            lastNodeDirectionalCounters[node.id] = (rx: rx, tx: tx)
        }

        // Process branch/gateway nodes for broadcast, router, or P2P traffic not already pulsed by a descendant
        for node in snapshot.nodes where node.kind.isBranch {
            let total = node.packetCounter
            let rx = node.rxPacketCounter
            let tx = node.txPacketCounter
            let prevTotal = lastNodeCounters[node.id]
            let prevDir = lastNodeDirectionalCounters[node.id]

            if let prevTotal, total > prevTotal {
                let totalDelta = total - prevTotal
                let rxDelta = (prevDir != nil && rx > prevDir!.rx) ? (rx - prevDir!.rx) : 0
                let txDelta = (prevDir != nil && tx > prevDir!.tx) ? (tx - prevDir!.tx) : 0
                let child = childTrafficByParent[node.id] ?? (0, 0, 0)

                let unaccountedRx = rxDelta > child.rx ? (rxDelta - child.rx) : 0
                let unaccountedTx = txDelta > child.tx ? (txDelta - child.tx) : 0
                let unaccountedTotal = totalDelta > child.total ? (totalDelta - child.total) : 0

                if unaccountedTx > 0 || unaccountedRx > 0 || (rxDelta == 0 && txDelta == 0 && unaccountedTotal > 0) {
                    let visibleTargetID = layout.visibleNodeID(for: node.id)
                    if let path = layout.wirePath(fromHubTo: visibleTargetID), path.count >= 2 {
                        if unaccountedTx > 0 || unaccountedRx > 0 {
                            if unaccountedTx > 0 {
                                spawnPulse(
                                    path: path,
                                    fabric: node.fabric,
                                    fromID: NetworkMapSnapshot.hubNodeID,
                                    toID: visibleTargetID,
                                    reverse: false
                                )
                            }
                            if unaccountedRx > 0 {
                                spawnPulse(
                                    path: path,
                                    fabric: node.fabric,
                                    fromID: visibleTargetID,
                                    toID: NetworkMapSnapshot.hubNodeID,
                                    reverse: true
                                )
                            }
                        } else {
                            let reverse = (unaccountedTotal & 1) == 1
                            spawnPulse(
                                path: path,
                                fabric: node.fabric,
                                fromID: reverse ? visibleTargetID : NetworkMapSnapshot.hubNodeID,
                                toID: reverse ? NetworkMapSnapshot.hubNodeID : visibleTargetID,
                                reverse: reverse
                            )
                        }
                    } else {
                        blinkLED(nodeID: visibleTargetID, mode: unaccountedRx > 0 ? .rx : .tx)
                    }
                }
            }

            lastNodeCounters[node.id] = total
            lastNodeDirectionalCounters[node.id] = (rx: rx, tx: tx)
        }

        // 5. Spawn direct `Node A -> Node B` pulses for observed third-party bus & cross-fabric
        //    routed flows (`wasm0` L2 switch, shared `LToUDP` bus, `AppleTalkRouter` forwarding).
        //    Endpoints inside a collapsed subtree route cleanly to/from their visible collapsed ancestor.
        if !hasInitializedFlowBaseline {
            for flow in snapshot.peerFlows {
                lastFlowCounters[flow.id] = flow.packetCounter
            }
            hasInitializedFlowBaseline = true
        } else {
            for flow in snapshot.peerFlows {
                guard flow.sourceNodeID != flow.destinationNodeID else { continue }
                let key = flow.id
                let count = flow.packetCounter
                let prev = lastFlowCounters[key] ?? 0

                if count > prev {
                    let visibleSrc = layout.visibleNodeID(for: flow.sourceNodeID)
                    let visibleDst = layout.visibleNodeID(for: flow.destinationNodeID)
                    if visibleSrc == visibleDst {
                        // Traffic strictly inside one collapsed subtree: gently blink that collapsed ancestor
                        blinkLED(nodeID: visibleSrc, mode: .tx)
                    } else if let path = layout.wirePath(fromNodeID: visibleSrc, toNodeID: visibleDst),
                              path.count >= 2 {
                        spawnPulse(
                            path: path,
                            fabric: flow.fabric,
                            fromID: visibleSrc,
                            toID: visibleDst,
                            reverse: false
                        )
                        // Blink traversed intermediate routers/gateways (and Hub only when crossing top-level branches)
                        let srcAnc = ancestorChain(of: visibleSrc)
                        let dstAnc = ancestorChain(of: visibleDst)
                        let srcAncSet = Set(srcAnc)
                        let lca = dstAnc.first(where: { srcAncSet.contains($0) })
                        if lca == nil {
                            if let firstSrc = srcAnc.first { blinkLED(nodeID: firstSrc, mode: .rx) }
                            blinkLED(nodeID: NetworkMapSnapshot.hubNodeID, mode: .tx)
                            if let firstDst = dstAnc.first { blinkLED(nodeID: firstDst, mode: .tx) }
                        } else if let lca {
                            for aid in srcAnc {
                                if aid == lca { break }
                                blinkLED(nodeID: aid, mode: .rx)
                            }
                            for aid in dstAnc {
                                if aid == lca { break }
                                blinkLED(nodeID: aid, mode: .tx)
                            }
                        }
                    } else {
                        blinkLED(nodeID: visibleSrc, mode: .tx)
                        blinkLED(nodeID: visibleDst, mode: .rx)
                    }
                }

                lastFlowCounters[key] = count
            }
        }
    }
}

extension AppState {
    // MARK: - Live Multi-Fabric Topology Snapshot Builder

    /// Resolves the Level-1 local system display name:
    /// - Browser WASI `/demo/`: browser P2P display name (falling back to File Sharing server name / `"AfterTalk"`).
    /// - macOS & Linux: File Sharing server name / `Host.current().localizedName` (falling back to `"AfterTalk"` only if empty).
    func resolvedNetworkMapHubName() -> String {
        if case .remote(let session) = hostSessionMode {
            let remoteName = session.hostName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !remoteName.isEmpty {
                return remoteName
            }
        }
        if PlatformBridge.isBrowserHosted {
            let p2pName = p2pService.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !p2pName.isEmpty && p2pName.caseInsensitiveCompare("AfterTalk") != .orderedSame {
                return p2pName
            }
        }
        let serverName = fileSharingService.serverName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !serverName.isEmpty {
            return serverName
        }
        let hostName = PlatformBridge.localSystemDisplayName().trimmingCharacters(in: .whitespacesAndNewlines)
        if !hostName.isEmpty {
            return hostName
        }
        return "AfterTalk"
    }

    /// Reads live per-interface and per-peer DDP traffic counts from the active AppleTalk stack
    /// (`WASIVirtualEnvironment.node` on WASI `wasm0`, or `AppleTalkInterfaceTrafficRegistry` natively).
    private func liveTrafficSnapshot(forInterface interfaceName: String) -> AppleTalkTrafficSnapshot {
        let trimmed = interfaceName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return AppleTalkTrafficSnapshot() }
        #if os(WASI)
        if trimmed.caseInsensitiveCompare("wasm0") == .orderedSame {
            return WASIVirtualEnvironment.node.trafficSnapshot
        }
        #endif
        return AppleTalkInterfaceTrafficRegistry.shared.snapshot(forInterface: trimmed)
    }

    /// Builds a deduplicated, active-only, strict 3-level `NetworkMapSnapshot` from every active AfterTalk transport & service.
    func buildNetworkMapSnapshot() -> NetworkMapSnapshot {
        // Cache live per-interface DDP traffic snapshots once per build pass (O(1) lookup per node).
        var trafficByInterface: [String: AppleTalkTrafficSnapshot] = [:]
        func trafficSnapshot(for iface: String) -> AppleTalkTrafficSnapshot {
            let key = iface.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !key.isEmpty else { return AppleTalkTrafficSnapshot() }
            if let cached = trafficByInterface[key] { return cached }
            let snap = liveTrafficSnapshot(forInterface: iface)
            trafficByInterface[key] = snap
            return snap
        }

        // 1. Active services running on this local AfterTalk hub
        var activeHubServices: [String] = []
        var hubCapabilities: [NetworkMapServiceCapability] = []
        if fileSharingService.isRunning {
            activeHubServices.append("AFP")
            hubCapabilities.append(.afp)
        }
        if printSharingService.isRunning {
            activeHubServices.append("PAP")
            hubCapabilities.append(.pap)
        }
        if retroProxyService.isAnyRunning { activeHubServices.append("Proxy") }
        if macIPGatewayService.isRunning {
            activeHubServices.append("MacIP")
            hubCapabilities.append(.macIP)
        }
        if timeServerService.isRunning {
            activeHubServices.append("Time")
            hubCapabilities.append(.time)
        }
        let effectiveRouterSnap: RouterSnapshot = routerService.isRunning
            ? routerService.snapshot
            : (p2pService.autoBridgeRouterSnapshot ?? .stopped)
        let isRouterOrAutoBridgeRunning = routerService.isRunning || (p2pService.autoBridgeRouterSnapshot?.isRunning == true)

        if isRouterOrAutoBridgeRunning {
            activeHubServices.append("Router")
            hubCapabilities.append(.router)
        }
        if p2pService.snapshot.isRunning {
            activeHubServices.append("P2P")
            hubCapabilities.append(.p2p)
        }
        if netBootService.isRunning { activeHubServices.append("NetBoot") }
        if mcpService.isListening { activeHubServices.append("MCP") }

        let hubPacketCounter: UInt64 =
            effectiveRouterSnap.stats.totalForwarded
            &+ effectiveRouterSnap.stats.totalLocalDelivered
            &+ macIPGatewayService.totalPacketsRx
            &+ macIPGatewayService.totalPacketsTx
            &+ arapService.snapshot.clients.reduce(0) { $0 &+ $1.rxPackets &+ $1.txPackets }

        let hubAddress: String? = {
            if let portAddr = effectiveRouterSnap.ports.first(where: { $0.isActive && $0.address != nil })?.address {
                return "\(portAddr.network).\(portAddr.node)"
            }
            if !macIPGatewayService.boundAddress.isEmpty {
                return macIPGatewayService.boundAddress
            }
            if !printSharingService.boundAddress.isEmpty {
                return printSharingService.boundAddress
            }
            return nil
        }()

        // 2. Active local ports (EtherTalk, TashTalk USB, LToUDP)
        let routerPortsByIface = Dictionary(
            effectiveRouterSnap.ports.map { ($0.interface.lowercased(), $0) },
            uniquingKeysWith: { first, _ in first }
        )

        var localPorts: [NetworkMapPortInput] = []
        var seenPortIfaces = Set<String>()

        func appendLocalPort(iface: String, isActive: Bool) {
            let trimmed = iface.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed != "(none)" else { return }
            let lower = trimmed.lowercased()
            guard !lower.hasPrefix("aurp:"), !lower.hasPrefix("p2p:"), !lower.hasPrefix("arap:") else { return }
            guard seenPortIfaces.insert(lower).inserted else { return }

            let routerPort = routerPortsByIface[lower]
            let isUDPEthernet = UDPEthernetSpec.isUDPEthernetInterface(trimmed)
                || routerPort?.kind == .udpEthernet
            let fabric = NetworkMapSnapshot.fabric(forInterface: trimmed)
            let label: String
            switch fabric {
            case .localTalk:
                if TashTalkConstants.isTashTalkInterface(trimmed) {
                    label = "LocalTalk (TashTalk)"
                } else if lower.hasPrefix(LToUDPConstants.interfacePrefix) {
                    label = "LocalTalk (LToUDP)"
                } else {
                    label = "LocalTalk"
                }
            case .etherTalk:
                if isUDPEthernet {
                    let shortEndpoint: String
                    if lower.hasPrefix(UDPEthernetSpec.interfacePrefix) {
                        shortEndpoint = String(trimmed.dropFirst(UDPEthernetSpec.interfacePrefix.count))
                    } else if lower.hasPrefix(UDPEthernetSpec.aliasPrefix) {
                        shortEndpoint = String(trimmed.dropFirst(UDPEthernetSpec.aliasPrefix.count))
                    } else {
                        shortEndpoint = trimmed
                    }
                    label = "UDP Ethernet (\(shortEndpoint))"
                } else {
                    label = "EtherTalk (\(trimmed))"
                }
            default:
                label = NetworkInterfaceDisplay.shortLabel(for: trimmed)
            }

            var netSummary: String? = nil
            if let range = routerPort?.networkRange {
                netSummary = range.start == range.end ? "Net \(range.start)" : "Net \(range.start)–\(range.end)"
            } else if let rInfo = nbpBrowser.routerInfo(for: trimmed) {
                let range = rInfo.networkRange
                netSummary = range.start == range.end ? "Net \(range.start)" : "Net \(range.start)–\(range.end)"
            } else if isUDPEthernet {
                netSummary = "QEMU UDP"
            } else if TashTalkConstants.isTashTalkInterface(trimmed),
                      let devPath = TashTalkConstants.parseSpec(trimmed) {
                netSummary = TashTalkConstants.shortDeviceName(for: devPath)
            } else if lower.hasPrefix(LToUDPConstants.interfacePrefix) {
                netSummary = "Multicast UDP"
            }

            var portRx: UInt64 = 0
            var portTx: UInt64 = 0
            let liveTraffic = trafficSnapshot(for: trimmed)
            portRx &+= liveTraffic.rxPackets
            portTx &+= liveTraffic.txPackets
            if let rp = routerPort {
                portRx &+= rp.rxPackets
                portTx &+= rp.txPackets
            }
            if macIPGatewayService.isRunning && macIPGatewayService.boundInterface.caseInsensitiveCompare(trimmed) == .orderedSame {
                portRx &+= macIPGatewayService.totalPacketsRx
                portTx &+= macIPGatewayService.totalPacketsTx
            }
            let pktCount = portRx &+ portTx

            localPorts.append(NetworkMapPortInput(
                id: "port:\(fabric.rawValue):\(lower)",
                label: label,
                fabric: fabric,
                interfaceName: trimmed,
                networkSummary: netSummary,
                isActive: isActive,
                packetCounter: pktCount,
                rxPacketCounter: portRx,
                txPacketCounter: portTx
            ))
        }

        for status in nbpBrowser.interfaceStatuses {
            let active = (status.state == .browsing || status.state == .starting)
            appendLocalPort(iface: status.interface, isActive: active)
        }
        for iface in browseInterfaces {
            appendLocalPort(iface: iface, isActive: appleTalkBrowsingMode == 1)
        }
        for rp in effectiveRouterSnap.ports where rp.isActive && (rp.kind == .etherTalk || rp.kind == .udpEthernet || rp.kind == .ltoUDP || rp.kind == .tashTalk) {
            appendLocalPort(iface: rp.interface, isActive: true)
        }

        // Index known AFP machineType / afpVersion hints from active client sessions by server name
        var knownAFPMachineByName: [String: (osVersion: String?, machineType: String?, afpVersions: [String])] = networkMapState.demoDeviceHints
        for (_, notice) in clientNoticeStates {
            let key = notice.serverName.lowercased()
            guard !key.isEmpty else { continue }
            let vers = notice.afpVersionString.isEmpty ? [] : [notice.afpVersionString]
            knownAFPMachineByName[key] = (nil, notice.machineType, vers)
        }

        // 3. AppleTalk NBP entities (Chooser AFP + Printers + full NBP browse + Network Inspector entities)
        var nbpInputs: [NetworkMapNBPEntityInput] = []
        var seenEntityKeys = Set<String>()
        let printerIDs = Set(discoveredPrinters.map(\.id))
        let afpIDs = Set(discoveredServers.map(\.id))

        // Filter out AfterTalk's own locally hosted services so AfterTalk never renders itself as an external peer
        var localSelfNodeKeys = Set<String>()
        if let hubAddr = hubAddress {
            let parts = hubAddr.split(separator: ".")
            if parts.count >= 2 {
                localSelfNodeKeys.insert("\(parts[0]).\(parts[1])")
            }
        }
        if !printSharingService.boundAddress.isEmpty {
            let parts = printSharingService.boundAddress.split(separator: ".")
            if parts.count >= 2 {
                localSelfNodeKeys.insert("\(parts[0]).\(parts[1])")
            }
        }
        if !macIPGatewayService.boundAddress.isEmpty {
            let parts = macIPGatewayService.boundAddress.split(separator: ".")
            if parts.count >= 2 {
                localSelfNodeKeys.insert("\(parts[0]).\(parts[1])")
            }
        }

        func isLocalSelfHostedEntity(object: String, network: UInt16, node: UInt8) -> Bool {
            let nodeKey = "\(network).\(node)"
            guard localSelfNodeKeys.contains(nodeKey) else { return false }
            if printSharingService.isRunning && object.caseInsensitiveCompare(printSharingService.printerName) == .orderedSame {
                return true
            }
            if fileSharingService.isRunning && object.caseInsensitiveCompare(fileSharingService.serverName) == .orderedSame {
                return true
            }
            if object.caseInsensitiveCompare("AfterTalk") == .orderedSame
                || object.caseInsensitiveCompare("AfterTalk LaserWriter") == .orderedSame {
                return true
            }
            return false
        }

        let lwDiagProduct: (printerID: String, product: String)? = {
            guard let pid = laserWriterUtility.selectedPrinterID,
                  let prod = laserWriterUtility.diagnostics?.product,
                  !prod.isEmpty else {
                return nil
            }
            return (pid, prod)
        }()

        func ingestDiscovered(_ entry: DiscoveredServer, forceAFP: Bool = false, forcePrinter: Bool = false) {
            if isLocalSelfHostedEntity(object: entry.object, network: entry.network, node: entry.node) {
                return
            }
            let iface = entry.interface.isEmpty ? selectedInterfaceName : entry.interface
            let key = "\(iface.lowercased())|\(entry.object.lowercased())|\(entry.type.lowercased())|\(entry.network).\(entry.node).\(entry.socket)"
            guard seenEntityKeys.insert(key).inserted else { return }
            let hint = knownAFPMachineByName[entry.object.lowercased()]
            let peerCounts = trafficSnapshot(for: iface).counts(forNetwork: entry.network, node: entry.node)
            let papProduct = (lwDiagProduct?.printerID == entry.id) ? lwDiagProduct?.product : nil
            nbpInputs.append(NetworkMapNBPEntityInput(
                id: entry.id,
                object: entry.object,
                type: entry.type,
                zone: entry.zone,
                network: entry.network,
                node: entry.node,
                socket: entry.socket,
                interfaceName: iface,
                isAFP: forceAFP || afpIDs.contains(entry.id) || entry.type.caseInsensitiveCompare("AFPServer") == .orderedSame,
                isPrinter: forcePrinter || printerIDs.contains(entry.id),
                osVersion: hint?.osVersion,
                machineType: hint?.machineType,
                papProduct: papProduct,
                afpVersions: hint?.afpVersions ?? [],
                packetCounter: peerCounts.totalPackets,
                rxPacketCounter: peerCounts.rxPackets,
                txPacketCounter: peerCounts.txPackets
            ))
        }

        for srv in discoveredServers { ingestDiscovered(srv, forceAFP: true) }
        for prn in discoveredPrinters { ingestDiscovered(prn, forcePrinter: true) }
        for ent in nbpBrowser.allEntries { ingestDiscovered(ent) }
        for ent in networkInspector.inspection.entities {
            let iface = ent.interface.isEmpty ? networkInspector.lastScannedInterface : ent.interface
            let key = "\(iface.lowercased())|\(ent.object.lowercased())|\(ent.type.lowercased())|\(ent.network).\(ent.node).\(ent.socket)"
            guard seenEntityKeys.insert(key).inserted else { continue }
            let hint = knownAFPMachineByName[ent.object.lowercased()]
            let peerCounts = trafficSnapshot(for: iface).counts(forNetwork: ent.network, node: ent.node)
            nbpInputs.append(NetworkMapNBPEntityInput(
                id: ent.id,
                object: ent.object,
                type: ent.type,
                zone: ent.zone,
                network: ent.network,
                node: ent.node,
                socket: ent.socket,
                interfaceName: iface,
                isAFP: ent.type.caseInsensitiveCompare("AFPServer") == .orderedSame,
                isPrinter: ClassicPrinterType.from(nbpType: ent.type) != nil,
                osVersion: hint?.osVersion,
                machineType: hint?.machineType,
                afpVersions: hint?.afpVersions ?? [],
                packetCounter: peerCounts.totalPackets,
                rxPacketCounter: peerCounts.rxPackets,
                txPacketCounter: peerCounts.txPackets
            ))
        }

        // 4. TCP/IP AFP servers (Bonjour + SLP) with probed AFP versions, UAMs & `_device-info._tcp` model
        var tcpInputs: [NetworkMapTCPServerInput] = []
        for b in bonjourServers {
            let sigHex = b.serverSignature?.map { String(format: "%02x", $0) }.joined()
            let hint = knownAFPMachineByName[b.displayName.lowercased()]
            tcpInputs.append(NetworkMapTCPServerInput(
                id: b.id,
                name: b.displayName,
                host: b.resolvedHost ?? b.serviceName,
                port: b.port,
                transportKind: "bonjour",
                serverSignatureHex: sigHex,
                machineType: b.machineType ?? hint?.machineType,
                bonjourDeviceModel: b.deviceModel,
                afpVersions: b.supportedAFPVersions,
                supportedUAMs: b.supportedUAMs
            ))
        }
        for s in slpServers {
            let sigHex = s.serverSignature?.map { String(format: "%02x", $0) }.joined()
            let hint = knownAFPMachineByName[s.displayName.lowercased()]
            let devModel = bonjourBrowser.deviceModel(forHostName: s.displayName)
                ?? bonjourBrowser.deviceModel(forHostName: s.serviceName)
            tcpInputs.append(NetworkMapTCPServerInput(
                id: s.id,
                name: s.displayName,
                host: s.host,
                port: s.port,
                transportKind: "slp",
                serverSignatureHex: sigHex,
                machineType: hint?.machineType,
                bonjourDeviceModel: devModel,
                afpVersions: s.supportedAFPVersions,
                supportedUAMs: s.supportedUAMs
            ))
        }

        // 5. Remote Control hosts (ANA/ARD, Timbuktu, Program Linking) with OS-era metadata from ANA inventory
        let anaMachineByID = Dictionary(uniqueKeysWithValues: anaService.machines.map { ($0.id, $0) })
        let remoteInputs: [NetworkMapRemoteHostInput] = remoteControlHosts.map { host in
            let net = host.anaEndpoint?.network ?? host.timbuktuEndpoint?.network ?? host.programLinkingEndpoint?.network
            let nd = host.anaEndpoint?.node ?? host.timbuktuEndpoint?.node ?? host.programLinkingEndpoint?.node
            let ip = host.anaEndpoint?.ipAddress ?? host.timbuktuEndpoint?.ipAddress ?? host.programLinkingEndpoint?.ipAddress
            let rawIface = host.anaEndpoint?.interface ?? host.timbuktuEndpoint?.interface ?? host.programLinkingEndpoint?.interface ?? ""

            let matchedANA: ANALabMachine? = {
                if let epID = host.anaEndpoint?.id, let direct = anaMachineByID[epID] {
                    return direct
                }
                if let net, let nd {
                    return anaService.machines.first { machine in
                        if case .appleTalk(let addr) = machine.endpoint.transportAddress {
                            return addr.network == net && addr.node == nd
                        }
                        return false
                    }
                }
                return nil
            }()

            let hint = knownAFPMachineByName[host.name.lowercased()]
            let osVersion = matchedANA?.inventory?.osVersion ?? host.anaEndpoint?.osVersion ?? hint?.osVersion
            let machineModel = matchedANA?.inventory?.machineModel ?? hint?.machineType
            let macAddress = matchedANA?.inventory?.macAddress

            let resolvedIface = rawIface.isEmpty ? selectedInterfaceName : rawIface
            let peerCounts: AppleTalkPacketCounts = {
                if let net, let nd {
                    return trafficSnapshot(for: resolvedIface).counts(forNetwork: net, node: nd)
                }
                return AppleTalkPacketCounts()
            }()

            return NetworkMapRemoteHostInput(
                id: host.id,
                name: host.name,
                zone: host.zone,
                network: net,
                node: nd,
                ipAddress: ip,
                port: host.anaEndpoint?.port ?? host.timbuktuEndpoint?.port ?? host.programLinkingEndpoint?.port,
                interfaceName: resolvedIface,
                hasANA: host.anaEndpoint != nil,
                hasTimbuktu: host.timbuktuEndpoint != nil,
                hasPPC: host.programLinkingEndpoint != nil,
                osVersionBCD: nil,
                osVersion: osVersion,
                machineModel: machineModel,
                macAddress: (macAddress?.isEmpty == false) ? macAddress : nil,
                packetCounter: peerCounts.totalPackets,
                rxPacketCounter: peerCounts.rxPackets,
                txPacketCounter: peerCounts.txPackets
            )
        }

        // 6. MacIP IPv4 leases
        let macIPInputs: [NetworkMapMacIPLeaseInput] = macIPGatewayService.leases.map { lease in
            NetworkMapMacIPLeaseInput(
                ipAddress: lease.ipAddress.description,
                network: lease.appleTalkAddress.network,
                node: lease.appleTalkAddress.node,
                interfaceName: macIPGatewayService.boundInterface.isEmpty
                    ? macIPGatewayService.selectedInterface
                    : macIPGatewayService.boundInterface,
                packetCounter: lease.packetsRx &+ lease.packetsTx
            )
        }

        // 7. P2P WebRTC Peers (strictly connected peers only!)
        var p2pInputs: [NetworkMapP2PPeerInput] = []
        let p2pSnap = p2pService.snapshot
        if p2pSnap.isRunning {
            let routerPortsByID = Dictionary(
                effectiveRouterSnap.ports.map { ($0.id.lowercased(), $0) },
                uniquingKeysWith: { first, _ in first }
            )
            var seenPeerIDs = Set<String>()

            // Extract services hosted directly by a remote AfterTalk peer itself (matching its displayName
            // on `p2p:<peerID>`) so they appear as little clickable service icons right on the peer card
            // while preserving the peer's AppleTalk address & AFP/PAP source IDs for direct connections.
            struct PeerHostedServiceInfo {
                var services: [NetworkMapServiceCapability] = []
                var network: UInt16?
                var node: UInt8?
                var interfaceName: String?
                var afpServerID: String?
                var printerID: String?
            }
            func extractPeerHostedServices(peerID: String, displayName: String) -> PeerHostedServiceInfo {
                let peerIface = "p2p:\(peerID)".lowercased()
                let lowerName = displayName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                var info = PeerHostedServiceInfo()
                var kept: [NetworkMapNBPEntityInput] = []
                kept.reserveCapacity(nbpInputs.count)

                for ent in nbpInputs {
                    let matchesPeer = ent.interfaceName.lowercased() == peerIface
                        && !lowerName.isEmpty
                        && ent.object.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == lowerName
                    if matchesPeer {
                        if info.network == nil {
                            info.network = ent.network
                            info.node = ent.node
                            info.interfaceName = ent.interfaceName
                        }
                        let lowerType = ent.type.lowercased()
                        if ent.isAFP || lowerType == "afpserver" {
                            if !info.services.contains(.afp) { info.services.append(.afp) }
                            if info.afpServerID == nil { info.afpServerID = ent.id }
                        } else if ent.isPrinter || ClassicPrinterType.from(nbpType: ent.type) != nil {
                            if !info.services.contains(.pap) { info.services.append(.pap) }
                            if info.printerID == nil { info.printerID = ent.id }
                        } else if lowerType == "timelord" {
                            if !info.services.contains(.time) { info.services.append(.time) }
                        } else if lowerType == "ppctoolbox" {
                            if !info.services.contains(.ppc) { info.services.append(.ppc) }
                        } else if lowerType == "ipgateway" {
                            if !info.services.contains(.macIP) { info.services.append(.macIP) }
                        }
                    } else {
                        kept.append(ent)
                    }
                }
                nbpInputs = kept
                return info
            }

            for peer in p2pSnap.trustedPeers {
                let connState = p2pSnap.connectionStates[peer.peerID] ?? .offline
                guard connState.isConnected else { continue }
                seenPeerIDs.insert(peer.peerID)

                let (isRelayed, latencyMs, label): (Bool, Int?, String) = {
                    switch connState {
                    case .connectedDirect(let ms):
                        return (false, ms, "Direct")
                    case .connectedRelayed(let ms):
                        return (true, ms, "Relayed")
                    default:
                        return (false, nil, connState.displayLabel)
                    }
                }()

                let routerPortID = "p2p-\(peer.peerID.prefix(12).lowercased())"
                let legacyPortID = "p2p:\(peer.peerID.lowercased())"
                var vNets: [UInt16] = []
                if let aliases = p2pSnap.activeAliases[peer.peerID] {
                    for alias in aliases {
                        let start = alias.localAliasRange.start
                        let end = min(alias.localAliasRange.end, start &+ 16)
                        if start <= end {
                            for n in start...end { vNets.append(n) }
                        }
                    }
                }
                var remoteZoneSet: [String] = []
                if !peer.zoneName.isEmpty { remoteZoneSet.append(peer.zoneName) }
                for route in effectiveRouterSnap.routes
                    where route.portID.lowercased() == routerPortID || route.portID.lowercased() == legacyPortID {
                    for z in route.zones where !z.isEmpty && !remoteZoneSet.contains(where: { AppleTalkNameCodec.equalsCaseInsensitive($0, z) }) {
                        remoteZoneSet.append(z)
                    }
                }
                let routerPkt = (
                    routerPortsByID[routerPortID]
                        ?? routerPortsByID[legacyPortID]
                ).map { $0.rxPackets &+ $0.txPackets } ?? 0
                let bridgePkt = p2pSnap.peerPacketCounts[peer.peerID] ?? p2pSnap.peerPacketCounts[peer.peerID.lowercased()] ?? 0
                let pktCount = max(routerPkt, bridgePkt)
                let hosted = extractPeerHostedServices(peerID: peer.peerID, displayName: peer.displayName)

                p2pInputs.append(NetworkMapP2PPeerInput(
                    peerID: peer.peerID,
                    displayName: peer.displayName,
                    zoneName: peer.zoneName,
                    isConnected: true,
                    isRelayed: isRelayed,
                    latencyMs: latencyMs,
                    stateLabel: label,
                    virtualNetworks: vNets,
                    remoteZones: remoteZoneSet,
                    remoteFabricByZone: networkMapState.demoP2PRemoteFabricsByPeerID[peer.peerID] ?? [:],
                    hostedServices: hosted.services,
                    hostedAppleTalkNetwork: hosted.network,
                    hostedAppleTalkNode: hosted.node,
                    hostedInterfaceName: hosted.interfaceName,
                    hostedAFPServerID: hosted.afpServerID,
                    hostedPrinterID: hosted.printerID,
                    packetCounter: pktCount
                ))
            }

            // Include active public/browser guest and same-browser room peers as well
            for guestID in p2pSnap.activeGuestPeerIDs where !seenPeerIDs.contains(guestID) {
                let connState = p2pSnap.connectionStates[guestID] ?? .connectedDirect(latencyMs: nil)
                guard connState.isConnected else { continue }
                let card = p2pSnap.directoryPeers.first(where: { $0.peerID == guestID })
                let (isRelayed, latencyMs, label): (Bool, Int?, String) = {
                    switch connState {
                    case .connectedDirect(let ms):
                        return (false, ms, "Direct")
                    case .connectedRelayed(let ms):
                        return (true, ms, "Relayed")
                    default:
                        return (false, nil, connState.displayLabel)
                    }
                }()
                let guestName = card?.displayName ?? "Guest Peer"
                let guestRouterPortID = "p2p-\(guestID.prefix(12).lowercased())"
                let guestLegacyPortID = "p2p:\(guestID.lowercased())"
                var guestVNets: [UInt16] = []
                if let aliases = p2pSnap.activeAliases[guestID] ?? p2pSnap.activeAliases[guestID.lowercased()] {
                    for alias in aliases {
                        let start = alias.localAliasRange.start
                        let end = min(alias.localAliasRange.end, start &+ 16)
                        if start <= end {
                            for n in start...end { guestVNets.append(n) }
                        }
                    }
                }
                var guestZones: [String] = []
                if let z = card?.zoneName, !z.isEmpty { guestZones.append(z) }
                for route in effectiveRouterSnap.routes
                    where route.portID.lowercased() == guestRouterPortID || route.portID.lowercased() == guestLegacyPortID {
                    for z in route.zones where !z.isEmpty && !guestZones.contains(where: { AppleTalkNameCodec.equalsCaseInsensitive($0, z) }) {
                        guestZones.append(z)
                    }
                }
                let guestRouterPkt = (
                    routerPortsByID[guestRouterPortID]
                        ?? routerPortsByID[guestLegacyPortID]
                ).map { $0.rxPackets &+ $0.txPackets } ?? 0
                let guestBridgePkt = p2pSnap.peerPacketCounts[guestID] ?? p2pSnap.peerPacketCounts[guestID.lowercased()] ?? 0
                let guestPktCount = max(guestRouterPkt, guestBridgePkt)
                let hosted = extractPeerHostedServices(peerID: guestID, displayName: guestName)
                p2pInputs.append(NetworkMapP2PPeerInput(
                    peerID: guestID,
                    displayName: guestName,
                    zoneName: guestZones.first ?? card?.zoneName ?? "",
                    isConnected: true,
                    isRelayed: isRelayed,
                    latencyMs: latencyMs,
                    stateLabel: label,
                    virtualNetworks: guestVNets,
                    remoteZones: guestZones,
                    hostedServices: hosted.services,
                    hostedAppleTalkNetwork: hosted.network,
                    hostedAppleTalkNode: hosted.node,
                    hostedInterfaceName: hosted.interfaceName,
                    hostedAFPServerID: hosted.afpServerID,
                    hostedPrinterID: hosted.printerID,
                    packetCounter: guestPktCount
                ))
            }
        }

        // 8. RTMP Downstream Routers (`nextIR`), Hardware Bridges & AURP Tunnels
        var routerInputs: [NetworkMapRouterGatewayInput] = []
        let rSnap = effectiveRouterSnap
        if rSnap.isRunning {
            let routesByPort = Dictionary(grouping: rSnap.routes, by: \.portID)
            let portByID = Dictionary(uniqueKeysWithValues: rSnap.ports.map { ($0.id, $0) })

            for port in rSnap.ports where port.kind == .aurp && port.isActive {
                let portRoutes = routesByPort[port.id] ?? []
                let ranges = portRoutes.map { ($0.networkRange.start, $0.networkRange.end) }
                let zones = Array(Set(port.zones + portRoutes.flatMap(\.zones))).sorted()
                let minHops = max(1, Int(portRoutes.map(\.hops).min() ?? 1))
                let routeInputs = portRoutes.map { r in
                    NetworkMapRouterRouteInput(
                        rangeStart: r.networkRange.start,
                        rangeEnd: r.networkRange.end,
                        hops: Int(r.hops),
                        zones: r.zones,
                        isExtended: r.isExtended,
                        nextHopAddress: r.nextHop.map { "\($0.network).\($0.node)" }
                    )
                }
                routerInputs.append(NetworkMapRouterGatewayInput(
                    id: "aurp-\(port.id)",
                    label: port.interface.isEmpty ? "AURP Tunnel" : "AURP \(port.interface)",
                    isAURP: true,
                    portID: port.id,
                    hopCount: minHops,
                    networkRanges: ranges,
                    zones: zones,
                    routeEntries: routeInputs,
                    packetCounter: port.rxPackets &+ port.txPackets &+ port.forwardedPackets
                ))
            }

            let aurpAndP2PPortIDs = Set(rSnap.ports.filter { $0.kind == .aurp || $0.kind == .p2p }.map(\.id))
            let multiHopRoutes = rSnap.routes.filter { $0.hops > 0 && !aurpAndP2PPortIDs.contains($0.portID) }
            let groupedByNextHop = Dictionary(grouping: multiHopRoutes) { route in
                let hopPart = route.nextHop.map { "\($0.network).\($0.node)" } ?? route.portID
                return "\(route.portID)|\(hopPart)"
            }
            for (_, routes) in groupedByNextHop.sorted(by: { $0.key < $1.key }) {
                let ranges = routes.map { ($0.networkRange.start, $0.networkRange.end) }
                let zones = Array(Set(routes.flatMap(\.zones))).sorted()
                let minHops = max(1, Int(routes.map(\.hops).min() ?? 1))
                let portID = routes.first?.portID ?? ""
                let parentPort = portByID[portID]
                let nextHopStr = routes.first?.nextHop.map { "\($0.network).\($0.node)" }
                let hopKey = nextHopStr ?? portID
                let portPkts = parentPort.map { $0.forwardedPackets } ?? 0
                let routeInputs = routes.map { r in
                    NetworkMapRouterRouteInput(
                        rangeStart: r.networkRange.start,
                        rangeEnd: r.networkRange.end,
                        hops: Int(r.hops),
                        zones: r.zones,
                        isExtended: r.isExtended,
                        nextHopAddress: r.nextHop.map { "\($0.network).\($0.node)" }
                    )
                }
                // Detect non-extended single-network LocalTalk downstream bridge attached on an extended EtherTalk port
                let isLocalTalkBridge = (parentPort?.kind == .etherTalk || parentPort?.kind == .udpEthernet)
                    && !routes.isEmpty
                    && routes.allSatisfy { !$0.isExtended && $0.networkRange.start == $0.networkRange.end }
                routerInputs.append(NetworkMapRouterGatewayInput(
                    id: "rtmp-\(hopKey)",
                    label: "Router \(hopKey)",
                    isAURP: false,
                    portID: portID,
                    parentInterfaceName: parentPort?.interface ?? portID,
                    downstreamFabric: isLocalTalkBridge ? .localTalk : nil,
                    isHardwareBridge: isLocalTalkBridge,
                    nextHopAddress: nextHopStr,
                    hopCount: minHops,
                    networkRanges: ranges,
                    zones: zones,
                    routeEntries: routeInputs,
                    packetCounter: portPkts
                ))
            }
        }

        // Also surface learned `A-ROUTER` gateways discovered passively via NBP/ZIP/RTMP on local
        // browsing interfaces when remote NBP entities sit outside that interface's local cable range.
        let existingRouterNextHops = Set(routerInputs.compactMap(\.nextHopAddress))
        for port in localPorts {
            guard let rInfo = nbpBrowser.routerInfo(for: port.interfaceName) else { continue }
            let nextHopStr = "\(rInfo.address.network).\(rInfo.address.node)"
            guard !existingRouterNextHops.contains(nextHopStr) else { continue }
            let remoteOnIface = nbpInputs.filter { ent in
                ent.interfaceName.caseInsensitiveCompare(port.interfaceName) == .orderedSame
                    && ent.network != 0
                    && (ent.network < rInfo.networkRange.start || ent.network > rInfo.networkRange.end)
            }
            guard !remoteOnIface.isEmpty else { continue }
            let remoteNets = Array(Set(remoteOnIface.map(\.network))).sorted()
            let remoteZones = Array(Set(remoteOnIface.map(\.zone).filter { !$0.isEmpty && $0 != "*" })).sorted()
            routerInputs.append(NetworkMapRouterGatewayInput(
                id: "arouter-\(port.interfaceName.lowercased())-\(nextHopStr)",
                label: "Router \(nextHopStr)",
                isAURP: false,
                portID: port.id,
                parentInterfaceName: port.interfaceName,
                nextHopAddress: nextHopStr,
                hopCount: 1,
                networkRanges: remoteNets.map { ($0, $0) },
                zones: remoteZones
            ))
        }

        // Optional QA/demo downstream router chains (always empty in live production mode)
        if !networkMapState.demoExtraRouterGateways.isEmpty {
            routerInputs.append(contentsOf: networkMapState.demoExtraRouterGateways)
        }

        // 9. Active ARAP / PPP Dial-In Clients
        let arapInputs: [NetworkMapARAPClientInput] = arapService.snapshot.clients.map { client in
            NetworkMapARAPClientInput(
                id: client.id,
                label: client.userDisplay,
                protocolLabel: client.protocolDisplay,
                addressDisplay: client.addressDisplay,
                zone: arapService.snapshot.zone,
                network: client.assignedAddress?.network,
                node: client.assignedAddress?.node,
                isConnected: true,
                packetCounter: client.rxPackets &+ client.txPackets
            )
        }

        // 10. Aggregate known zones
        var allZones = Set<String>(nbpBrowser.availableZones)
        for z in networkInspector.inspection.zones { allZones.insert(z) }
        for z in effectiveRouterSnap.zones { allZones.insert(z.zoneName) }
        allZones.remove("*")
        allZones.remove("")

        let localTrafficTotal = trafficByInterface.values.reduce(UInt64(0)) { $0 &+ $1.totalPackets }
        let p2pTrafficTotal = p2pInputs.reduce(UInt64(0)) { $0 &+ $1.packetCounter }

        // 11. Aggregate observed third-party bus & cross-fabric routed peer-to-peer flows
        //     (`wasm0` virtual switch, shared `LToUDP` multicast bus, and `AppleTalkRouter`).
        var peerFlowInputs: [NetworkMapPeerFlowInput] = []
        var seenFlowIfaces = Set<String>()
        for (ifaceKey, snap) in trafficByInterface {
            seenFlowIfaces.insert(ifaceKey)
            for (flowKey, count) in snap.peerFlows where count > 0 {
                peerFlowInputs.append(NetworkMapPeerFlowInput(
                    sourceNetwork: flowKey.source.network,
                    sourceNode: flowKey.source.node,
                    destinationNetwork: flowKey.destination.network,
                    destinationNode: flowKey.destination.node,
                    interfaceName: ifaceKey,
                    packetCounter: count
                ))
            }
        }
        for (ifaceKey, flows) in AppleTalkInterfaceTrafficRegistry.shared.allPeerFlowsByInterface()
            where !seenFlowIfaces.contains(ifaceKey) {
            for (flowKey, count) in flows where count > 0 {
                peerFlowInputs.append(NetworkMapPeerFlowInput(
                    sourceNetwork: flowKey.source.network,
                    sourceNode: flowKey.source.node,
                    destinationNetwork: flowKey.destination.network,
                    destinationNode: flowKey.destination.node,
                    interfaceName: ifaceKey,
                    packetCounter: count
                ))
            }
        }
        for (flowKey, count) in AppleTalkInterfaceTrafficRegistry.shared.routedFlowSnapshot().peerFlows
            where count > 0 {
            peerFlowInputs.append(NetworkMapPeerFlowInput(
                sourceNetwork: flowKey.source.network,
                sourceNode: flowKey.source.node,
                destinationNetwork: flowKey.destination.network,
                destinationNode: flowKey.destination.node,
                interfaceName: nil,
                packetCounter: count
            ))
        }

        let input = NetworkMapInput(
            hubName: resolvedNetworkMapHubName(),
            hubAddress: hubAddress,
            activeHubServices: activeHubServices,
            hubCapabilities: hubCapabilities,
            hubPacketCounter: hubPacketCounter &+ localTrafficTotal &+ p2pTrafficTotal,
            localPorts: localPorts,
            nbpEntities: nbpInputs,
            tcpServers: tcpInputs,
            remoteControlHosts: remoteInputs,
            macIPLeases: macIPInputs,
            p2pPeers: p2pInputs,
            routerGateways: routerInputs,
            arapClients: arapInputs,
            zones: Array(allZones).sorted(),
            hardwareIconOverrides: networkMapState.hardwareIconOverrides,
            gameLatencyByNodeKey: networkMapState.gameLatencyByNodeKey,
            peerFlows: peerFlowInputs
        )
        let snapshot = NetworkMapSnapshot.build(from: input)
        syncGameLobbyMonitoring(for: snapshot)
        return snapshot
    }

    /// Syncs discovered LAN game lobby sockets to `P2PService` (for always-on low-latency DDP priority)
    /// and to the non-blocking `NetworkMapGameLatencyMonitor` (0% idle CPU when no games exist).
    private func syncGameLobbyMonitoring(for snapshot: NetworkMapSnapshot) {
        let lobbies = snapshot.activeGameLobbies
        let sockets = Set(lobbies.map(\.socket))
        let p2pKey = "\(lobbies.count)|\(sockets.sorted().map(String.init).joined(separator: ","))"
        if p2pKey != networkMapState.lastSyncedP2PGameKey {
            networkMapState.lastSyncedP2PGameKey = p2pKey
            p2pService.updateActiveGameLobbies(count: lobbies.count, sockets: sockets)
        }

        // Never launch live AEP Echo probes during offline mock/screenshot mode.
        guard !isInteractiveMockMode, !networkMapState.isGameLatencyDemoSeeded else {
            return
        }

        var targetsByKey: [String: NetworkMapGameLatencyMonitor.Target] = [:]
        for lobby in lobbies {
            let key = lobby.nodeAddressKey
            if targetsByKey[key] == nil {
                targetsByKey[key] = NetworkMapGameLatencyMonitor.Target(
                    network: lobby.network,
                    node: lobby.node,
                    interfaceName: lobby.interfaceName
                )
            }
        }
        let sortedTargets = targetsByKey.values.sorted { $0.nodeKey < $1.nodeKey }
        let targetsKey = sortedTargets.map { "\($0.nodeKey)|\($0.interfaceName)" }.joined(separator: ";")
        guard targetsKey != networkMapState.lastMonitoredGameTargetsKey else { return }
        networkMapState.lastMonitoredGameTargetsKey = targetsKey

        if sortedTargets.isEmpty {
            if let monitor = networkMapState.gameLatencyMonitor {
                Task { await monitor.updateTargets([]) }
            }
            if !networkMapState.gameLatencyByNodeKey.isEmpty {
                networkMapState.gameLatencyByNodeKey.removeAll()
            }
            return
        }

        let monitor: NetworkMapGameLatencyMonitor
        if let existing = networkMapState.gameLatencyMonitor {
            monitor = existing
        } else {
            let defaultIface = selectedInterfaceName
            let useXPCDefault = shouldUseHelper(forInterface: defaultIface)
            let created = NetworkMapGameLatencyMonitor(
                pollInterval: .seconds(3),
                maxWindowSize: 8,
                probe: { target in
                    await Self.probeGameHostAEPOnce(
                        target: target,
                        fallbackInterface: defaultIface,
                        useXPC: useXPCDefault
                    )
                },
                onUpdate: { [weak self] updated in
                    Task { @MainActor [weak self] in
                        guard let self, !self.networkMapState.isGameLatencyDemoSeeded else { return }
                        self.networkMapState.gameLatencyByNodeKey = updated
                    }
                }
            )
            networkMapState.gameLatencyMonitor = created
            monitor = created
        }
        Task {
            await monitor.updateTargets(sortedTargets)
        }
    }

    /// Runs a single bounded, non-blocking AEP Echo probe (`DDP type 4`, SAS socket 4)
    /// against an active game-lobby host and returns RTT in milliseconds (or `nil` on timeout).
    private static func probeGameHostAEPOnce(
        target: NetworkMapGameLatencyMonitor.Target,
        fallbackInterface: String,
        useXPC: Bool
    ) async -> Double? {
        let rawIface = target.interfaceName.isEmpty ? fallbackInterface : target.interfaceName
        let lower = rawIface.lowercased()
        let spec: AppleTalkToolTransportSpec
        if lower.hasPrefix(LToUDPConstants.interfacePrefix),
           let parsed = LToUDPConstants.parseSpec(rawIface) {
            spec = .ltoUDP(group: parsed.group, port: parsed.port)
        } else if lower.hasPrefix(AURPConstants.interfacePrefix),
                  let parsed = AURPConstants.parseSpec(rawIface) {
            spec = .aurp(peerHost: parsed.peerHost, peerPort: parsed.peerPort, localPort: AURPConstants.defaultPort)
        } else {
            let effectiveIface = (lower.hasPrefix("p2p:") || rawIface.isEmpty) ? fallbackInterface : rawIface
            guard !effectiveIface.isEmpty else { return nil }
            spec = .etherTalk(interface: effectiveIface, useXPC: useXPC)
        }

        let clientSocket: UInt8 = 241
        let io = spec.makeDatagramIO(socket: clientSocket, preferredNode: nil)
        do {
            try await io.open(interface: spec.interfaceSpec, promiscuous: true)
            let client = AEPPingClient(io: io)
            let config = AEPPingConfiguration(
                count: 1,
                interval: .milliseconds(50),
                timeout: .milliseconds(900),
                payloadSize: 16,
                sourceSocket: clientSocket
            )
            let result = try await client.ping(target: target.echoAddress, configuration: config)
            await io.close()
            return result.replies.first?.roundTripMilliseconds
        } catch {
            await io.close()
            return nil
        }
    }

    // MARK: - Per-Host Hardware Icon Override Persistence & Chooser Icon Resolution

    /// Persists a manual hardware icon override (`nil` = Automatic) for a Network Map node
    /// keyed by its stable identity (MAC / AppleTalk address / TCP host / hostname).
    func setHardwareIconOverride(_ icon: VintageHardwareIcon?, for node: NetworkMapNode) {
        let store = VintageHardwareIconOverrideStore()
        networkMapState.hardwareIconOverrides = store.setOverride(icon, for: node.hardwareHostIdentity)
    }

    /// Resolves the 16pt display texture for a Chooser AppleShare server row (honoring
    /// manual per-host overrides and automatic vintage Mac detection, falling back cleanly
    /// to the classic `appleShare16` icon when generic).
    func resolvedChooserServerIcon(for row: ChooserServerRow) -> ImTextureID {
        let icons = SystemIconTextures.shared
        let overrides = networkMapState.hardwareIconOverrides
        let resolved: VintageHardwareIcon?

        switch row {
        case .discovered(let srv):
            let identity = VintageHardwareHostIdentity(
                appleTalkAddress: "\(srv.network).\(srv.node)",
                hostname: srv.displayName
            )
            let hint = networkMapState.demoDeviceHints[srv.displayName.lowercased()]
            resolved = VintageHardwareIconOverrideStore.resolveOverride(for: identity, in: overrides)
                ?? VintageHardwareIconCatalog.detectAutomaticHardwareIcon(
                    isDedicatedPrinter: false,
                    machineType: hint?.machineType,
                    displayName: srv.displayName
                )

        case .bonjour(let srv):
            let identity = VintageHardwareHostIdentity(
                tcpHost: srv.resolvedHost,
                hostname: srv.displayName
            )
            resolved = VintageHardwareIconOverrideStore.resolveOverride(for: identity, in: overrides)
                ?? VintageHardwareIconCatalog.detectAutomaticHardwareIcon(
                    isDedicatedPrinter: false,
                    bonjourModel: srv.deviceModel,
                    machineType: srv.machineType,
                    displayName: srv.displayName
                )

        case .slp(let srv):
            let identity = VintageHardwareHostIdentity(
                tcpHost: srv.host,
                hostname: srv.displayName
            )
            let devModel = bonjourBrowser.deviceModel(forHostName: srv.displayName)
                ?? bonjourBrowser.deviceModel(forHostName: srv.serviceName)
            resolved = VintageHardwareIconOverrideStore.resolveOverride(for: identity, in: overrides)
                ?? VintageHardwareIconCatalog.detectAutomaticHardwareIcon(
                    isDedicatedPrinter: false,
                    bonjourModel: devModel,
                    displayName: srv.displayName
                )

        case .saved(let saved):
            let isAT = saved.transportType == "ethertalk"
            let identity = VintageHardwareHostIdentity(
                appleTalkAddress: isAT ? saved.host : nil,
                tcpHost: isAT ? nil : saved.host,
                hostname: saved.name
            )
            resolved = VintageHardwareIconOverrideStore.resolveOverride(for: identity, in: overrides)
                ?? VintageHardwareIconCatalog.detectAutomaticHardwareIcon(
                    isDedicatedPrinter: false,
                    displayName: saved.name
                )

        case .sectionHeader:
            resolved = nil
        }

        if let hw = resolved {
            let tex = icons.vintageHardwareIcon32(for: hw)
            if tex != ImTextureID_Invalid { return tex }
        }
        return icons.appleShare16
    }

    /// Resolves the 16pt display texture for a Chooser Printer row (ImageWriter / StyleWriter /
    /// LaserWriter from NBP type, cached PAP `product`, or manual per-host override).
    func resolvedChooserPrinterIcon(for printer: DiscoveredServer) -> ImTextureID {
        let icons = SystemIconTextures.shared
        let identity = VintageHardwareHostIdentity(
            appleTalkAddress: "\(printer.network).\(printer.node)",
            hostname: printer.displayName
        )
        if let manual = VintageHardwareIconOverrideStore.resolveOverride(
            for: identity,
            in: networkMapState.hardwareIconOverrides
        ) {
            return icons.vintageHardwareIcon32(for: manual)
        }
        let papProduct = (laserWriterUtility.selectedPrinterID == printer.id)
            ? laserWriterUtility.diagnostics?.product
            : nil
        let detected = VintageHardwareIconCatalog.hardwareIconForPrinter(
            nbpTypes: [printer.type],
            papProduct: papProduct,
            displayName: printer.displayName
        )
        switch detected {
        case .imageWriter:
            return icons.imageWriter16 != ImTextureID_Invalid ? icons.imageWriter16 : icons.imageWriter32
        case .styleWriter:
            return icons.styleWriter16 != ImTextureID_Invalid ? icons.styleWriter16 : icons.styleWriter32
        case .laserWriter:
            return icons.laserWriter16 != ImTextureID_Invalid ? icons.laserWriter16 : icons.laserWriter32
        default:
            return icons.vintageHardwareIcon32(for: detected)
        }
    }

    /// Resolves the 14–16pt display texture for a Chooser Remote Control computer row.
    func resolvedChooserRemoteHostIcon(for host: RemoteControlHost) -> ImTextureID {
        let icons = SystemIconTextures.shared
        let net = host.anaEndpoint?.network ?? host.timbuktuEndpoint?.network ?? host.programLinkingEndpoint?.network
        let nd = host.anaEndpoint?.node ?? host.timbuktuEndpoint?.node ?? host.programLinkingEndpoint?.node
        let atAddr = net.flatMap { n in nd.map { "\(n).\($0)" } }
        let ip = host.anaEndpoint?.ipAddress ?? host.timbuktuEndpoint?.ipAddress ?? host.programLinkingEndpoint?.ipAddress
        let matchedANA = anaMachine(for: host)
        let identity = VintageHardwareHostIdentity(
            macAddress: matchedANA?.inventory?.macAddress,
            appleTalkAddress: atAddr,
            tcpHost: ip,
            hostname: host.name
        )
        if let manual = VintageHardwareIconOverrideStore.resolveOverride(
            for: identity,
            in: networkMapState.hardwareIconOverrides
        ) {
            return icons.vintageHardwareIcon32(for: manual)
        }
        let hint = networkMapState.demoDeviceHints[host.name.lowercased()]
        if let detected = VintageHardwareIconCatalog.detectAutomaticHardwareIcon(
            isDedicatedPrinter: false,
            bonjourModel: bonjourBrowser.deviceModel(forHostName: host.name),
            machineType: matchedANA?.inventory?.machineModel ?? hint?.machineType,
            displayName: host.name
        ) {
            return icons.vintageHardwareIcon32(for: detected)
        }
        return icons.monitor16
    }

    // MARK: - Unified Platinum Get Info Inspector Modal

    /// Opens the Platinum Remote Computer Get Info (`Cmd+I`) floating window for a Network Map
    /// or Chooser node and starts concurrent progressive multi-protocol probing.
    func openNetworkMapInspector(for node: NetworkMapNode, standalone: Bool = false) {
        if networkMapState.inspectorNodeID != node.id {
            networkMapState.clipboardStatusText = ""
        }
        networkMapState.selectedNodeID = node.id
        networkMapState.inspectorNodeID = node.id
        networkMapState.isInspectorOpen = true

        let target = buildRemoteHostProbeTarget(for: node)
        let iface = target.interfaceName ?? ""
        let useXPC = (!iface.isEmpty && iface != "udp") ? shouldUseHelper(forInterface: iface) : false
        let skipLive = isInteractiveMockMode
            || node.kind == .hub
            || node.kind.isBranch
            || (anaService.isDemoMode && ppcService.isDemoMode)
        networkMapState.remoteHostInspector.inspect(
            target: target,
            standaloneNode: standalone ? node : nil,
            useXPC: useXPC,
            skipLiveProbe: skipLive
        )
        SetWindowFocus.now(AfterTalkWindowID.networkMapInspector)
    }

    /// Re-runs progressive passive probing for the currently open Get Info window.
    func refreshRemoteHostInspector() {
        let snap = buildNetworkMapSnapshot()
        guard let node = activeInspectorNode(in: snap) else { return }
        let isStandalone = snap.node(withID: node.id) == nil
        let target = buildRemoteHostProbeTarget(for: node)
        let iface = target.interfaceName ?? ""
        let useXPC = (!iface.isEmpty && iface != "udp") ? shouldUseHelper(forInterface: iface) : false
        let skipLive = isInteractiveMockMode || node.kind == .hub || node.kind.isBranch
        networkMapState.remoteHostInspector.inspect(
            target: target,
            standaloneNode: isStandalone ? node : nil,
            useXPC: useXPC,
            skipLiveProbe: skipLive
        )
    }

    /// Runs an on-demand authenticated Deep Probe (ANA `0x16` + Program Linking Finder AE)
    /// for the currently open Get Info window.
    func runDeepProbeForInspector(credentials: RemoteHostDeepProbeCredentials) {
        let iface = networkMapState.remoteHostInspector.target?.interfaceName ?? ""
        let useXPC = (!iface.isEmpty && iface != "udp") ? shouldUseHelper(forInterface: iface) : false
        networkMapState.remoteHostInspector.runDeepProbe(credentials: credentials, useXPC: useXPC)
    }

    /// Opens the Deep Probe credential modal pre-filled with any known session username/password,
    /// or runs immediately if cached ANA credentials or Guest PPC are already available.
    func promptOrRunDeepProbeForInspector(for node: NetworkMapNode) {
        let ctrl = networkMapState.remoteHostInspector
        let host = remoteControlHost(for: node)
        let machine = host.flatMap { self.anaMachine(for: $0) }
        if ctrl.deepUsername.isEmpty {
            if let user = machine?.sessionUsername, !user.isEmpty {
                ctrl.deepUsername = user
            } else if !ppcService.username.isEmpty {
                ctrl.deepUsername = ppcService.username
            }
        }
        if ctrl.deepPassword.isEmpty {
            if !ppcService.password.isEmpty {
                ctrl.deepPassword = ppcService.password
            }
        }
        if ctrl.deepANAPassword.isEmpty {
            if let pass = machine?.sessionPassword, !pass.isEmpty {
                ctrl.deepANAPassword = pass
            }
        }
        ctrl.deepError = ""
        ctrl.showDeepProbeModal = true
    }

    /// Returns the currently inspected `NetworkMapNode` from either the live Network Map snapshot
    /// or the Chooser standalone fallback.
    func activeInspectorNode(in snapshot: NetworkMapSnapshot) -> NetworkMapNode? {
        if let id = networkMapState.inspectorNodeID, let live = snapshot.node(withID: id) {
            return live
        }
        return networkMapState.remoteHostInspector.standaloneNode
    }

    /// Builds a `RemoteHostProbeTarget` aggregating all known NBP entities, TCP endpoints,
    /// MacIP leases, and cached ANA/Timbuktu/PPC metadata for `node`.
    func buildRemoteHostProbeTarget(for node: NetworkMapNode) -> RemoteHostProbeTarget {
        var knownEntities: [RemoteHostNBPEntity] = []
        var afpSock: UInt8?
        var anaSock: UInt8?
        var anaUDPPort: UInt16?
        var tbSock: UInt8?
        var tbUDPPort: UInt16?
        var ppcSock: UInt8?
        var eppcPort: UInt16?
        var papSock: UInt8?
        var papType: String?

        func ingestEntity(
            object: String,
            type: String,
            zone: String,
            network: UInt16,
            node nd: UInt8,
            socket: UInt8
        ) {
            let matchesAddr = (node.appleTalkNetwork == network && node.appleTalkNode == nd)
            let matchesName = (node.appleTalkNetwork == nil && object.caseInsensitiveCompare(node.title) == .orderedSame)
            guard matchesAddr || matchesName else { return }
            let ent = RemoteHostNBPEntity(
                object: object,
                type: type,
                zone: zone,
                network: network,
                node: nd,
                socket: socket
            )
            if !knownEntities.contains(where: {
                $0.type.caseInsensitiveCompare(ent.type) == .orderedSame && $0.socket == ent.socket
            }) {
                knownEntities.append(ent)
            }
            let lower = type.lowercased()
            if lower == "afpserver" && afpSock == nil { afpSock = socket }
            else if (lower == "mls 2.0" || lower == "mls 1.0") && anaSock == nil { anaSock = socket }
            else if lower.hasPrefix("timbuktu") && tbSock == nil { tbSock = socket }
            else if lower == "ppctoolbox" && ppcSock == nil { ppcSock = socket }
            else if ClassicPrinterType.from(nbpType: type) != nil && papSock == nil {
                papSock = socket
                papType = type
            }
        }

        for s in discoveredServers {
            ingestEntity(object: s.object, type: s.type, zone: s.zone, network: s.network, node: s.node, socket: s.socket)
        }
        for p in discoveredPrinters {
            ingestEntity(object: p.object, type: p.type, zone: p.zone, network: p.network, node: p.node, socket: p.socket)
        }
        for e in nbpBrowser.allEntries {
            ingestEntity(object: e.object, type: e.type, zone: e.zone, network: e.network, node: e.node, socket: e.socket)
        }
        for e in networkInspector.inspection.entities {
            ingestEntity(object: e.object, type: e.type, zone: e.zone, network: e.network, node: e.node, socket: e.socket)
        }

        let rcHost = remoteControlHost(for: node)
        var seedANA: RemoteHostANAStatusInfo?
        var resolvedTCPHost = node.tcpHost
        if let rcHost {
            if let anaEP = rcHost.anaEndpoint {
                if anaEP.isUDP {
                    anaUDPPort = anaEP.port ?? ANAConstants.udpPort
                    if resolvedTCPHost == nil { resolvedTCPHost = anaEP.ipAddress }
                } else if anaSock == nil {
                    anaSock = anaEP.socket ?? ANAConstants.ddpSocket
                }
                if let machine = anaMachine(for: rcHost), let inv = machine.inventory {
                    seedANA = RemoteHostANAStatusInfo(inventory: inv)
                }
            }
            if let tbEP = rcHost.timbuktuEndpoint {
                if tbEP.isIP {
                    tbUDPPort = tbEP.port ?? TimbuktuConstants.defaultUDPPort
                    if resolvedTCPHost == nil { resolvedTCPHost = tbEP.ipAddress }
                } else if tbSock == nil {
                    tbSock = tbEP.socket ?? 141
                }
            }
            if let ppcEP = rcHost.programLinkingEndpoint {
                if ppcEP.isEPPCTCP {
                    eppcPort = ppcEP.port ?? PPCConstants.defaultEPPCPort
                    if resolvedTCPHost == nil { resolvedTCPHost = ppcEP.ipAddress }
                } else if ppcSock == nil {
                    ppcSock = ppcEP.socket ?? 70
                }
            }
        }

        if node.services.contains(.ana) && anaSock == nil && anaUDPPort == nil && node.appleTalkNetwork != nil {
            anaSock = ANAConstants.ddpSocket
        }

        return RemoteHostProbeTarget(
            id: node.id,
            title: node.title,
            zone: node.zone,
            fabricLabel: node.fabric.displayName,
            interfaceName: node.interfaceName,
            appleTalkNetwork: node.appleTalkNetwork,
            appleTalkNode: node.appleTalkNode,
            tcpHost: resolvedTCPHost,
            tcpPort: node.tcpPort,
            macIPAddress: node.macIPAddress,
            hopCount: node.hopCount,
            peerLatencyMs: node.latencyMs,
            isRelayed: node.isRelayed,
            isDedicatedPrinter: node.isDedicatedPrinter,
            knownNBPEntities: knownEntities,
            afpSocket: afpSock,
            anaSocket: anaSock,
            anaUDPPort: anaUDPPort,
            timbuktuSocket: tbSock,
            timbuktuUDPPort: tbUDPPort,
            ppcSocket: ppcSock,
            eppcPort: eppcPort,
            papSocket: papSock,
            papNBPType: papType,
            seedMachineType: node.machineType,
            seedOSVersion: node.osVersion,
            seedAFPVersions: node.afpVersions,
            seedSupportedUAMs: node.supportedUAMs,
            seedANAInfo: seedANA
        )
    }

    /// Closes the Remote Computer Get Info inspector window cleanly.
    func closeNetworkMapInspector() {
        networkMapState.isInspectorOpen = false
        networkMapState.pendingOpenIconPicker = false
        networkMapState.inspectorNodeID = nil
        networkMapState.clipboardStatusText = ""
        networkMapState.remoteHostInspector.reset()
        if case .networkMapInspector = _focusedWindow {
            _focusedWindow = nil
        }
    }

    // MARK: - Chooser Get Info (`Cmd+I` & Context Menu) Entry Points

    /// Returns `true` when the Chooser view is visible and has a selectable server, printer, or computer.
    func hasSelectedChooserItemForGetInfo() -> Bool {
        guard isChooserBodyVisible else { return false }
        switch selectedChooserService {
        case .appleShare:
            let rows = chooserRows
            let idx = Int(selectedChooserIndex)
            return idx >= 0 && idx < rows.count && rows[idx].isSelectable
        case .printers:
            return selectedPrinter != nil
        case .remoteControl:
            return selectedRemoteControlHost != nil
        }
    }

    /// Opens the unified Remote Computer Get Info (`Cmd+I`) window for the currently selected Chooser item.
    func openGetInfoForSelectedChooserItem() {
        switch selectedChooserService {
        case .appleShare:
            let rows = chooserRows
            let idx = Int(selectedChooserIndex)
            guard idx >= 0, idx < rows.count, rows[idx].isSelectable else { return }
            openGetInfoForChooserServerRow(rows[idx])
        case .printers:
            guard let printer = selectedPrinter else { return }
            openGetInfoForChooserPrinter(printer)
        case .remoteControl:
            guard let host = selectedRemoteControlHost else { return }
            openGetInfoForChooserRemoteControlHost(host)
        }
    }

    /// Opens Remote Computer Get Info for a specific AppleShare row in the Chooser.
    func openGetInfoForChooserServerRow(_ row: ChooserServerRow) {
        let snapshot = buildNetworkMapSnapshot()
        switch row {
        case .discovered(let srv):
            if let matched = snapshot.nodes.first(where: {
                $0.afpServerID == srv.id
                    || ($0.appleTalkNetwork == srv.network && $0.appleTalkNode == srv.node)
            }) {
                openNetworkMapInspector(for: matched)
                return
            }
            let node = NetworkMapNode(
                id: "chooser:nbp:\(srv.id)",
                kind: .localDevice,
                fabric: NetworkMapSnapshot.fabric(forInterface: srv.interface),
                icon: .fileServer,
                title: srv.displayName,
                subtitle: "\(srv.network).\(srv.node)",
                zone: srv.zone,
                appleTalkAddress: "\(srv.network).\(srv.node)",
                appleTalkNetwork: srv.network,
                appleTalkNode: srv.node,
                interfaceName: srv.interface.isEmpty ? selectedInterfaceName : srv.interface,
                services: [.afp],
                afpServerID: srv.id
            )
            openNetworkMapInspector(for: node, standalone: true)

        case .bonjour(let srv):
            if let matched = snapshot.nodes.first(where: {
                $0.afpServerID == srv.id
                    || ($0.tcpHost?.caseInsensitiveCompare(srv.resolvedHost ?? "") == .orderedSame && $0.tcpPort == srv.port)
            }) {
                openNetworkMapInspector(for: matched)
                return
            }
            let node = NetworkMapNode(
                id: "chooser:bonjour:\(srv.id)",
                kind: .localDevice,
                fabric: .tcpIP,
                icon: .fileServer,
                title: srv.displayName,
                subtitle: srv.resolvedHost ?? srv.serviceName,
                tcpHost: srv.resolvedHost ?? srv.serviceName,
                tcpPort: srv.port,
                afpVersions: srv.supportedAFPVersions,
                supportedUAMs: srv.supportedUAMs,
                services: [.afp],
                afpServerID: srv.id,
                afpTransportKind: "bonjour"
            )
            openNetworkMapInspector(for: node, standalone: true)

        case .slp(let srv):
            if let matched = snapshot.nodes.first(where: {
                $0.afpServerID == srv.id
                    || ($0.tcpHost?.caseInsensitiveCompare(srv.host) == .orderedSame && $0.tcpPort == srv.port)
            }) {
                openNetworkMapInspector(for: matched)
                return
            }
            let node = NetworkMapNode(
                id: "chooser:slp:\(srv.id)",
                kind: .localDevice,
                fabric: .tcpIP,
                icon: .fileServer,
                title: srv.displayName,
                subtitle: srv.host,
                tcpHost: srv.host,
                tcpPort: srv.port,
                afpVersions: srv.supportedAFPVersions,
                supportedUAMs: srv.supportedUAMs,
                services: [.afp],
                afpServerID: srv.id,
                afpTransportKind: "slp"
            )
            openNetworkMapInspector(for: node, standalone: true)

        case .saved(let saved):
            let isTCP = saved.transportType.lowercased() == "tcp"
            var net: UInt16?
            var nd: UInt8?
            if !isTCP, let parsed = try? AddressParser.parseAddress(saved.host) {
                net = parsed.network
                nd = parsed.node
            }
            if let matched = snapshot.nodes.first(where: {
                $0.title.caseInsensitiveCompare(saved.name) == .orderedSame
                    || (net != nil && $0.appleTalkNetwork == net && $0.appleTalkNode == nd)
                    || (isTCP && $0.tcpHost?.caseInsensitiveCompare(saved.host) == .orderedSame)
            }) {
                openNetworkMapInspector(for: matched)
                return
            }
            let fabric: NetworkMapFabric = isTCP ? .tcpIP : NetworkMapSnapshot.fabric(forInterface: saved.interface ?? selectedInterfaceName)
            let node = NetworkMapNode(
                id: "chooser:saved:\(saved.key)",
                kind: .localDevice,
                fabric: fabric,
                icon: .fileServer,
                title: saved.name,
                subtitle: saved.host,
                appleTalkAddress: (net != nil && nd != nil) ? "\(net!).\(nd!)" : nil,
                appleTalkNetwork: net,
                appleTalkNode: nd,
                interfaceName: isTCP ? nil : (saved.interface ?? selectedInterfaceName),
                tcpHost: isTCP ? saved.host : nil,
                tcpPort: isTCP ? saved.port : nil,
                services: [.afp]
            )
            openNetworkMapInspector(for: node, standalone: true)

        case .sectionHeader:
            break
        }
    }

    /// Opens Remote Computer Get Info for a specific AppleTalk printer in the Chooser.
    func openGetInfoForChooserPrinter(_ printer: DiscoveredServer) {
        let snapshot = buildNetworkMapSnapshot()
        if let matched = snapshot.nodes.first(where: {
            $0.printerID == printer.id
                || ($0.appleTalkNetwork == printer.network && $0.appleTalkNode == printer.node)
        }) {
            openNetworkMapInspector(for: matched)
            return
        }
        let isIW = printer.type.caseInsensitiveCompare("ImageWriter") == .orderedSame
            || printer.type.caseInsensitiveCompare("LQ") == .orderedSame
        let node = NetworkMapNode(
            id: "chooser:printer:\(printer.id)",
            kind: .localDevice,
            fabric: NetworkMapSnapshot.fabric(forInterface: printer.interface),
            icon: isIW ? .imageWriter : .printer,
            title: printer.displayName,
            subtitle: "\(printer.network).\(printer.node)",
            zone: printer.zone,
            appleTalkAddress: "\(printer.network).\(printer.node)",
            appleTalkNetwork: printer.network,
            appleTalkNode: printer.node,
            interfaceName: printer.interface.isEmpty ? selectedInterfaceName : printer.interface,
            services: [.pap],
            printerID: printer.id
        )
        openNetworkMapInspector(for: node, standalone: true)
    }

    /// Opens Remote Computer Get Info for a specific Remote Control host in the Chooser.
    func openGetInfoForChooserRemoteControlHost(_ host: RemoteControlHost) {
        let snapshot = buildNetworkMapSnapshot()
        let net = host.anaEndpoint?.network ?? host.timbuktuEndpoint?.network ?? host.programLinkingEndpoint?.network
        let nd = host.anaEndpoint?.node ?? host.timbuktuEndpoint?.node ?? host.programLinkingEndpoint?.node
        if let matched = snapshot.nodes.first(where: {
            $0.remoteControlHostID == host.id
                || (net != nil && nd != nil && $0.appleTalkNetwork == net && $0.appleTalkNode == nd)
                || $0.title.caseInsensitiveCompare(host.name) == .orderedSame
        }) {
            openNetworkMapInspector(for: matched)
            return
        }
        var services: [NetworkMapServiceCapability] = []
        if host.anaEndpoint != nil { services.append(.ana) }
        if host.timbuktuEndpoint != nil { services.append(.timbuktu) }
        if host.programLinkingEndpoint != nil { services.append(.ppc) }
        let ip = host.anaEndpoint?.ipAddress ?? host.timbuktuEndpoint?.ipAddress ?? host.programLinkingEndpoint?.ipAddress
        let port = host.anaEndpoint?.port ?? host.timbuktuEndpoint?.port ?? host.programLinkingEndpoint?.port
        let iface = host.primaryInterface
        let fabric: NetworkMapFabric = host.isIPOnly ? .tcpIP : NetworkMapSnapshot.fabric(forInterface: iface)
        let node = NetworkMapNode(
            id: "chooser:rc:\(host.id)",
            kind: .localDevice,
            fabric: fabric,
            icon: .remoteControl,
            title: host.name,
            subtitle: host.addressDisplayString,
            zone: host.zone,
            appleTalkAddress: (net != nil && nd != nil) ? "\(net!).\(nd!)" : nil,
            appleTalkNetwork: net,
            appleTalkNode: nd,
            interfaceName: host.isIPOnly ? nil : (iface.isEmpty ? selectedInterfaceName : iface),
            tcpHost: ip,
            tcpPort: port,
            osVersion: host.anaEndpoint?.osVersion,
            services: services,
            remoteControlHostID: host.id
        )
        openNetworkMapInspector(for: node, standalone: true)
    }

    /// Opens LaserWriter Utility pre-selected to the matching printer node (when applicable).
    func openLaserWriterUtilityForNetworkMapNode(_ node: NetworkMapNode) {
        if let id = node.printerID,
           let printer = discoveredPrinters.first(where: { $0.id == id }) {
            openLaserWriterUtilityWindow(for: printer)
            return
        }
        if let net = node.appleTalkNetwork, let nd = node.appleTalkNode,
           let printer = discoveredPrinters.first(where: { $0.network == net && $0.node == nd }) {
            openLaserWriterUtilityWindow(for: printer)
            return
        }
        openLaserWriterUtilityWindow()
    }

    // MARK: - Network Map Capability-Aware Actions (#349 Context Menu + Get Info Parity)

    /// Connects to an AFP server card from the Network Map (opening Login / File Browser).
    func connectNetworkMapNodeAFP(_ node: NetworkMapNode) {
        if node.afpTransportKind == "bonjour",
           let id = node.afpServerID,
           let bonjour = bonjourServers.first(where: { $0.id == id }) {
            connectBonjourServer(bonjour)
            return
        }
        if node.afpTransportKind == "slp",
           let id = node.afpServerID,
           let slp = slpServers.first(where: { $0.id == id }) {
            connectSLPServer(slp)
            return
        }
        if let id = node.afpServerID,
           let disc = discoveredServers.first(where: { $0.id == id }),
           let selection = serverSelection(for: disc) {
            beginLogin(for: selection)
            return
        }
        if let net = node.appleTalkNetwork, let nd = node.appleTalkNode {
            if let disc = discoveredServers.first(where: { $0.network == net && $0.node == nd }),
               let selection = serverSelection(for: disc) {
                beginLogin(for: selection)
                return
            }
            let fallbackDisc = DiscoveredServer(
                object: node.title,
                type: "AFPServer",
                zone: node.zone,
                network: net,
                node: nd,
                socket: 250,
                interface: node.interfaceName ?? selectedInterfaceName
            )
            if let selection = serverSelection(for: fallbackDisc) {
                beginLogin(for: selection)
                return
            }
        }
        if let host = node.tcpHost, !host.isEmpty {
            beginLogin(for: ServerSelection(
                name: node.title,
                transport: .tcp(host: host, port: node.tcpPort ?? 548)
            ))
            return
        }
        openServerAddressModal()
    }

    /// Triggers PAP printing for a printer node selected in the Network Map.
    func printToNetworkMapNode(_ node: NetworkMapNode) {
        if let id = node.printerID,
           let idx = discoveredPrinters.firstIndex(where: { $0.id == id }) {
            selectPrinter(at: Int32(idx))
            printFileToSelectedPrinter()
            return
        }
        if let net = node.appleTalkNetwork, let nd = node.appleTalkNode,
           let idx = discoveredPrinters.firstIndex(where: { $0.network == net && $0.node == nd }) {
            selectPrinter(at: Int32(idx))
            printFileToSelectedPrinter()
            return
        }
        openPrintersWindow()
    }

    /// Resolves the live unified `RemoteControlHost` matching a Network Map device node.
    func remoteControlHost(for node: NetworkMapNode) -> RemoteControlHost? {
        if let id = node.remoteControlHostID,
           let direct = remoteControlHosts.first(where: { $0.id == id }) {
            return direct
        }
        if let net = node.appleTalkNetwork, let nd = node.appleTalkNode {
            if let byAddr = remoteControlHosts.first(where: { host in
                let hNet = host.anaEndpoint?.network ?? host.timbuktuEndpoint?.network ?? host.programLinkingEndpoint?.network
                let hNode = host.anaEndpoint?.node ?? host.timbuktuEndpoint?.node ?? host.programLinkingEndpoint?.node
                return hNet == net && hNode == nd
            }) {
                return byAddr
            }
        }
        let needle = node.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return nil }
        return remoteControlHosts.first { $0.name.lowercased() == needle }
    }

    /// Resolves a Program Linking clipboard target (AppleTalk ADSP or `eppc://` TCP) for a Network Map node.
    private func resolvedPPCClipboardTarget(
        for node: NetworkMapNode,
        host: RemoteControlHost?
    ) -> RemoteClipboardTarget? {
        if let ppcEP = host?.programLinkingEndpoint {
            if ppcEP.isEPPCTCP, let ip = ppcEP.ipAddress, !ip.isEmpty {
                return .ppcEPPC(
                    host: ip,
                    port: ppcEP.port ?? PPCConstants.defaultEPPCPort,
                    auth: ppcService.currentAuth
                )
            }
            if let existing = ppcService.hosts.first(where: { $0.id == ppcEP.id }) {
                return .ppcAppleTalk(host: existing, auth: ppcService.currentAuth)
            }
            if let net = ppcEP.network, let nd = ppcEP.node, let sock = ppcEP.socket {
                let entry = PPCHostEntry(
                    host: PPCHost(
                        name: ppcEP.name,
                        zone: ppcEP.zone.isEmpty ? "*" : ppcEP.zone,
                        address: AppleTalkAddress(network: net, node: nd, socket: sock)
                    ),
                    interface: ppcEP.interface.isEmpty ? selectedInterfaceName : ppcEP.interface
                )
                return .ppcAppleTalk(host: entry, auth: ppcService.currentAuth)
            }
        }
        if let matched = matchingPPCHost(forComputerName: node.title) {
            return .ppcAppleTalk(host: matched, auth: ppcService.currentAuth)
        }
        if node.services.contains(.ppc), let net = node.appleTalkNetwork, let nd = node.appleTalkNode {
            if let byAddr = ppcService.hosts.first(where: { $0.address.network == net && $0.address.node == nd }) {
                return .ppcAppleTalk(host: byAddr, auth: ppcService.currentAuth)
            }
            let entry = PPCHostEntry(
                host: PPCHost(
                    name: node.title,
                    zone: node.zone.isEmpty ? "*" : node.zone,
                    address: AppleTalkAddress(network: net, node: nd, socket: 251)
                ),
                interface: node.interfaceName ?? selectedInterfaceName
            )
            return .ppcAppleTalk(host: entry, auth: ppcService.currentAuth)
        }
        return nil
    }

    /// Returns which `#348` Classic Mac clipboard actions apply to a Network Map node
    /// based on its live PPC / Timbuktu / ANA capabilities (shared by context menu & Get Info).
    func networkMapClipboardCapabilities(for node: NetworkMapNode) -> NetworkMapClipboardCapabilities {
        guard node.kind.isDevice && !node.isDedicatedPrinter else {
            return NetworkMapClipboardCapabilities(canPull: false, canPush: false, canTypeKeystrokes: false)
        }
        let host = remoteControlHost(for: node)
        let hasTimbuktu = (host.flatMap { timbuktuHost(for: $0) } != nil) || node.services.contains(.timbuktu)
        let hasPPC = (resolvedPPCClipboardTarget(for: node, host: host) != nil) || node.services.contains(.ppc)
        let hasANA = (host.flatMap { anaMachine(for: $0) } != nil) || node.services.contains(.ana)
        let canPullPush = hasTimbuktu || hasPPC
        let canType = hasANA || hasTimbuktu
        return NetworkMapClipboardCapabilities(
            canPull: canPullPush,
            canPush: canPullPush,
            canTypeKeystrokes: canType
        )
    }

    /// Pulls the Classic Mac clipboard from a Network Map node into the host clipboard
    /// via Timbuktu Service 4 or Program Linking (`AppState+Clipboard.swift`).
    func pullClipboardFromNetworkMapNode(_ node: NetworkMapNode) {
        let host = remoteControlHost(for: node)
        if let tbEntry = host.flatMap({ timbuktuHost(for: $0) }) {
            pullClipboard(from: .timbuktu(entry: tbEntry)) { [weak self] status in
                self?.networkMapState.clipboardStatusText = status
            }
            return
        }
        if let ppcTarget = resolvedPPCClipboardTarget(for: node, host: host) {
            pullClipboard(from: ppcTarget) { [weak self] status in
                self?.networkMapState.clipboardStatusText = status
            }
            return
        }
        networkMapState.clipboardStatusText = "Pull requires Program Linking or Timbuktu"
    }

    /// Pushes the host clipboard to a Network Map node via Timbuktu Service 4 or
    /// Program Linking (`AppState+Clipboard.swift`).
    func pushClipboardToNetworkMapNode(_ node: NetworkMapNode) {
        let host = remoteControlHost(for: node)
        if let tbEntry = host.flatMap({ timbuktuHost(for: $0) }) {
            pushClipboard(to: .timbuktu(entry: tbEntry)) { [weak self] status in
                self?.networkMapState.clipboardStatusText = status
            }
            return
        }
        if let ppcTarget = resolvedPPCClipboardTarget(for: node, host: host) {
            pushClipboard(to: ppcTarget) { [weak self] status in
                self?.networkMapState.clipboardStatusText = status
            }
            return
        }
        networkMapState.clipboardStatusText = "Push requires Program Linking or Timbuktu"
    }

    /// Types the host text clipboard as ADB keystrokes into a Network Map node's
    /// active ANA or Timbuktu Control session (opening Control mode if needed).
    func typeClipboardToNetworkMapNode(_ node: NetworkMapNode) {
        let host = remoteControlHost(for: node)

        // Prefer an already-open ANA Control/Observe window, or open ANA Control mode
        if let machine = host.flatMap({ anaMachine(for: $0) }) {
            if let existing = anaService.remoteWindows.first(where: { $0.machineID == machine.id && $0.isOpen }) {
                if !existing.isControlMode {
                    existing.isControlMode = true
                }
                SetWindowFocus.now(existing.windowID)
                anaService.typeClipboard(to: existing)
                networkMapState.clipboardStatusText = existing.clipboardStatusText
                return
            }
            let iface = machine.endpoint.interface
            let useXPC = (!iface.isEmpty && iface != "udp") ? shouldUseHelper(forInterface: iface) : false
            anaService.openRemoteScreen(for: machine, controlMode: true, useHelper: useXPC)
            if let win = anaService.remoteWindows.first(where: { $0.machineID == machine.id && $0.isOpen }) {
                anaService.typeClipboard(to: win)
                networkMapState.clipboardStatusText = win.clipboardStatusText
            } else {
                networkMapState.clipboardStatusText = "Opening Control session to type clipboard..."
            }
            return
        }

        // Fallback to Timbuktu Pro Remote Control keystroke typing
        if let tbEntry = host.flatMap({ timbuktuHost(for: $0) }) {
            if let existing = timbuktuService.remoteWindows.first(where: { $0.hostID == tbEntry.id && $0.isOpen }) {
                if existing.isControlMode {
                    SetWindowFocus.now(existing.windowID)
                    timbuktuService.typeClipboard(to: existing)
                    networkMapState.clipboardStatusText = existing.clipboardStatusText
                    return
                }
            }
            timbuktuService.promptAndOpenRemoteScreen(for: tbEntry, controlMode: true)
            if let win = timbuktuService.remoteWindows.first(where: { $0.hostID == tbEntry.id && $0.isOpen }),
               win.isControlMode {
                timbuktuService.typeClipboard(to: win)
                networkMapState.clipboardStatusText = win.clipboardStatusText
            } else {
                networkMapState.clipboardStatusText = "Opening Timbuktu Control session..."
            }
            return
        }

        networkMapState.clipboardStatusText = "Type keystrokes requires ANA or Timbuktu"
    }

    /// Opens Remote Control (ANA Observe / Timbuktu) directly for a workstation card in the Network Map
    /// without ever switching the main window into the Chooser.
    func openRemoteControlForNetworkMapNode(_ node: NetworkMapNode) {
        let host = remoteControlHost(for: node)

        if let host {
            selectRemoteControlHost(host)
            if let machine = anaMachine(for: host) {
                let iface = machine.endpoint.interface
                let useXPC = (!iface.isEmpty && iface != "udp") ? shouldUseHelper(forInterface: iface) : false
                anaService.openRemoteScreen(for: machine, controlMode: false, useHelper: useXPC)
                return
            }
            if let tbHost = timbuktuHost(for: host) {
                timbuktuService.promptAndOpenRemoteScreen(for: tbHost, controlMode: false)
                return
            }
            if let ppcEP = host.programLinkingEndpoint {
                openProgramLinkingWindow(for: ppcEP)
                return
            }
        }

        // Direct Timbuktu fallback when a node advertises `Timbuktu Host` via NBP/TCP
        if node.services.contains(.timbuktu) {
            if let net = node.appleTalkNetwork, let nd = node.appleTalkNode {
                let ep = TimbuktuEndpoint(
                    name: node.title,
                    nbpType: "Timbuktu Host",
                    zone: node.zone.isEmpty ? "*" : node.zone,
                    address: .appleTalk(AppleTalkAddress(network: net, node: nd, socket: 141)),
                    interface: node.interfaceName ?? selectedInterfaceName
                )
                let entry = TimbuktuHostEntry(endpoint: ep)
                timbuktuService.promptAndOpenRemoteScreen(for: entry, controlMode: false)
                return
            }
            if let ip = node.tcpHost, !ip.isEmpty {
                let ep = TimbuktuEndpoint(
                    name: node.title,
                    nbpType: "Timbuktu Host",
                    zone: node.zone.isEmpty ? "*" : node.zone,
                    address: .ip(host: ip, udpPort: TimbuktuConstants.defaultUDPPort),
                    interface: ""
                )
                let entry = TimbuktuHostEntry(endpoint: ep)
                timbuktuService.promptAndOpenRemoteScreen(for: entry, controlMode: false)
                return
            }
        }

        // Never jump to the Chooser from a Network Map icon click — open Get Info instead.
        openNetworkMapInspector(for: node)
    }

    /// Opens the standalone Program Linking window directly for a Network Map node supporting PPC.
    func openProgramLinkingForNetworkMapNode(_ node: NetworkMapNode) {
        if let host = remoteControlHost(for: node), let ppcEP = host.programLinkingEndpoint {
            openProgramLinkingWindow(for: ppcEP)
            return
        }
        if let net = node.appleTalkNetwork, let nd = node.appleTalkNode {
            let ep = RemoteControlProgramLinkingEndpoint(
                id: "ppc:\(node.id)",
                name: node.title,
                zone: node.zone.isEmpty ? "*" : node.zone,
                network: net,
                node: nd,
                socket: 70,
                ipAddress: nil,
                port: nil,
                interface: node.interfaceName ?? selectedInterfaceName,
                addressString: "\(net).\(nd)"
            )
            openProgramLinkingWindow(for: ep)
            return
        }
        openProgramLinkingWindow()
    }

    /// Opens AppleTalk Tools -> Ping pre-filled with the selected Network Map node's address.
    func pingNetworkMapNode(_ node: NetworkMapNode) {
        if let addr = node.appleTalkAddress, !addr.isEmpty {
            pingService.target = addr
        } else {
            pingService.target = node.title
        }
        if let iface = node.interfaceName, !iface.isEmpty, availableInterfaces.contains(iface) {
            resolverService.selectedInterface = iface
        }
        openAppleTalkToolsWindow(tab: 4)
    }

    /// Opens AppleTalk Tools -> Packet Monitor filtered to the selected device or listening on the selected interface.
    func showNetworkMapNodeInPacketMonitor(_ node: NetworkMapNode) {
        if node.kind.isGateway {
            packetMonitor.searchText = ""
        } else if let addr = node.appleTalkAddress, !addr.isEmpty {
            packetMonitor.searchText = addr
        } else if let host = node.tcpHost, !host.isEmpty {
            packetMonitor.searchText = host
        } else {
            packetMonitor.searchText = node.title
        }
        if let iface = node.interfaceName, !iface.isEmpty, availableInterfaces.contains(iface) {
            resolverService.selectedInterface = iface
        }
        openPacketMonitorWindow()
    }

    /// Opens the matching Settings pane for a Level-2 gateway (Interface, Router, Dial-In, or P2P).
    func openSettingsForNetworkMapGateway(_ node: NetworkMapNode) {
        switch node.kind {
        case .p2pPeer:
            openP2PSettingsWindow()
        case .routerGateway:
            openRouterSettingsWindow()
        case .arapGateway, .arapClient:
            openARAPSettingsWindow()
        case .localPort:
            openAppleTalkSettingsWindow()
        default:
            openSettingsWindow()
        }
    }

    /// Rescans remote NBP zones reachable behind a connected P2P peer.
    func rescanP2PPeerZonesFromNetworkMap(_ node: NetworkMapNode) {
        refreshNetworkMapDiscovery()
        if let peerName = node.title.isEmpty ? nil : node.title {
            p2pService.statusFeedback = "Rescanning remote zones behind \(peerName)..."
        }
    }

    /// Pings a connected P2P peer (opens Ping pre-filled with a remote address when known, or Peers Activity).
    func pingP2PPeerFromNetworkMap(_ node: NetworkMapNode) {
        let snapshot = buildNetworkMapSnapshot()
        if let childWithAddr = snapshot.nodes.first(where: { $0.parentID == node.id && $0.supportsPing }) {
            pingNetworkMapNode(childWithAddr)
        } else {
            openP2PActivityWindow()
        }
    }

    /// Disconnects a live P2P peer session from the Network Map context menu or Get Info modal.
    func disconnectP2PPeerFromNetworkMap(_ node: NetworkMapNode) {
        guard let peerID = node.p2pPeerID, !peerID.isEmpty else { return }
        p2pService.disconnectPeer(peerID: peerID, displayName: node.title)
        if networkMapState.inspectorNodeID == node.id {
            closeNetworkMapInspector()
        }
        if networkMapState.selectedNodeID == node.id {
            networkMapState.selectedNodeID = nil
        }
    }

    /// Opens Settings -> Peers and launches the Create Invite Link modal so the user can
    /// invite a friend to join an active AppleTalk LAN game over P2P.
    func invitePeerFromNetworkMap() {
        openP2PSettingsWindow()
        p2pService.openCreateInviteModal()
    }

    /// Copies a structured plain-text summary of a Network Map / Get Info node to the system clipboard.
    func copyNetworkMapNodeInfo(_ node: NetworkMapNode) {
        if let liveInfo = networkMapState.remoteHostInspector.info, liveInfo.id == node.id {
            PlatformBridge.copyToClipboard(liveInfo.formattedPlainTextSummary())
            networkMapState.remoteHostInspector.markCopied()
            return
        }
        var lines: [String] = ["\(node.title) (\(node.fabric.displayName))"]
        if let addr = node.appleTalkAddress, !addr.isEmpty {
            lines.append("AppleTalk: \(addr)")
        }
        if let host = node.tcpHost, !host.isEmpty {
            let portSuffix = (node.tcpPort != nil && node.tcpPort != 548) ? ":\(node.tcpPort!)" : ""
            lines.append("TCP/IP: \(host)\(portSuffix)")
        }
        if !node.zone.isEmpty && node.zone != "*" {
            lines.append("Zone: \(node.zone)")
        }
        if let iface = node.interfaceName, !iface.isEmpty {
            lines.append("Interface: \(iface)")
        }
        if let ip = node.macIPAddress, !ip.isEmpty {
            lines.append("MacIP Lease: \(ip)")
        }
        if let ms = node.latencyMs {
            lines.append("Latency: \(ms) ms (\(node.isRelayed ? "Relayed" : "Direct"))")
        }
        if let gl = node.gameLatency {
            let risk = gl.isLockstepStallRisk ? " (Lockstep stall risk)" : ""
            lines.append("AEP Game Latency: \(gl.compactSummary)\(risk)")
        }
        if !node.gameLobbies.isEmpty {
            let names = node.gameLobbies.map(\.tooltipLine).joined(separator: "; ")
            lines.append("Game Lobbies: \(names)")
        }
        if !node.services.isEmpty {
            lines.append("Services: \(node.services.map(\.displayName).joined(separator: ", "))")
        }
        PlatformBridge.copyToClipboard(lines.joined(separator: "\n"))
        networkMapState.remoteHostInspector.markCopied()
    }

    /// Triggers the primary action when pressing `Enter` on a selected node card in the Network Map.
    func triggerPrimaryActionForNetworkMapNode(_ node: NetworkMapNode) {
        switch node.kind {
        case .hub:
            openAppleShareActivityWindow()
        case .localPort:
            openAppleTalkToolsWindow(tab: 0)
        case .p2pPeer:
            openP2PActivityWindow()
        case .routerGateway, .zoneGroup:
            if node.isCollapsible {
                let snap = buildNetworkMapSnapshot()
                networkMapState.toggleCollapsed(for: node, in: snap)
                networkMapState.requestFit()
            } else {
                openRouterActivityWindow()
            }
        case .arapGateway, .arapClient:
            openARAPActivityWindow()
        case .localDevice, .remoteDevice:
            if node.supportsAFP {
                connectNetworkMapNodeAFP(node)
            } else if node.supportsPrinting {
                printToNetworkMapNode(node)
            } else if node.supportsRemoteControl {
                openRemoteControlForNetworkMapNode(node)
            } else if node.supportsPing {
                pingNetworkMapNode(node)
            } else if node.p2pPeerID != nil {
                openP2PActivityWindow()
            } else if node.routerPortID != nil {
                openRouterActivityWindow()
            } else {
                openNetworkMapInspector(for: node)
            }
        }
    }

    /// Triggers a live refresh across AppleTalk NBP, Bonjour, SLP, and Remote Control discovery.
    func refreshNetworkMapDiscovery() {
        guard !isInteractiveMockMode else { return }
        startBonjourDiscovery()
        if appleTalkBrowsingMode == 1 {
            restartDiscovery()
        }
        if !isDiscoveringRemoteControl && !anaService.isDemoMode && !ppcService.isDemoMode {
            refreshRemoteControlHosts()
        }
    }
}
