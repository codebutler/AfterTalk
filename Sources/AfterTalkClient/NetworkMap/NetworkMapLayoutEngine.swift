// NetworkMapLayoutEngine.swift
// AfterTalkClient
//
// 3-level orthogonal tree layout engine for the interactive Network Map.
//
// Invariants enforced by `NetworkMapLayoutEngine`:
// 1. Every polyline segment in every edge is strictly horizontal or vertical
//    (`abs(p1.x - p2.x) < 0.001 || abs(p1.y - p2.y) < 0.001`) — ZERO diagonals.
// 2. No two node bounding boxes ever overlap for any topology size (0 to 40+ nodes).
// 3. Active-only topology: disconnected/offline P2P peers and inactive/empty ports
//    are strictly hidden.
// 4. Center snap-align removes micro-jogs when a Level-2 gateway sits near the hub axis
//    (±28pt in Top-Down, ±24pt in Left-to-Right).
// 5. Fabric spines (Level 2 -> Level 3) are always solid and colored by fabric with crisp
//    5x5 pixel square tap dots at every device tap point; Level 1 -> Level 2 trunk stubs
//    use solid (local LAN/routers), dashed (Direct P2P, remote/AURP routers, ARAP Dial-In),
//    or dotted (Relayed TURN P2P) strokes.

import Foundation

/// Deterministic 3-Level Orthogonal Tree layout engine supporting both `Top-Down` and `Left-to-Right`.
/// Matches the approved `network_map_playground.html` specification pixel-for-pixel.
public enum NetworkMapLayoutEngine {
    // Card dimensions (logical points — zero subtext on cards!)
    public static let hubSize = (width: 192.0, height: 50.0)
    public static let gatewaySize = (width: 184.0, height: 46.0)
    public static let deviceSize = (width: 166.0, height: 48.0)

    // Orthogonal tree spacing
    public static let rowGap = 14.0
    public static let colGap = 16.0
    public static let topDownSubtreeGap = 28.0
    public static let leftRightSubtreeGap = 26.0
    public static let topDownSnapThreshold = 28.0
    public static let leftRightSnapThreshold = 24.0
    public static let spineOffsetX = 10.0
    public static let spineDeviceIndentX = 24.0

    /// Computes exact non-overlapping card placements, strictly orthogonal segmented edges,
    /// 5x5 device tap dots, and hub-to-node orthogonal pulse paths.
    public static func layout(
        snapshot: NetworkMapSnapshot,
        orientation: NetworkMapOrientation = .topDown
    ) -> NetworkMapLayout {
        switch orientation {
        case .topDown:
            return layoutTopDown(snapshot: snapshot)
        case .leftToRight:
            return layoutLeftToRight(snapshot: snapshot)
        }
    }

    // MARK: - Top-Down 3-Level Tree

    private enum TopDownBranchMode {
        case empty
        case single
        case hrow
        case spine
    }

