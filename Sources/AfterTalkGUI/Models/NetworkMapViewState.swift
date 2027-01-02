// NetworkMapViewState.swift
// AfterTalkGUI
//
// Camera, selection, inspector and packet-pulse/LED state of the interactive Network Map.

import Foundation
import SwiftImGui
import CImGui
import AfterTalkClient
import AppleTalkRouter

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
    /// The nodes that the user opened or closed, by ID, kept for the next start.
    var openNodes = UserDefaults.standard.dictionary(forKey: openNodesKey) as? [String: Bool] ?? [:]
    /// The user's name for the item with all AURP tunnels.
    var tunnelGroupName = UserDefaults.standard.string(forKey: tunnelGroupNameKey)
    static let openNodesKey = "networkMapOpenNodes"
    static let tunnelGroupNameKey = "networkMapTunnelGroupName"
    @State var showRenameTunnelGroup = false
    @State var newTunnelGroupName = ""
    /// Whether the camera stands still only because a node was opened, and not because the user moved it.
    private var isHeldAfterToggle = false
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
    /// Last built map, reused while nothing it shows has changed.
    var builds = NetworkMapBuildCache()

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
    var dropANACopyTarget: ANALabMachine?

    // Camera (world coordinate at viewport center + zoom scale)
    var zoom: Float = 1.0
    var panX: Float = 0.0
    var panY: Float = 0.0
    /// Smooth-scroll target pan when keyboard-focusing an off-screen node (nil at rest -> 0% idle CPU).
    var targetPanX: Float? = nil
    var targetPanY: Float? = nil
    var hasFittedOnce: Bool = false
    var hasManualCamera: Bool = false { didSet { isHeldAfterToggle = false } }
    var lastTopologyKey: String = ""
    var lastOrientation: NetworkMapOrientation?
    var lastViewportSize: ImVec2 = ImVec2(0, 0)

    // Canvas pan drag state
    var isDraggingPan: Bool = false
    var dragStartMouse: ImVec2 = ImVec2(0, 0)
    var dragStartPan: ImVec2 = ImVec2(0, 0)
    var didDragBeyondThreshold: Bool = false

    // Interactive Platinum CDEF 24 canvas scrollbar drag state (0 = horizontal, 1 = vertical)
    var draggingScrollbarAxis: NetworkMapScrollbar.Axis? = nil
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

    /// Below this zoom, the text on the cards is hard to read.
    private static let readableZoom: Float = 0.7

    /// Call after a node was opened or closed. The map is fitted to the window again, unless it would become too small
    /// to read or the user has moved it. Then the node's card stays where it was.
    func settle(afterTogglingNodeAt old: NetworkMapRect, to new: NetworkMapRect, bounds: NetworkMapRect) {
        let fitted = Self.fittingZoom(for: bounds, in: lastViewportSize)
        if !hasManualCamera || isHeldAfterToggle, fitted >= min(zoom, Self.readableZoom) {
            hasManualCamera = false
            return
        }
        let isHeld = isHeldAfterToggle || !hasManualCamera
        hasManualCamera = true
        isHeldAfterToggle = isHeld
        cancelSmoothPan()
        panX += Float(new.minX - old.minX)
        panY += Float(new.minY - old.minY)
    }

    /// Requests a clean auto-fit on the next render frame.
    func requestFit() {
        cancelSmoothPan()
        hasFittedOnce = false
        hasManualCamera = false
    }

    private static let fitPadTop: Float = 20
    /// Leaves comfortable breathing room above the bottom legend & zoom controls.
    private static let fitPadBottom: Float = 44

    private static func fittingZoom(for bounds: NetworkMapRect, in viewport: ImVec2) -> Float {
        let usableW = max(80, viewport.x - 52)
        let usableH = max(80, viewport.y - fitPadTop - fitPadBottom)
        let scaleX = usableW / Float(max(1.0, bounds.width))
        let scaleY = usableH / Float(max(1.0, bounds.height))
        return min(1.08, max(0.36, min(scaleX, scaleY)))
    }

    /// Computes and applies an exact auto-fit camera framing `bounds` cleanly inside `viewport`.
    func fit(bounds: NetworkMapRect, in viewport: ImVec2) {
        guard viewport.x > 40, viewport.y > 40 else { return }
        cancelSmoothPan()
        let targetZoom = Self.fittingZoom(for: bounds, in: viewport)

        zoom = targetZoom
        panX = Float(bounds.midX)
        let verticalBias = (Self.fitPadBottom - Self.fitPadTop) * 0.5 / targetZoom
        panY = Float(bounds.midY) + verticalBias
        hasFittedOnce = true
        lastViewportSize = viewport
    }

    /// Blinks a node's pixel-crisp 5x5 square transceiver LED (green TX or amber RX).
    func blinkLED(nodeID: String, mode: NetworkMapLEDMode) {
        nodeLEDs[nodeID] = (mode: mode, remaining: Self.ledBlinkSeconds)
    }

    /// Spawns a traveling 5x5pt square packet pulse from Hub -> target node (and optional return reply).
    func firePulse(toNodeID nodeID: String, layout: NetworkMapLayout, roundTrip: Bool = true) {
        guard let rawPath = layout.wirePath(fromHubTo: nodeID), rawPath.count >= 2 else { return }
        let targetNode = layout.nodes.first(where: { $0.id == nodeID })?.node
        let fabric = targetNode?.fabric ?? .etherTalk
        spawnPulse(path: rawPath, fabric: fabric, fromID: NetworkMapSnapshot.hubNodeID, toID: nodeID, reverse: false)
        if roundTrip {
            pendingReturnPulses.append((delay: 0.34, nodeID: nodeID, fabric: fabric, path: rawPath))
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

        advanceReturnPulses(by: dt)
        advancePulses(by: dt)
        fadeLEDs(by: dt)
        let childTraffic = pulseDeviceTraffic(snapshot: snapshot, layout: layout)
        pulseGatewayTraffic(snapshot: snapshot, layout: layout, childTraffic: childTraffic)
        pulsePeerFlows(snapshot: snapshot, layout: layout)
    }

    private func advanceReturnPulses(by dt: Double) {
        // Advance queued return-trip pulses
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
    }

    private func advancePulses(by dt: Double) {
        // Advance active traveling pulses and blink RX LED on arrival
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
    }

    private func fadeLEDs(by dt: Double) {
        // Decay active 5x5 transceiver LEDs cleanly back to idle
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
    }

    /// Packets counted since the last frame.
    private struct PacketCounts {
        var rx: UInt64 = 0
        var tx: UInt64 = 0
        var total: UInt64 = 0
    }

    /// Nil if the node has no new packets, or is counted for the first time.
    private func newTraffic(of node: NetworkMapNode) -> PacketCounts? {
        let total = node.packetCounter
        let rx = node.rxPacketCounter
        let tx = node.txPacketCounter
        let previousTotal = lastNodeCounters[node.id]
        let previous = lastNodeDirectionalCounters[node.id]
        lastNodeCounters[node.id] = total
        lastNodeDirectionalCounters[node.id] = (rx: rx, tx: tx)

        guard let previousTotal, total > previousTotal else { return nil }
        var new = PacketCounts(total: total - previousTotal)
        if let previous {
            new.rx = rx > previous.rx ? rx - previous.rx : 0
            new.tx = tx > previous.tx ? tx - previous.tx : 0
        }
        return new
    }

    /// Returns the new packets of the devices below each gateway.
    private func pulseDeviceTraffic(
        snapshot: NetworkMapSnapshot, layout: NetworkMapLayout
    ) -> [String: PacketCounts] {
        // Spawn new pulses ONLY when real `packetCounter` / directional RX/TX counters increment.
        // Process Level-3 device nodes first so we know which parent gateways already had child
        // pulses traversing their trunk this frame (avoiding stacked duplicate trunk pulses while
        // still blinking the gateway's transceiver LED cleanly).
        var childTrafficByParent: [String: PacketCounts] = [:]

        for node in snapshot.nodes where node.kind.isDevice {
            if let new = newTraffic(of: node) {
                let shownID = snapshot.shownNodeID(for: node.id)
                let gatewayIDs = snapshot.ancestors(of: shownID)
                for parentID in snapshot.ancestors(of: node.id) {
                    var acc = childTrafficByParent[parentID] ?? PacketCounts()
                    acc.rx &+= new.rx
                    acc.tx &+= new.tx
                    acc.total &+= new.total
                    childTrafficByParent[parentID] = acc
                }

                if let path = layout.wirePath(fromHubTo: shownID), path.count >= 2 {
                    if new.tx > 0 || new.rx > 0 {
                        if new.tx > 0 {
                            spawnPulse(
                                path: path,
                                fabric: node.fabric,
                                fromID: NetworkMapSnapshot.hubNodeID,
                                toID: shownID,
                                reverse: false
                            )
                            for parentID in gatewayIDs {
                                blinkLED(nodeID: parentID, mode: .tx)
                            }
                        }
                        if new.rx > 0 {
                            spawnPulse(
                                path: path,
                                fabric: node.fabric,
                                fromID: shownID,
                                toID: NetworkMapSnapshot.hubNodeID,
                                reverse: true
                            )
                            for parentID in gatewayIDs {
                                blinkLED(nodeID: parentID, mode: .rx)
                            }
                        }
                    } else {
                        let reverse = (new.total & 1) == 1
                        spawnPulse(
                            path: path,
                            fabric: node.fabric,
                            fromID: reverse ? shownID : NetworkMapSnapshot.hubNodeID,
                            toID: reverse ? NetworkMapSnapshot.hubNodeID : shownID,
                            reverse: reverse
                        )
                        for parentID in gatewayIDs {
                            blinkLED(nodeID: parentID, mode: reverse ? .rx : .tx)
                        }
                    }
                } else {
                    blinkLED(nodeID: shownID, mode: new.rx > 0 ? .rx : .tx)
                }
            }
        }
        return childTrafficByParent
    }

    private func pulseGatewayTraffic(
        snapshot: NetworkMapSnapshot, layout: NetworkMapLayout, childTraffic: [String: PacketCounts]
    ) {
        // Process Level-2 gateway nodes for broadcast, router, or P2P traffic not already pulsed by a child device
        for node in snapshot.nodes where node.kind.isGateway {
            if let new = newTraffic(of: node) {
                let child = childTraffic[node.id] ?? PacketCounts()
                let shownID = snapshot.shownNodeID(for: node.id)

                let unaccountedRx = new.rx > child.rx ? (new.rx - child.rx) : 0
                let unaccountedTx = new.tx > child.tx ? (new.tx - child.tx) : 0
                let unaccountedTotal = new.total > child.total ? (new.total - child.total) : 0

                if unaccountedTx > 0 || unaccountedRx > 0 || (new.rx == 0 && new.tx == 0 && unaccountedTotal > 0) {
                    if let path = layout.wirePath(fromHubTo: shownID), path.count >= 2 {
                        if unaccountedTx > 0 || unaccountedRx > 0 {
                            if unaccountedTx > 0 {
                                spawnPulse(
                                    path: path,
                                    fabric: node.fabric,
                                    fromID: NetworkMapSnapshot.hubNodeID,
                                    toID: shownID,
                                    reverse: false
                                )
                            }
                            if unaccountedRx > 0 {
                                spawnPulse(
                                    path: path,
                                    fabric: node.fabric,
                                    fromID: shownID,
                                    toID: NetworkMapSnapshot.hubNodeID,
                                    reverse: true
                                )
                            }
                        } else {
                            let reverse = (unaccountedTotal & 1) == 1
                            spawnPulse(
                                path: path,
                                fabric: node.fabric,
                                fromID: reverse ? shownID : NetworkMapSnapshot.hubNodeID,
                                toID: reverse ? NetworkMapSnapshot.hubNodeID : shownID,
                                reverse: reverse
                            )
                        }
                    } else {
                        blinkLED(nodeID: shownID, mode: unaccountedRx > 0 ? .rx : .tx)
                    }
                }
            }
        }
    }

    private func pulsePeerFlows(snapshot: NetworkMapSnapshot, layout: NetworkMapLayout) {
        // Spawn direct `Node A -> Node B` pulses for observed third-party bus & cross-fabric
        // routed flows (`wasm0` L2 switch, shared `LToUDP` bus, `AppleTalkRouter` forwarding).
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
                    let sourceID = snapshot.shownNodeID(for: flow.sourceNodeID)
                    let destinationID = snapshot.shownNodeID(for: flow.destinationNodeID)
                    if let path = layout.wirePath(fromNodeID: sourceID, toNodeID: destinationID), path.count >= 2 {
                        spawnPulse(
                            path: path,
                            fabric: flow.fabric,
                            fromID: sourceID,
                            toID: destinationID,
                            reverse: false
                        )
                        // When a routed flow crosses two distinct Level-2 gateways (transiting
                        // AfterTalk's Hub trunk), blink the traversed gateways & Hub; keep Hub
                        // and gateway LEDs completely idle on same-fabric bus flows!
                        let sourceGateways = snapshot.ancestors(of: sourceID)
                        let destinationGateways = snapshot.ancestors(of: destinationID)
                        if (sourceGateways.last ?? sourceID) != (destinationGateways.last ?? destinationID) {
                            sourceGateways.forEach { blinkLED(nodeID: $0, mode: .rx) }
                            blinkLED(nodeID: NetworkMapSnapshot.hubNodeID, mode: .tx)
                            destinationGateways.forEach { blinkLED(nodeID: $0, mode: .tx) }
                        }
                    } else {
                        blinkLED(nodeID: sourceID, mode: .tx)
                        blinkLED(nodeID: destinationID, mode: .rx)
                    }
                }

                lastFlowCounters[key] = count
            }
        }
    }
}
