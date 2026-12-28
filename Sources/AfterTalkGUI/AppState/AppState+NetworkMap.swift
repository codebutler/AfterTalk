// AppState+NetworkMap.swift
// AfterTalkGUI
//
// Live multi-fabric topology collector, camera/pulse state, and contextual
// 1-click actions connecting `NetworkMapModel` to AfterTalk's live services.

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

/// Mutable interactive camera, selection, and gated traffic-pulse state for `NetworkMapView`.
@MainActor
final class NetworkMapViewState {
    var selectedNodeID: String?
    var hoveredNodeID: String?

    // Camera (world coordinate at viewport center + zoom scale)
    var zoom: Float = 1.0
    var panX: Float = 0.0
    var panY: Float = 0.0
    var hasFittedOnce: Bool = false
    var hasManualCamera: Bool = false
    var lastTopologyKey: String = ""
    var lastViewportSize: ImVec2 = ImVec2(0, 0)

    // Canvas pan drag state
    var isDraggingPan: Bool = false
    var dragStartMouse: ImVec2 = ImVec2(0, 0)
    var dragStartPan: ImVec2 = ImVec2(0, 0)
    var didDragBeyondThreshold: Bool = false

    // Lightweight gated traffic pulse dots (idle maps keep `activeEdgePulses` empty -> zero CPU burn)
    private var lastEdgeCounters: [String: UInt64] = [:]
    private(set) var activeEdgePulses: [String: Double] = [:]
    private static let pulseDurationSeconds: Double = 0.85

    /// Requests a clean auto-fit on the next render frame.
    func requestFit() {
        hasFittedOnce = false
        hasManualCamera = false
    }

    /// Computes and applies an exact auto-fit camera framing `bounds` cleanly inside `viewport`.
    func fit(bounds: NetworkMapRect, in viewport: ImVec2) {
        guard viewport.x > 40, viewport.y > 40 else { return }
        let padX: Float = 28
        let padTop: Float = 20
        let padBottom: Float = 44 // Leave comfortable breathing room above the bottom legend/zoom chips
        let usableW = max(80, viewport.x - padX * 2)
        let usableH = max(80, viewport.y - padTop - padBottom)
        let scaleX = usableW / Float(max(1.0, bounds.width))
        let scaleY = usableH / Float(max(1.0, bounds.height))
        let targetZoom = min(1.0, max(0.38, min(scaleX, scaleY)))

        zoom = targetZoom
        panX = Float(bounds.midX)
        // Shift visual center slightly up to balance the bottom legend / zoom chip strip
        let verticalBias = (padBottom - padTop) * 0.5 / targetZoom
        panY = Float(bounds.midY) + verticalBias
        hasFittedOnce = true
        lastViewportSize = viewport
    }

    /// Updates traffic pulse state from live edge packet counters.
    /// Completely no-op when counters are unchanged and no pulse is active.
    func updateTrafficPulses(edges: [NetworkMapEdgeLayout], deltaTime: Float) {
        let dt = Double(min(max(deltaTime, 0.0), 0.1))

        // Advance active pulses and prune finished ones
        if !activeEdgePulses.isEmpty {
            var next: [String: Double] = [:]
            next.reserveCapacity(activeEdgePulses.count)
            for (edgeID, progress) in activeEdgePulses {
                let updated = progress + dt / Self.pulseDurationSeconds
                if updated < 1.0 {
                    next[edgeID] = updated
                }
            }
            activeEdgePulses = next
        }

        // Trigger a new pulse only when a link's packet counter genuinely increments
        for edgeLayout in edges {
            let id = edgeLayout.edge.id
            let count = edgeLayout.edge.packetCounter
            if let prev = lastEdgeCounters[id] {
                if count > prev {
                    activeEdgePulses[id] = 0.0
                }
            }
            lastEdgeCounters[id] = count
        }
    }
}

extension AppState {
    // MARK: - Live Multi-Fabric Topology Snapshot Builder