    private static func layoutTopDown(snapshot: NetworkMapSnapshot) -> NetworkMapLayout {
        var placed: [NetworkMapNodeLayout] = []
        var routedEdges: [NetworkMapEdgeLayout] = []
        var tapDots: [NetworkMapTapDot] = []
        var pulsePaths: [String: [NetworkMapPoint]] = [:]

        // Level 1: Hub centered horizontally at x = 0, top at y = 0
        let hubRect = NetworkMapRect(
            x: (-hubSize.width * 0.5).rounded(),
            y: 0,
            width: hubSize.width,
            height: hubSize.height
        )
        placed.append(NetworkMapNodeLayout(node: snapshot.hub, rect: hubRect))

        let gateways = orderedGateways(in: snapshot)
        if gateways.isEmpty {
            return makeLayout(
                orientation: .topDown,
                nodes: placed,
                edges: routedEdges,
                tapDots: tapDots,
                pulsePaths: pulsePaths
            )
        }

        let childrenByParent = devicesByParent(in: snapshot)
        let edgeByToID = Dictionary(snapshot.edges.map { ($0.toNodeID, $0) }, uniquingKeysWith: { first, _ in first })
        let singleBranch = gateways.count == 1

        struct Subtree {
            let gateway: NetworkMapNode
            let devices: [NetworkMapNode]
            let mode: TopDownBranchMode
            let width: Double
        }

        let subtrees: [Subtree] = gateways.map { gw in
            let devs = childrenByParent[gw.id] ?? []
            let n = devs.count
            let mode: TopDownBranchMode
            let width: Double
            if n == 0 {
                mode = .empty
                width = gatewaySize.width
            } else if singleBranch && n == 1 {
                mode = .single
                width = max(gatewaySize.width, deviceSize.width)
            } else if singleBranch && n <= 5 {
                // Single active fabric with 2-5 devices: centered horizontal bus row
                mode = .hrow
                width = max(gatewaySize.width, Double(n) * deviceSize.width + Double(n - 1) * colGap)
            } else {
                // Multi-fabric (or 6+ devices on one fabric): uniform 1-column left-rail tree for ALL n >= 1
                mode = .spine
                width = max(gatewaySize.width, spineDeviceIndentX + deviceSize.width)
            }
            return Subtree(gateway: gw, devices: devs, mode: mode, width: width)
        }

        let totalW = subtrees.reduce(0.0) { $0 + $1.width } + Double(subtrees.count - 1) * topDownSubtreeGap
        let gwY = (hubSize.height + 50.0).rounded()
        let topBusY = (hubSize.height + 25.0).rounded()
        let devStartY = (gwY + gatewaySize.height + 30.0).rounded()

        // Precompute Level-2 gateway top connection centers for center snap-align (±28pt)
        var gwTopCenters: [Double] = []
        do {
            var cxCur = (-totalW * 0.5).rounded()
            for st in subtrees {
                let gwTopX = (st.mode == .spine ? (cxCur + gatewaySize.width * 0.5) : (cxCur + st.width * 0.5)).rounded()
                gwTopCenters.append(gwTopX)
                cxCur += st.width + topDownSubtreeGap
            }
        }
        let snapped = gwTopCenters.first { abs($0) <= topDownSnapThreshold }
        let hubDropX = (snapped ?? 0.0).rounded()

        // Align Level-1 hub card center to `hubDropX` so the trunk exits dead-center AND straight!
        placed[0] = NetworkMapNodeLayout(
            node: snapshot.hub,
            rect: NetworkMapRect(
                x: (hubDropX - hubSize.width * 0.5).rounded(),
                y: 0,
                width: hubSize.width,
                height: hubSize.height
            )
        )

        // Horizontal distribution bar across all gateways (solid neutral; 5x5 schematic dot at
        // interior T/cross splits strictly between outer elbows, keeping outer 90° bends clean)
        let minTrunkX = min(hubDropX, gwTopCenters.min() ?? hubDropX)
        let maxTrunkX = max(hubDropX, gwTopCenters.max() ?? hubDropX)
        let isSingleDirectTrunk = (subtrees.count == 1 && abs(maxTrunkX - minTrunkX) <= 0.5)

        if !isSingleDirectTrunk {
            // Top trunk drop from hub bottom to distribution bar (solid neutral)
            let trunkBaseEdge = NetworkMapEdge(
                id: "trunk:td:hub-drop",
                fromNodeID: snapshot.hub.id,
                toNodeID: snapshot.hub.id,
                fabric: .etherTalk,
                isTrunk: true,
                style: .solid
            )
            routedEdges.append(NetworkMapEdgeLayout(
                id: trunkBaseEdge.id,
                edge: trunkBaseEdge,
                points: [
                    NetworkMapPoint(x: hubDropX, y: hubSize.height),
                    NetworkMapPoint(x: hubDropX, y: topBusY),
                ]
            ))
        }

        if abs(maxTrunkX - minTrunkX) > 0.5 {
            let barEdge = NetworkMapEdge(
                id: "trunk:td:dist-bar",
                fromNodeID: snapshot.hub.id,
                toNodeID: snapshot.hub.id,
                fabric: .etherTalk,
                isTrunk: true,
                style: .solid
            )
            routedEdges.append(NetworkMapEdgeLayout(
                id: barEdge.id,
                edge: barEdge,
                points: [
                    NetworkMapPoint(x: minTrunkX, y: topBusY),
                    NetworkMapPoint(x: maxTrunkX, y: topBusY),
                ]
            ))

            var interiorSplitXs: [Double] = []
            for candidateX in [hubDropX] + gwTopCenters {
                if candidateX > minTrunkX + 0.5 && candidateX < maxTrunkX - 0.5,
                   !interiorSplitXs.contains(where: { abs($0 - candidateX) <= 0.5 }) {
                    interiorSplitXs.append(candidateX)
                }
            }
            for splitX in interiorSplitXs {
                tapDots.append(NetworkMapTapDot(x: splitX, y: topBusY, fabric: .etherTalk, isTrunk: true))
            }
        }

        var cursorX = (-totalW * 0.5).rounded()
        for (si, st) in subtrees.enumerated() {
            let cx = (cursorX + st.width * 0.5).rounded()
            let gwTopX = gwTopCenters[si]
            // Align gateway flush-left for `.spine` so vertical fabric rail drops 100% straight down!
            let gwX = (st.mode == .spine ? cursorX : (cx - gatewaySize.width * 0.5)).rounded()
            let gwRect = NetworkMapRect(x: gwX, y: gwY, width: gatewaySize.width, height: gatewaySize.height)
            placed.append(NetworkMapNodeLayout(node: st.gateway, rect: gwRect))

            // Trunk stub entering Level-2 gateway:
            // - Solid for local LAN interfaces (EtherTalk, LocalTalk, TCP/IP) and local non-tunneled routers
            // - Dashed for remote/internet/tunnel/dial-in links (Direct P2P, AURP Router, ARAP Dial-In)
            // - Dotted for indirect Relayed P2P peers (`isRelayed == true`)
            let existingGwEdge = edgeByToID[st.gateway.id]
            let gwStubStyle = trunkStubStyle(for: st.gateway, logicalEdge: existingGwEdge)
            let gwLogicalEdge = existingGwEdge ?? NetworkMapEdge(
                id: "edge:\(snapshot.hub.id)->\(st.gateway.id)",
                fromNodeID: snapshot.hub.id,
                toNodeID: st.gateway.id,
                fabric: st.gateway.fabric,
                isTrunk: true,
                style: gwStubStyle,
                packetCounter: st.gateway.packetCounter
            )
            let gwStubEdge = NetworkMapEdge(
                id: gwLogicalEdge.id,
                fromNodeID: gwLogicalEdge.fromNodeID,
                toNodeID: gwLogicalEdge.toNodeID,
                fabric: st.gateway.fabric,
                isTrunk: true,
                style: gwStubStyle,
                packetCounter: gwLogicalEdge.packetCounter
            )
            let stubStartY = isSingleDirectTrunk ? hubSize.height : topBusY
            routedEdges.append(NetworkMapEdgeLayout(
                id: gwStubEdge.id,
                edge: gwStubEdge,
                points: [
                    NetworkMapPoint(x: gwTopX, y: stubStartY),
                    NetworkMapPoint(x: gwTopX, y: gwY),
                ],
                tapStart: !isSingleDirectTrunk
            ))

            // Base hub -> gateway orthogonal pulse path
            let gwPath = simplifyOrthogonal([
                NetworkMapPoint(x: hubDropX, y: hubSize.height),
                NetworkMapPoint(x: hubDropX, y: topBusY),
                NetworkMapPoint(x: gwTopX, y: topBusY),
                NetworkMapPoint(x: gwTopX, y: gwY),
            ])
            pulsePaths[st.gateway.id] = gwPath

            // Level 2 -> Level 3 colored fabric spine & taps are always solid (devices sit on the gateway/peer's LAN).
            let fabricStyle: NetworkMapEdgeStyle = .solid

            switch st.mode {
            case .empty:
                break

            case .single:
                let dev = st.devices[0]
                let dx = (cx - deviceSize.width * 0.5).rounded()
                let dy = devStartY
                let devRect = NetworkMapRect(x: dx, y: dy, width: deviceSize.width, height: deviceSize.height)
                placed.append(NetworkMapNodeLayout(node: dev, rect: devRect))

                let devEdge = fabricEdge(
                    id: edgeByToID[dev.id]?.id ?? "edge:\(st.gateway.id)->\(dev.id)",
                    from: st.gateway.id,
                    to: dev.id,
                    fabric: st.gateway.fabric,
                    style: fabricStyle,
                    packets: dev.packetCounter &+ st.gateway.packetCounter
                )
                routedEdges.append(NetworkMapEdgeLayout(
                    id: devEdge.id,
                    edge: devEdge,
                    points: [
                        NetworkMapPoint(x: cx, y: gwY + gatewaySize.height),
                        NetworkMapPoint(x: cx, y: dy),
                    ]
                ))
                pulsePaths[dev.id] = simplifyOrthogonal(gwPath + [
                    NetworkMapPoint(x: cx, y: gwY + gatewaySize.height),
                    NetworkMapPoint(x: cx, y: dy),
                ])

            case .hrow:
                let subBusY = (gwY + gatewaySize.height + 15.0).rounded()
                let rowW = Double(st.devices.count) * deviceSize.width + Double(st.devices.count - 1) * colGap
                let startX = (cx - rowW * 0.5).rounded()
                let devY = devStartY

                // Stem from gateway bottom center to horizontal device bus
                let stemEdge = fabricEdge(
                    id: "stem:\(st.gateway.id)",
                    from: st.gateway.id,
                    to: st.gateway.id,
                    fabric: st.gateway.fabric,
                    style: fabricStyle,
                    packets: st.gateway.packetCounter
                )
                routedEdges.append(NetworkMapEdgeLayout(
                    id: stemEdge.id,
                    edge: stemEdge,
                    points: [
                        NetworkMapPoint(x: cx, y: gwY + gatewaySize.height),
                        NetworkMapPoint(x: cx, y: subBusY),
                    ]
                ))

                var devCenterXs: [Double] = []
                for (idx, dev) in st.devices.enumerated() {
                    let dx = (startX + Double(idx) * (deviceSize.width + colGap)).rounded()
                    let dcx = (dx + deviceSize.width * 0.5).rounded()
                    devCenterXs.append(dcx)
                    let devRect = NetworkMapRect(x: dx, y: devY, width: deviceSize.width, height: deviceSize.height)
                    placed.append(NetworkMapNodeLayout(node: dev, rect: devRect))

                    let tapEdge = fabricEdge(
                        id: edgeByToID[dev.id]?.id ?? "edge:\(st.gateway.id)->\(dev.id)",
                        from: st.gateway.id,
                        to: dev.id,
                        fabric: st.gateway.fabric,
                        style: fabricStyle,
                        packets: dev.packetCounter &+ st.gateway.packetCounter
                    )
                    routedEdges.append(NetworkMapEdgeLayout(
                        id: tapEdge.id,
                        edge: tapEdge,
                        points: [
                            NetworkMapPoint(x: dcx, y: subBusY),
                            NetworkMapPoint(x: dcx, y: devY),
                        ],
                        tapStart: true
                    ))
                    // Crisp 5x5 tap dot at EVERY device tap point (first, middle, AND last!)
                    tapDots.append(NetworkMapTapDot(x: dcx, y: subBusY, fabric: st.gateway.fabric))

                    pulsePaths[dev.id] = simplifyOrthogonal(gwPath + [
                        NetworkMapPoint(x: cx, y: gwY + gatewaySize.height),
                        NetworkMapPoint(x: cx, y: subBusY),
                        NetworkMapPoint(x: dcx, y: subBusY),
                        NetworkMapPoint(x: dcx, y: devY),
                    ])
                }

                // Segment the horizontal bus spine between sorted unique X points for symmetric dashes
                let uniqueXs = Array(Set([cx] + devCenterXs)).sorted()
                for k in 0..<max(0, uniqueXs.count - 1) {
                    let segEdge = fabricEdge(
                        id: "bus:\(st.gateway.id):\(k)",
                        from: st.gateway.id,
                        to: st.gateway.id,
                        fabric: st.gateway.fabric,
                        style: fabricStyle,
                        packets: st.gateway.packetCounter
                    )
                    routedEdges.append(NetworkMapEdgeLayout(
                        id: segEdge.id,
                        edge: segEdge,
                        points: [
                            NetworkMapPoint(x: uniqueXs[k], y: subBusY),
                            NetworkMapPoint(x: uniqueXs[k + 1], y: subBusY),
                        ]
                    ))
                }

            case .spine:
                // Straight vertical fabric rail dropping 100% straight down from gwX + 10 (ZERO bend!)
                let spineX = (gwX + spineOffsetX).rounded()
                let devX = (cursorX + spineDeviceIndentX).rounded()
                var lastY = (gwY + gatewaySize.height).rounded()

                for (idx, dev) in st.devices.enumerated() {
                    let dy = (devStartY + Double(idx) * (deviceSize.height + rowGap)).rounded()
                    let midY = (dy + deviceSize.height * 0.5).rounded()
                    let devRect = NetworkMapRect(x: devX, y: dy, width: deviceSize.width, height: deviceSize.height)
                    placed.append(NetworkMapNodeLayout(node: dev, rect: devRect))

                    // Vertical rail segment (segmented per row so dashes anchor symmetrically!)
                    let railSeg = fabricEdge(
                        id: "rail:\(st.gateway.id):\(idx)",
                        from: st.gateway.id,
                        to: dev.id,
                        fabric: st.gateway.fabric,
                        style: fabricStyle,
                        packets: dev.packetCounter &+ st.gateway.packetCounter
                    )
                    routedEdges.append(NetworkMapEdgeLayout(
                        id: railSeg.id,
                        edge: railSeg,
                        points: [
                            NetworkMapPoint(x: spineX, y: lastY),
                            NetworkMapPoint(x: spineX, y: midY),
                        ]
                    ))

                    // Horizontal tap into device card
                    let tapSeg = fabricEdge(
                        id: edgeByToID[dev.id]?.id ?? "edge:\(st.gateway.id)->\(dev.id)",
                        from: st.gateway.id,
                        to: dev.id,
                        fabric: st.gateway.fabric,
                        style: fabricStyle,
                        packets: dev.packetCounter &+ st.gateway.packetCounter
                    )
                    routedEdges.append(NetworkMapEdgeLayout(
                        id: tapSeg.id,
                        edge: tapSeg,
                        points: [
                            NetworkMapPoint(x: spineX, y: midY),
                            NetworkMapPoint(x: devX, y: midY),
                        ],
                        tapStart: true
                    ))

                    // Crisp 5x5 tap dot at EVERY device tap point (first, middle, AND last!)
                    tapDots.append(NetworkMapTapDot(x: spineX, y: midY, fabric: st.gateway.fabric))

                    pulsePaths[dev.id] = simplifyOrthogonal(gwPath + [
                        NetworkMapPoint(x: gwTopX, y: gwY + gatewaySize.height * 0.5),
                        NetworkMapPoint(x: spineX, y: gwY + gatewaySize.height * 0.5),
                        NetworkMapPoint(x: spineX, y: gwY + gatewaySize.height),
                        NetworkMapPoint(x: spineX, y: midY),
                        NetworkMapPoint(x: devX, y: midY),
                    ])
                    lastY = midY
                }
            }

            cursorX += st.width + topDownSubtreeGap
        }

        return makeLayout(
            orientation: .topDown,
            nodes: placed,
            edges: routedEdges,
            tapDots: tapDots,
            pulsePaths: pulsePaths
        )
    }

    // MARK: - Left-to-Right 3-Level Tree

    private enum LeftRightBranchMode {
        case empty
        case single
        case vcol
    }

    private static func layoutLeftToRight(snapshot: NetworkMapSnapshot) -> NetworkMapLayout {
        var placed: [NetworkMapNodeLayout] = []
        var routedEdges: [NetworkMapEdgeLayout] = []
        var tapDots: [NetworkMapTapDot] = []
        var pulsePaths: [String: [NetworkMapPoint]] = [:]

        // Level 1: Hub at x = 0, centered vertically at y = 0
        let hubRect = NetworkMapRect(
            x: 0,
            y: (-hubSize.height * 0.5).rounded(),
            width: hubSize.width,
            height: hubSize.height
        )
        placed.append(NetworkMapNodeLayout(node: snapshot.hub, rect: hubRect))

        let gateways = orderedGateways(in: snapshot)
        if gateways.isEmpty {
            return makeLayout(
                orientation: .leftToRight,
                nodes: placed,
                edges: routedEdges,
                tapDots: tapDots,
                pulsePaths: pulsePaths
            )
        }

        let childrenByParent = devicesByParent(in: snapshot)
        let edgeByToID = Dictionary(snapshot.edges.map { ($0.toNodeID, $0) }, uniquingKeysWith: { first, _ in first })

        struct Subtree {
            let gateway: NetworkMapNode
            let devices: [NetworkMapNode]
            let mode: LeftRightBranchMode
            let height: Double
        }

        let subtrees: [Subtree] = gateways.map { gw in
            let devs = childrenByParent[gw.id] ?? []
            let n = devs.count
            let mode: LeftRightBranchMode
            let height: Double
            if n == 0 {
                mode = .empty
                height = gatewaySize.height
            } else if n == 1 {
                mode = .single
                height = max(gatewaySize.height, deviceSize.height)
            } else {
                // Uniform straight vertical splitter bar (ZERO detour bends, ZERO card-to-card chaining!)
                mode = .vcol
                height = max(gatewaySize.height, Double(n) * deviceSize.height + Double(n - 1) * rowGap)
            }
            return Subtree(gateway: gw, devices: devs, mode: mode, height: height)
        }

        let totalH = subtrees.reduce(0.0) { $0 + $1.height } + Double(subtrees.count - 1) * leftRightSubtreeGap
        let gwX = (hubSize.width + 64.0).rounded()
        let trunkX = (hubSize.width + 32.0).rounded()
        let devStartX = (gwX + gatewaySize.width + 34.0).rounded()

        // Precompute Level-2 gateway vertical centers & vertical center snap-align (±24pt)
        var gwCenters: [Double] = []
        do {
            var yCur = (-totalH * 0.5).rounded()
            for st in subtrees {
                gwCenters.append((yCur + st.height * 0.5).rounded())
                yCur += st.height + leftRightSubtreeGap
            }
        }
        let snapped = gwCenters.first { abs($0) <= leftRightSnapThreshold }
        let hubDropY = (snapped ?? 0.0).rounded()

        // Align Level-1 hub card center to `hubDropY` so the trunk exits dead-center AND straight!
        placed[0] = NetworkMapNodeLayout(
            node: snapshot.hub,
            rect: NetworkMapRect(
                x: 0,
                y: (hubDropY - hubSize.height * 0.5).rounded(),
                width: hubSize.width,
                height: hubSize.height
            )
        )

        // Vertical trunk distribution bar (solid neutral; 5x5 schematic dot at interior T/cross
        // splits strictly between outer elbows, keeping outer 90° bends clean)
        let minTrunkY = min(hubDropY, gwCenters.min() ?? hubDropY)
        let maxTrunkY = max(hubDropY, gwCenters.max() ?? hubDropY)
        let isSingleDirectTrunk = (subtrees.count == 1 && abs(maxTrunkY - minTrunkY) <= 0.5)

        if !isSingleDirectTrunk {
            // Horizontal trunk exit from Hub right edge to vertical distribution bar
            let hubExitEdge = NetworkMapEdge(
                id: "trunk:lr:hub-exit",
                fromNodeID: snapshot.hub.id,
                toNodeID: snapshot.hub.id,
                fabric: .etherTalk,
                isTrunk: true,
                style: .solid
            )
            routedEdges.append(NetworkMapEdgeLayout(
                id: hubExitEdge.id,
                edge: hubExitEdge,
                points: [
                    NetworkMapPoint(x: hubSize.width, y: hubDropY),
                    NetworkMapPoint(x: trunkX, y: hubDropY),
                ]
            ))
        }

        if abs(maxTrunkY - minTrunkY) > 0.5 {
            let barEdge = NetworkMapEdge(
                id: "trunk:lr:dist-bar",
                fromNodeID: snapshot.hub.id,
                toNodeID: snapshot.hub.id,
                fabric: .etherTalk,
                isTrunk: true,
                style: .solid
            )
            routedEdges.append(NetworkMapEdgeLayout(
                id: barEdge.id,
                edge: barEdge,
                points: [
                    NetworkMapPoint(x: trunkX, y: minTrunkY),
                    NetworkMapPoint(x: trunkX, y: maxTrunkY),
                ]
            ))

            var interiorSplitYs: [Double] = []
            for candidateY in [hubDropY] + gwCenters {
                if candidateY > minTrunkY + 0.5 && candidateY < maxTrunkY - 0.5,
                   !interiorSplitYs.contains(where: { abs($0 - candidateY) <= 0.5 }) {
                    interiorSplitYs.append(candidateY)
                }
            }
            for splitY in interiorSplitYs {
                tapDots.append(NetworkMapTapDot(x: trunkX, y: splitY, fabric: .etherTalk, isTrunk: true))
            }
        }

        for (si, st) in subtrees.enumerated() {
            let cy = gwCenters[si]
            let gwRect = NetworkMapRect(
                x: gwX,
                y: (cy - gatewaySize.height * 0.5).rounded(),
                width: gatewaySize.width,
                height: gatewaySize.height
            )
            placed.append(NetworkMapNodeLayout(node: st.gateway, rect: gwRect))

            // Trunk stub entering Level-2 gateway:
            // - Solid for local LAN interfaces (EtherTalk, LocalTalk, TCP/IP) and local non-tunneled routers
            // - Dashed for remote/internet/tunnel/dial-in links (Direct P2P, AURP Router, ARAP Dial-In)
            // - Dotted for indirect Relayed P2P peers (`isRelayed == true`)
            let existingGwEdge = edgeByToID[st.gateway.id]
            let gwStubStyle = trunkStubStyle(for: st.gateway, logicalEdge: existingGwEdge)
            let gwLogicalEdge = existingGwEdge ?? NetworkMapEdge(
                id: "edge:\(snapshot.hub.id)->\(st.gateway.id)",
                fromNodeID: snapshot.hub.id,
                toNodeID: st.gateway.id,
                fabric: st.gateway.fabric,
                isTrunk: true,
                style: gwStubStyle,
                packetCounter: st.gateway.packetCounter
            )
            let gwStubEdge = NetworkMapEdge(
                id: gwLogicalEdge.id,
                fromNodeID: gwLogicalEdge.fromNodeID,
                toNodeID: gwLogicalEdge.toNodeID,
                fabric: st.gateway.fabric,
                isTrunk: true,
                style: gwStubStyle,
                packetCounter: gwLogicalEdge.packetCounter
            )
            let stubStartX = isSingleDirectTrunk ? hubSize.width : trunkX
            routedEdges.append(NetworkMapEdgeLayout(
                id: gwStubEdge.id,
                edge: gwStubEdge,
                points: [
                    NetworkMapPoint(x: stubStartX, y: cy),
                    NetworkMapPoint(x: gwX, y: cy),
                ],
                tapStart: !isSingleDirectTrunk
            ))

            let gwPath = simplifyOrthogonal([
                NetworkMapPoint(x: hubSize.width, y: hubDropY),
                NetworkMapPoint(x: trunkX, y: hubDropY),
                NetworkMapPoint(x: trunkX, y: cy),
                NetworkMapPoint(x: gwX, y: cy),
            ])
            pulsePaths[st.gateway.id] = gwPath

            // Level 2 -> Level 3 colored fabric spine & taps are always solid (devices sit on the gateway/peer's LAN).
            let fabricStyle: NetworkMapEdgeStyle = .solid

            switch st.mode {
            case .empty:
                break

            case .single:
                let dev = st.devices[0]
                let dx = devStartX
                let dy = (cy - deviceSize.height * 0.5).rounded()
                let devRect = NetworkMapRect(x: dx, y: dy, width: deviceSize.width, height: deviceSize.height)
                placed.append(NetworkMapNodeLayout(node: dev, rect: devRect))

                let devEdge = fabricEdge(
                    id: edgeByToID[dev.id]?.id ?? "edge:\(st.gateway.id)->\(dev.id)",
                    from: st.gateway.id,
                    to: dev.id,
                    fabric: st.gateway.fabric,
                    style: fabricStyle,
                    packets: dev.packetCounter &+ st.gateway.packetCounter
                )
                routedEdges.append(NetworkMapEdgeLayout(
                    id: devEdge.id,
                    edge: devEdge,
                    points: [
                        NetworkMapPoint(x: gwX + gatewaySize.width, y: cy),
                        NetworkMapPoint(x: dx, y: cy),
                    ]
                ))
                pulsePaths[dev.id] = simplifyOrthogonal(gwPath + [
                    NetworkMapPoint(x: gwX + gatewaySize.width, y: cy),
                    NetworkMapPoint(x: dx, y: cy),
                ])

            case .vcol:
                let subBusX = (gwX + gatewaySize.width + 17.0).rounded()
                let colH = Double(st.devices.count) * deviceSize.height + Double(st.devices.count - 1) * rowGap
                let startY = (cy - colH * 0.5).rounded()
                let devX = devStartX

                // Straight horizontal exit from gateway to vertical splitter bar
                let stemEdge = fabricEdge(
                    id: "stem:\(st.gateway.id)",
                    from: st.gateway.id,
                    to: st.gateway.id,
                    fabric: st.gateway.fabric,
                    style: fabricStyle,
                    packets: st.gateway.packetCounter
                )
                routedEdges.append(NetworkMapEdgeLayout(
                    id: stemEdge.id,
                    edge: stemEdge,
                    points: [
                        NetworkMapPoint(x: gwX + gatewaySize.width, y: cy),
                        NetworkMapPoint(x: subBusX, y: cy),
                    ]
                ))

                var devMidYs: [Double] = []
                for (idx, dev) in st.devices.enumerated() {
                    let dy = (startY + Double(idx) * (deviceSize.height + rowGap)).rounded()
                    let dcy = (dy + deviceSize.height * 0.5).rounded()
                    devMidYs.append(dcy)
                    let devRect = NetworkMapRect(x: devX, y: dy, width: deviceSize.width, height: deviceSize.height)
                    placed.append(NetworkMapNodeLayout(node: dev, rect: devRect))

                    let tapEdge = fabricEdge(
                        id: edgeByToID[dev.id]?.id ?? "edge:\(st.gateway.id)->\(dev.id)",
                        from: st.gateway.id,
                        to: dev.id,
                        fabric: st.gateway.fabric,
                        style: fabricStyle,
                        packets: dev.packetCounter &+ st.gateway.packetCounter
                    )
                    routedEdges.append(NetworkMapEdgeLayout(
                        id: tapEdge.id,
                        edge: tapEdge,
                        points: [
                            NetworkMapPoint(x: subBusX, y: dcy),
                            NetworkMapPoint(x: devX, y: dcy),
                        ],
                        tapStart: true
                    ))

                    // Crisp 5x5 tap dot at EVERY device tap point (first, middle, AND last!)
                    tapDots.append(NetworkMapTapDot(x: subBusX, y: dcy, fabric: st.gateway.fabric))

                    pulsePaths[dev.id] = simplifyOrthogonal(gwPath + [
                        NetworkMapPoint(x: gwX + gatewaySize.width, y: cy),
                        NetworkMapPoint(x: subBusX, y: cy),
                        NetworkMapPoint(x: subBusX, y: dcy),
                        NetworkMapPoint(x: devX, y: dcy),
                    ])
                }

                // Segment vertical splitter bar per tap point for symmetric integer dashes
                let allYs = Array(Set([cy] + devMidYs)).sorted()
                for k in 0..<max(0, allYs.count - 1) {
                    let segEdge = fabricEdge(
                        id: "bus:\(st.gateway.id):\(k)",
                        from: st.gateway.id,
                        to: st.gateway.id,
                        fabric: st.gateway.fabric,
                        style: fabricStyle,
                        packets: st.gateway.packetCounter
                    )
                    routedEdges.append(NetworkMapEdgeLayout(
                        id: segEdge.id,
                        edge: segEdge,
                        points: [
                            NetworkMapPoint(x: subBusX, y: allYs[k]),
                            NetworkMapPoint(x: subBusX, y: allYs[k + 1]),
                        ]
                    ))
                }
            }
        }

        return makeLayout(
            orientation: .leftToRight,
            nodes: placed,
            edges: routedEdges,
            tapDots: tapDots,
            pulsePaths: pulsePaths
        )
    }