    /// Builds a deduplicated, multi-fabric `NetworkMapSnapshot` from every active AfterTalk transport & service.
    func buildNetworkMapSnapshot() -> NetworkMapSnapshot {
        // 1. Active services running on this AfterTalk hub
        var activeHubServices: [String] = []
        if fileSharingService.isRunning { activeHubServices.append("AFP") }
        if printSharingService.isRunning { activeHubServices.append("PAP") }
        if retroProxyService.isAnyRunning { activeHubServices.append("Proxy") }
        if macIPGatewayService.isRunning { activeHubServices.append("MacIP") }
        if timeServerService.isRunning { activeHubServices.append("Time") }
        if netBootService.isRunning { activeHubServices.append("NetBoot") }
        if mcpService.isListening { activeHubServices.append("MCP") }

        let hubPacketCounter: UInt64 =
            routerService.snapshot.stats.totalForwarded
            &+ routerService.snapshot.stats.totalLocalDelivered
            &+ macIPGatewayService.totalPacketsRx
            &+ macIPGatewayService.totalPacketsTx
            &+ arapService.snapshot.clients.reduce(0) { $0 &+ $1.rxPackets &+ $1.txPackets }

        let hubAddress: String? = {
            if let portAddr = routerService.snapshot.ports.first(where: { $0.isActive && $0.address != nil })?.address {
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

        // 2. Local ports (EtherTalk, TashTalk USB, LToUDP)
        let routerPortsByIface = Dictionary(
            routerService.snapshot.ports.map { ($0.interface.lowercased(), $0) },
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

            let fabric = NetworkMapSnapshot.fabric(forInterface: trimmed)
            let label: String
            switch fabric {
            case .localTalk:
                if TashTalkConstants.isTashTalkInterface(trimmed) {
                    label = "TashTalk USB"
                } else if lower.hasPrefix(LToUDPConstants.interfacePrefix) {
                    label = "LocalTalk (LToUDP)"
                } else {
                    label = "LocalTalk"
                }
            case .etherTalk:
                label = "EtherTalk (\(trimmed))"
            default:
                label = NetworkInterfaceDisplay.shortLabel(for: trimmed)
            }

            let routerPort = routerPortsByIface[lower]
            var netSummary: String? = nil
            if let range = routerPort?.networkRange {
                netSummary = range.start == range.end ? "Net \(range.start)" : "Net \(range.start)–\(range.end)"
            } else if let rInfo = nbpBrowser.routerInfo(for: trimmed) {
                let range = rInfo.networkRange
                netSummary = range.start == range.end ? "Net \(range.start)" : "Net \(range.start)–\(range.end)"
            } else if TashTalkConstants.isTashTalkInterface(trimmed),
                      let devPath = TashTalkConstants.parseSpec(trimmed) {
                netSummary = TashTalkConstants.shortDeviceName(for: devPath)
            } else if lower.hasPrefix(LToUDPConstants.interfacePrefix) {
                netSummary = "Multicast UDP"
            }

            var pktCount: UInt64 = 0
            if let rp = routerPort {
                pktCount &+= rp.rxPackets &+ rp.txPackets
            }
            if macIPGatewayService.isRunning && macIPGatewayService.boundInterface.caseInsensitiveCompare(trimmed) == .orderedSame {
                pktCount &+= macIPGatewayService.totalPacketsRx &+ macIPGatewayService.totalPacketsTx
            }

            localPorts.append(NetworkMapPortInput(
                id: "port:\(fabric.rawValue):\(lower)",
                label: label,
                fabric: fabric,
                interfaceName: trimmed,
                networkSummary: netSummary,
                isActive: isActive,
                packetCounter: pktCount
            ))
        }

        for status in nbpBrowser.interfaceStatuses {
            let active = (status.state == .browsing || status.state == .starting)
            appendLocalPort(iface: status.interface, isActive: active)
        }
        for iface in browseInterfaces {
            appendLocalPort(iface: iface, isActive: appleTalkBrowsingMode == 1)
        }
        for rp in routerService.snapshot.ports where rp.isActive && (rp.kind == .etherTalk || rp.kind == .ltoUDP || rp.kind == .tashTalk) {
            appendLocalPort(iface: rp.interface, isActive: true)
        }

        // 3. AppleTalk NBP entities (Chooser AFP + Printers + full NBP browse + Network Inspector entities)
        var nbpInputs: [NetworkMapNBPEntityInput] = []
        var seenEntityKeys = Set<String>()
        let printerIDs = Set(discoveredPrinters.map(\.id))
        let afpIDs = Set(discoveredServers.map(\.id))

        // Filter out AfterTalk's own locally hosted services (e.g. virtual LaserWriter / AFP server
        // bound to our own AppleTalk node) so AfterTalk never renders itself as an external peer.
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

        func ingestDiscovered(_ entry: DiscoveredServer, forceAFP: Bool = false, forcePrinter: Bool = false) {
            if isLocalSelfHostedEntity(object: entry.object, network: entry.network, node: entry.node) {
                return
            }
            let iface = entry.interface.isEmpty ? selectedInterfaceName : entry.interface
            let key = "\(iface.lowercased())|\(entry.object.lowercased())|\(entry.type.lowercased())|\(entry.network).\(entry.node).\(entry.socket)"
            guard seenEntityKeys.insert(key).inserted else { return }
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
                isPrinter: forcePrinter || printerIDs.contains(entry.id)
            ))
        }

        for srv in discoveredServers { ingestDiscovered(srv, forceAFP: true) }
        for prn in discoveredPrinters { ingestDiscovered(prn, forcePrinter: true) }
        for ent in nbpBrowser.allEntries { ingestDiscovered(ent) }
        for ent in networkInspector.inspection.entities {
            let iface = ent.interface.isEmpty ? networkInspector.lastScannedInterface : ent.interface
            let key = "\(iface.lowercased())|\(ent.object.lowercased())|\(ent.type.lowercased())|\(ent.network).\(ent.node).\(ent.socket)"
            guard seenEntityKeys.insert(key).inserted else { continue }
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
                isPrinter: ClassicPrinterType.from(nbpType: ent.type) != nil
            ))
        }

        // 4. TCP/IP AFP servers (Bonjour + SLP)
        var tcpInputs: [NetworkMapTCPServerInput] = []
        for b in bonjourServers {
            let sigHex = b.serverSignature?.map { String(format: "%02x", $0) }.joined()
            tcpInputs.append(NetworkMapTCPServerInput(
                id: b.id,
                name: b.displayName,
                host: b.resolvedHost ?? b.serviceName,
                port: b.port,
                transportKind: "bonjour",
                serverSignatureHex: sigHex
            ))
        }
        for s in slpServers {
            let sigHex = s.serverSignature?.map { String(format: "%02x", $0) }.joined()
            tcpInputs.append(NetworkMapTCPServerInput(
                id: s.id,
                name: s.displayName,
                host: s.host,
                port: s.port,
                transportKind: "slp",
                serverSignatureHex: sigHex
            ))
        }

        // 5. Remote Control hosts (ANA/ARD, Timbuktu, Program Linking)
        let remoteInputs: [NetworkMapRemoteHostInput] = remoteControlHosts.map { host in
            let net = host.anaEndpoint?.network ?? host.timbuktuEndpoint?.network ?? host.programLinkingEndpoint?.network
            let nd = host.anaEndpoint?.node ?? host.timbuktuEndpoint?.node ?? host.programLinkingEndpoint?.node
            let ip = host.anaEndpoint?.ipAddress ?? host.timbuktuEndpoint?.ipAddress ?? host.programLinkingEndpoint?.ipAddress
            let rawIface = host.anaEndpoint?.interface ?? host.timbuktuEndpoint?.interface ?? host.programLinkingEndpoint?.interface ?? ""
            return NetworkMapRemoteHostInput(
                id: host.id,
                name: host.name,
                zone: host.zone,
                network: net,
                node: nd,
                ipAddress: ip,
                port: host.anaEndpoint?.port ?? host.timbuktuEndpoint?.port ?? host.programLinkingEndpoint?.port,
                interfaceName: rawIface.isEmpty ? selectedInterfaceName : rawIface,
                hasANA: host.anaEndpoint != nil,
                hasTimbuktu: host.timbuktuEndpoint != nil,
                hasPPC: host.programLinkingEndpoint != nil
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

        // 7. P2P WebRTC Peers (only connected / active peers — never clutter with offline/empty ghost branches)
        var p2pInputs: [NetworkMapP2PPeerInput] = []
        let p2pSnap = p2pService.snapshot
        if p2pSnap.isRunning {
            let routerPortsByID = Dictionary(
                routerService.snapshot.ports.map { ($0.id.lowercased(), $0) },
                uniquingKeysWith: { first, _ in first }
            )
            var seenPeerIDs = Set<String>()

            for peer in p2pSnap.trustedPeers {
                let connState = p2pSnap.connectionStates[peer.peerID] ?? .offline
                guard connState.isConnected else { continue }
                seenPeerIDs.insert(peer.peerID)

                let (isRelayed, latencyMs, label): (Bool, Int?, String) = {
                    switch connState {
                    case .connectedDirect(let ms):
                        return (false, ms, ms.map { "Direct · \($0) ms" } ?? "Direct")
                    case .connectedRelayed(let ms):
                        return (true, ms, ms.map { "Relayed · \($0) ms" } ?? "Relayed")
                    default:
                        return (false, nil, connState.displayLabel)
                    }
                }()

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
                let pktCount = routerPortsByID["p2p:\(peer.peerID.lowercased())"].map { $0.rxPackets &+ $0.txPackets } ?? 0

                p2pInputs.append(NetworkMapP2PPeerInput(
                    peerID: peer.peerID,
                    displayName: peer.displayName,
                    zoneName: peer.zoneName,
                    isConnected: true,
                    isRelayed: isRelayed,
                    latencyMs: latencyMs,
                    stateLabel: label,
                    virtualNetworks: vNets,
                    remoteZones: peer.zoneName.isEmpty ? [] : [peer.zoneName],
                    packetCounter: pktCount
                ))
            }

            // Include active public/browser guest peers as well
            for guestID in p2pSnap.activeGuestPeerIDs where !seenPeerIDs.contains(guestID) {
                let connState = p2pSnap.connectionStates[guestID] ?? .connectedDirect(latencyMs: nil)
                guard connState.isConnected else { continue }
                let card = p2pSnap.directoryPeers.first(where: { $0.peerID == guestID })
                let (isRelayed, latencyMs, label): (Bool, Int?, String) = {
                    switch connState {
                    case .connectedDirect(let ms):
                        return (false, ms, ms.map { "Direct · \($0) ms" } ?? "Direct")
                    case .connectedRelayed(let ms):
                        return (true, ms, ms.map { "Relayed · \($0) ms" } ?? "Relayed")
                    default:
                        return (false, nil, connState.displayLabel)
                    }
                }()
                p2pInputs.append(NetworkMapP2PPeerInput(
                    peerID: guestID,
                    displayName: card?.displayName ?? "Guest Peer",
                    zoneName: card?.zoneName ?? "",
                    isConnected: true,
                    isRelayed: isRelayed,
                    latencyMs: latencyMs,
                    stateLabel: label,
                    remoteZones: (card?.zoneName.isEmpty == false) ? [card!.zoneName] : []
                ))
            }
        }

        // 8. RTMP Multi-Hop Routers & AURP Tunnels from `routerService`
        var routerInputs: [NetworkMapRouterGatewayInput] = []
        let rSnap = routerService.snapshot
        if rSnap.isRunning {
            let routesByPort = Dictionary(grouping: rSnap.routes, by: \.portID)

            // AURP tunnel ports
            for port in rSnap.ports where port.kind == .aurp && port.isActive {
                let portRoutes = routesByPort[port.id] ?? []
                let ranges = portRoutes.map { ($0.networkRange.start, $0.networkRange.end) }
                let zones = Array(Set(port.zones + portRoutes.flatMap(\.zones))).sorted()
                let minHops = max(1, Int(portRoutes.map(\.hops).min() ?? 1))
                routerInputs.append(NetworkMapRouterGatewayInput(
                    id: "aurp-\(port.id)",
                    label: port.interface.isEmpty ? "AURP Tunnel" : "AURP \(port.interface)",
                    isAURP: true,
                    portID: port.id,
                    hopCount: minHops,
                    networkRanges: ranges,
                    zones: zones,
                    packetCounter: port.rxPackets &+ port.txPackets &+ port.forwardedPackets
                ))
            }

            // Multi-hop RTMP routes (hops > 0) learned on non-AURP, non-P2P ports, grouped by nextHop router
            let aurpAndP2PPortIDs = Set(rSnap.ports.filter { $0.kind == .aurp || $0.kind == .p2p }.map(\.id))
            let multiHopRoutes = rSnap.routes.filter { $0.hops > 0 && !aurpAndP2PPortIDs.contains($0.portID) }
            let groupedByNextHop = Dictionary(grouping: multiHopRoutes) { route in
                route.nextHop.map { "\($0.network).\($0.node)" } ?? route.portID
            }
            for (hopKey, routes) in groupedByNextHop {
                let ranges = routes.map { ($0.networkRange.start, $0.networkRange.end) }
                let zones = Array(Set(routes.flatMap(\.zones))).sorted()
                let minHops = max(1, Int(routes.map(\.hops).min() ?? 1))
                let portID = routes.first?.portID ?? ""
                let portPkts = rSnap.ports.first(where: { $0.id == portID }).map { $0.forwardedPackets } ?? 0
                routerInputs.append(NetworkMapRouterGatewayInput(
                    id: "rtmp-\(hopKey)",
                    label: "Router \(hopKey)",
                    isAURP: false,
                    portID: portID,
                    nextHopAddress: routes.first?.nextHop.map { "\($0.network).\($0.node)" },
                    hopCount: minHops,
                    networkRanges: ranges,
                    zones: zones,
                    packetCounter: portPkts
                ))
            }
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
        for z in rSnap.zones { allZones.insert(z.zoneName) }
        allZones.remove("*")
        allZones.remove("")

        let input = NetworkMapInput(
            hubName: "AfterTalk",
            hubAddress: hubAddress,
            activeHubServices: activeHubServices,
            hubPacketCounter: hubPacketCounter,
            localPorts: localPorts,
            nbpEntities: nbpInputs,
            tcpServers: tcpInputs,
            remoteControlHosts: remoteInputs,
            macIPLeases: macIPInputs,
            p2pPeers: p2pInputs,
            routerGateways: routerInputs,
            arapClients: arapInputs,
            zones: Array(allZones).sorted()
        )
        return NetworkMapSnapshot.build(from: input)
    }

    // MARK: - Network Map Contextual 1-Click Actions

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

    /// Opens Remote Control (ANA Observe / Timbuktu / Program Linking) for a workstation card in the Network Map.
    func openRemoteControlForNetworkMapNode(_ node: NetworkMapNode) {
        let host: RemoteControlHost? = {
            if let id = node.remoteControlHostID,
               let direct = remoteControlHosts.first(where: { $0.id == id }) {
                return direct
            }
            if let net = node.appleTalkNetwork, let nd = node.appleTalkNode {
                return remoteControlHosts.first(where: { host in
                    let hNet = host.anaEndpoint?.network ?? host.timbuktuEndpoint?.network ?? host.programLinkingEndpoint?.network
                    let hNode = host.anaEndpoint?.node ?? host.timbuktuEndpoint?.node ?? host.programLinkingEndpoint?.node
                    return hNet == net && hNode == nd
                })
            }
            return nil
        }()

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
        openRemoteControlWindow()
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

    /// Triggers the primary action when double-clicking a node card on the Network Map.
    func triggerPrimaryActionForNetworkMapNode(_ node: NetworkMapNode) {
        switch node.kind {
        case .hub:
            openAppleShareActivityWindow()
        case .localPort:
            openAppleTalkToolsWindow(tab: 0)
        case .p2pPeer:
            openP2PActivityWindow()
        case .routerGateway:
            openRouterActivityWindow()
        case .arapClient:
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
                openAppleTalkToolsWindow(tab: 0)
            }
        }
    }

    /// Triggers a live refresh across AppleTalk NBP, Bonjour, SLP, and Remote Control discovery.
    func refreshNetworkMapDiscovery() {
        startBonjourDiscovery()
        if appleTalkBrowsingMode == 1 {
            restartDiscovery()
        }
        if !isDiscoveringRemoteControl && !anaService.isDemoMode && !ppcService.isDemoMode {
            refreshRemoteControlHosts()
        }
    }
}