    // MARK: - Layout Helpers

    /// Resolves the stroke style for the Level 1 -> Level 2 trunk stub entering a gateway or peer:
    /// - `.dotted` for indirect Relayed P2P peers (`gateway.isRelayed == true`)
    /// - Logical edge style from `NetworkMapSnapshot` when present (distinguishing remote/AURP
    ///   routers `.dashed` from local non-tunneled RTMP routers `.solid`)
    /// - Fallback from `gateway.fabric.isDashed` (`.dashed` for Direct P2P, remote/AURP routers,
    ///   and ARAP Dial-In; `.solid` for local LAN ports and non-tunneled routers)
    private static func trunkStubStyle(
        for gateway: NetworkMapNode,
        logicalEdge: NetworkMapEdge?
    ) -> NetworkMapEdgeStyle {
        if gateway.isRelayed {
            return .dotted
        }
        if let logicalEdge {
            return logicalEdge.style
        }
        if gateway.kind == .routerGateway {
            let isAURP = gateway.routerPortID?.lowercased().hasPrefix("aurp:") == true
                || gateway.subtitle.hasPrefix("AURP")
            return isAURP ? .dashed : .solid
        }
        return gateway.fabric.isDashed ? .dashed : .solid
    }

    private static func orderedGateways(in snapshot: NetworkMapSnapshot) -> [NetworkMapNode] {
        snapshot.nodes
            .filter { $0.kind.isGateway }
            .sorted { a, b in
                if a.fabric.sortRank != b.fabric.sortRank {
                    return a.fabric.sortRank < b.fabric.sortRank
                }
                let cmp = a.title.localizedCaseInsensitiveCompare(b.title)
                if cmp != .orderedSame { return cmp == .orderedAscending }
                return a.id < b.id
            }
    }

    private static func devicesByParent(in snapshot: NetworkMapSnapshot) -> [String: [NetworkMapNode]] {
        var result: [String: [NetworkMapNode]] = [:]
        for node in snapshot.nodes where node.kind.isDevice {
            if let pid = node.parentID {
                result[pid, default: []].append(node)
            }
        }
        // Always order computers first and dedicated printers after, alphabetically within each group
        for key in result.keys {
            result[key]?.sort { lhs, rhs in
                if lhs.isDedicatedPrinter != rhs.isDedicatedPrinter {
                    return !lhs.isDedicatedPrinter
                }
                return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
            }
        }
        return result
    }

    private static func fabricEdge(
        id: String,
        from: String,
        to: String,
        fabric: NetworkMapFabric,
        style: NetworkMapEdgeStyle,
        packets: UInt64
    ) -> NetworkMapEdge {
        NetworkMapEdge(
            id: id,
            fromNodeID: from,
            toNodeID: to,
            fabric: fabric,
            isTrunk: false,
            style: style,
            packetCounter: packets
        )
    }

    /// Removes consecutive duplicate points, collinear intermediate points, and 180°
    /// backtracking spikes from an orthogonal polyline while preserving all 90° corners.
    static func simplifyOrthogonal(_ pts: [NetworkMapPoint]) -> [NetworkMapPoint] {
        let eps = 0.001
        var out: [NetworkMapPoint] = []
        out.reserveCapacity(pts.count)
        for p in pts {
            if let last = out.last, abs(last.x - p.x) < eps && abs(last.y - p.y) < eps {
                continue
            }
            out.append(p)
            // Collapse collinear triples sharing X or Y (including 180° backtracking foldbacks).
            while out.count >= 3 {
                let c = out[out.count - 1]
                let b = out[out.count - 2]
                let a = out[out.count - 3]
                let sameX = abs(a.x - b.x) < eps && abs(b.x - c.x) < eps
                let sameY = abs(a.y - b.y) < eps && abs(b.y - c.y) < eps
                if sameX || sameY {
                    out.remove(at: out.count - 2)
                    if out.count >= 2 {
                        let prev = out[out.count - 2]
                        let cur = out[out.count - 1]
                        if abs(prev.x - cur.x) < eps && abs(prev.y - cur.y) < eps {
                            out.removeLast()
                        }
                    }
                } else {
                    break
                }
            }
        }
        return out
    }

    private static func makeLayout(
        orientation: NetworkMapOrientation,
        nodes: [NetworkMapNodeLayout],
        edges: [NetworkMapEdgeLayout],
        tapDots: [NetworkMapTapDot],
        pulsePaths: [String: [NetworkMapPoint]]
    ) -> NetworkMapLayout {
        var minX = Double.infinity
        var minY = Double.infinity
        var maxX = -Double.infinity
        var maxY = -Double.infinity

        for item in nodes {
            minX = min(minX, item.rect.minX)
            minY = min(minY, item.rect.minY)
            maxX = max(maxX, item.rect.maxX)
            maxY = max(maxY, item.rect.maxY)
        }
        for edge in edges {
            for pt in edge.points {
                minX = min(minX, pt.x)
                minY = min(minY, pt.y)
                maxX = max(maxX, pt.x)
                maxY = max(maxY, pt.y)
            }
        }
        if !minX.isFinite {
            minX = -96; minY = -25; maxX = 96; maxY = 25
        }

        let bounds = NetworkMapRect(
            x: minX,
            y: minY,
            width: max(1, maxX - minX),
            height: max(1, maxY - minY)
        )
        return NetworkMapLayout(
            orientation: orientation,
            nodes: nodes,
            edges: edges,
            tapDots: tapDots,
            pulsePathsByNodeID: pulsePaths,
            bounds: bounds
        )
    }
}
