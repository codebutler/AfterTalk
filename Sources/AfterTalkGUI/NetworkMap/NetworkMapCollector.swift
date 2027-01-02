// NetworkMapCollector.swift
// AfterTalkGUI
//
// Turns the state of AfterTalk's running services into the input the Network Map is built from.

import AfterTalkChat
import ARAPServer
import AfterTalkClient
import AppleNetworkAssistant
import AppleTalkCore
import AppleTalkP2P
import AppleTalkRouter
import Foundation
import MacIPGateway
import NetBootServer
import PAPProtocol

/// Collects one `NetworkMapInput`. Use a new collector for each.
@MainActor
struct NetworkMapCollector {
    private typealias MachineHint = (osVersion: String?, machineType: String?, afpVersions: [String])

    private let app: AppState
    private let router: RouterSnapshot
    /// AFP machine types known from open sessions, by lowercased server name.
    private let machineHints: [String: MachineHint]
    /// Traffic of each interface used so far, so that every node on it shows the same moment.
    private var trafficByInterface: [String: AppleTalkTrafficSnapshot] = [:]

    init(_ app: AppState) {
        self.app = app
        router = app.routerService.isRunning
            ? app.routerService.snapshot
            : (app.p2pService.autoBridgeRouterSnapshot ?? .stopped)
        var hints = app.networkMapState.demoDeviceHints
        for notice in app.clientNoticeStates.values where !notice.serverName.isEmpty {
            let versions = notice.afpVersionString.isEmpty ? [] : [notice.afpVersionString]
            hints[notice.serverName.lowercased()] = (nil, notice.machineType, versions)
        }
        machineHints = hints
    }

    mutating func collect() -> NetworkMapInput {
        let hubAddress = hubAddress
        let (services, capabilities) = hubServices()
        let localPorts = localPorts()
        var entities = nbpEntities(hubAddress: hubAddress)
        let tcpServers = tcpServers()
        let remoteHosts = remoteHosts()
        let peers = p2pPeers(takingServicesFrom: &entities)
        let traffic = trafficByInterface.values.reduce(UInt64(0)) { $0 &+ $1.totalPackets }
            &+ peers.reduce(UInt64(0)) { $0 &+ $1.packetCounter }

        return NetworkMapInput(
            hubName: app.computerName.name,
            hubAddress: hubAddress,
            activeHubServices: services,
            hubCapabilities: capabilities,
            hubPacketCounter: hubPacketCount &+ traffic,
            localPorts: localPorts,
            nbpEntities: entities,
            tcpServers: tcpServers,
            remoteControlHosts: remoteHosts,
            macIPLeases: macIPLeases(),
            p2pPeers: peers,
            routerGateways: routerGateways(),
            arapClients: arapClients(),
            zones: zones(),
            hardwareIconOverrides: app.networkMapState.hardwareIconOverrides,
            gameLatencyByNodeKey: app.gameLobbies.latencyByNodeKey,
            peerFlows: peerFlows(),
            openNodes: app.networkMapState.openNodes,
            searchedZones: app.discovery.nbp.searchedZones,
            tunnelGroupName: app.networkMapState.tunnelGroupName
        )
    }

    // MARK: - Traffic

    /// Reads live per-interface and per-peer DDP traffic counts from the active AppleTalk stack
    /// (`WASIVirtualEnvironment.node` on WASI `wasm0`, or `AppleTalkInterfaceTrafficRegistry` natively).
    private static func liveTraffic(forInterface interfaceName: String) -> AppleTalkTrafficSnapshot {
        let trimmed = interfaceName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return AppleTalkTrafficSnapshot() }
        #if os(WASI)
        if trimmed.caseInsensitiveCompare("wasm0") == .orderedSame {
            return WASIVirtualEnvironment.node.trafficSnapshot
        }
        #endif
        return AppleTalkInterfaceTrafficRegistry.shared.snapshot(forInterface: trimmed)
    }

    private mutating func traffic(on interface: String) -> AppleTalkTrafficSnapshot {
        let key = interface.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return AppleTalkTrafficSnapshot() }
        if let known = trafficByInterface[key] { return known }
        let snapshot = Self.liveTraffic(forInterface: interface)
        trafficByInterface[key] = snapshot
        return snapshot
    }

    /// Packets between two other nodes: on a shared link, or routed from one link to another.
    private func peerFlows() -> [NetworkMapPeerFlowInput] {
        let registry = AppleTalkInterfaceTrafficRegistry.shared
        var flows: [NetworkMapPeerFlowInput] = []
        func add(_ counts: [AppleTalkFlowKey: UInt64], interface: String?) {
            for (flow, count) in counts where count > 0 {
                flows.append(NetworkMapPeerFlowInput(
                    sourceNetwork: flow.source.network,
                    sourceNode: flow.source.node,
                    destinationNetwork: flow.destination.network,
                    destinationNode: flow.destination.node,
                    interfaceName: interface,
                    packetCounter: count
                ))
            }
        }
        for (interface, traffic) in trafficByInterface { add(traffic.peerFlows, interface: interface) }
        for (interface, counts) in registry.allPeerFlowsByInterface() where trafficByInterface[interface] == nil {
            add(counts, interface: interface)
        }
        add(registry.routedFlowSnapshot().peerFlows, interface: nil)
        return flows
    }

    // MARK: - This Computer

    private func hubServices() -> ([String], [NetworkMapServiceCapability]) {
        var names: [String] = []
        var capabilities: [NetworkMapServiceCapability] = []
        if app.fileSharingService.isRunning {
            names.append("AFP")
            capabilities.append(.afp)
        }
        if app.printSharingService.isRunning {
            names.append("PAP")
            capabilities.append(.pap)
        }
        if app.retroProxyService.isAnyRunning { names.append("Proxy") }
        if app.macIPGatewayService.isRunning {
            names.append("MacIP")
            capabilities.append(.macIP)
        }
        if app.timeServerService.isRunning {
            names.append("Time")
            capabilities.append(.time)
        }
        if app.chatRoomService.isRunning {
            names.append("Chat")
            capabilities.append(.chat)
        }
        if app.routerService.isRunning || router.isRunning {
            names.append("Router")
            capabilities.append(.router)
        }
        if app.p2pService.snapshot.isRunning {
            names.append("P2P")
            capabilities.append(.p2p)
        }
        if app.netBootService.isRunning { names.append("NetBoot") }
        if app.mcpService.isListening { names.append("MCP") }
        return (names, capabilities)
    }

    private var hubPacketCount: UInt64 {
        router.stats.totalForwarded
            &+ router.stats.totalLocalDelivered
            &+ app.macIPGatewayService.totalPacketsRx
            &+ app.macIPGatewayService.totalPacketsTx
            &+ app.arapService.snapshot.clients.reduce(0) { $0 &+ $1.rxPackets &+ $1.txPackets }
    }

    private var hubAddress: String? {
        if let portAddr = router.ports.first(where: { $0.isActive && $0.address != nil })?.address {
            return "\(portAddr.network).\(portAddr.node)"
        }
        if let address = app.macIPGatewayService.networks.lazy.compactMap(\.addressText).first {
            return address
        }
        if let address = app.printSharingService.networks.lazy.compactMap(\.addressText).first {
            return address
        }
        return nil
    }

    // MARK: - Local Ports

    /// Active EtherTalk, TashTalk and LToUDP ports.
    private mutating func localPorts() -> [NetworkMapPortInput] {
        var ports: [NetworkMapPortInput] = []
        var seen = Set<String>()
        func add(_ interface: String, isActive: Bool) {
            if let port = localPort(interface, isActive: isActive, seen: &seen) { ports.append(port) }
        }
        for status in app.discovery.nbp.interfaceStatuses {
            let active = (status.state == .browsing || status.state == .starting)
            add(status.interface, isActive: active)
        }
        for iface in app.browseInterfaces {
            add(iface, isActive: true)
        }
        for rp in router.ports where rp.isActive && (rp.kind == .etherTalk || rp.kind == .udpEthernet || rp.kind == .ltoUDP || rp.kind == .tashTalk) {
            add(rp.interface, isActive: true)
        }
        return ports
    }

    /// `nil` for an interface already in `seen`, or one that is not a local link.
    private mutating func localPort(
        _ iface: String, isActive: Bool, seen: inout Set<String>
    ) -> NetworkMapPortInput? {
        let trimmed = iface.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "(none)" else { return nil }
        let lower = trimmed.lowercased()
        guard !lower.hasPrefix("aurp:"), !PeerAppleTalkNode.isPeerInterface(lower), !lower.hasPrefix("arap:") else { return nil }
        guard seen.insert(lower).inserted else { return nil }

        let routerPort = router.ports.first { $0.interface.lowercased() == lower }
        let isUDPEthernet = UDPEthernetSpec.isUDPEthernetInterface(trimmed)
            || routerPort?.kind == .udpEthernet
        let fabric = NetworkMapSnapshot.fabric(forInterface: trimmed)
        var portRx: UInt64 = 0
        var portTx: UInt64 = 0
        let liveTraffic = traffic(on: trimmed)
        portRx &+= liveTraffic.rxPackets
        portTx &+= liveTraffic.txPackets
        if let rp = routerPort {
            portRx &+= rp.rxPackets
            portTx &+= rp.txPackets
        }
        for lease in app.macIPGatewayService.leases where lease.interface.lowercased() == lower {
            portRx &+= lease.packetsRx
            portTx &+= lease.packetsTx
        }
        let pktCount = portRx &+ portTx

        return NetworkMapPortInput(
            id: "port:\(fabric.rawValue):\(lower)",
            label: portLabel(trimmed, fabric: fabric, isUDPEthernet: isUDPEthernet),
            fabric: fabric,
            interfaceName: trimmed,
            networkSummary: networkSummary(trimmed, routerPort: routerPort, isUDPEthernet: isUDPEthernet),
            isActive: isActive,
            packetCounter: pktCount,
            rxPacketCounter: portRx,
            txPacketCounter: portTx
        )
    }

    private func portLabel(_ trimmed: String, fabric: NetworkMapFabric, isUDPEthernet: Bool) -> String {
        let lower = trimmed.lowercased()
        switch fabric {
        case .localTalk:
            if TashTalkConstants.isTashTalkInterface(trimmed) {
                return "LocalTalk (TashTalk)"
            } else if lower.hasPrefix(LToUDPConstants.interfacePrefix) {
                return "LocalTalk (LToUDP)"
            } else {
                return "LocalTalk"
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
                return "UDP Ethernet (\(shortEndpoint))"
            } else {
                return "EtherTalk (\(trimmed))"
            }
        default:
            return NetworkInterfaceDisplay.shortLabel(for: trimmed)
        }
    }

    private func networkSummary(_ trimmed: String, routerPort: RouterPortSnapshot?, isUDPEthernet: Bool) -> String? {
        let lower = trimmed.lowercased()
        if let range = routerPort?.networkRange {
            return range.start == range.end ? "Net \(range.start)" : "Net \(range.start)–\(range.end)"
        } else if let rInfo = app.discovery.nbp.routerInfo(for: trimmed) {
            let range = rInfo.networkRange
            return range.start == range.end ? "Net \(range.start)" : "Net \(range.start)–\(range.end)"
        } else if isUDPEthernet {
            return "QEMU UDP"
        } else if TashTalkConstants.isTashTalkInterface(trimmed),
                  let devPath = TashTalkConstants.parseSpec(trimmed) {
            return TashTalkConstants.shortDeviceName(for: devPath)
        } else if lower.hasPrefix(LToUDPConstants.interfacePrefix) {
            return "Multicast UDP"
        }
        return nil
    }

    // MARK: - AppleTalk Services

    private mutating func nbpEntities(hubAddress: String?) -> [NetworkMapNBPEntityInput] {
        let afpIDs = Set(app.discovery.nbpServers.map(\.id))
        // AfterTalk's own services must not appear as another computer.
        let served = app.fileSharingService.networks + app.printSharingService.networks
            + app.netBootService.apple2Networks + app.timeServerService.timeLordNetworks
            + app.macIPGatewayService.networks
            + (app.chatRoomService.snapshot?.networks ?? []) + app.p2pService.lobbyPlaces
        let ownNodes = Set(([hubAddress] + served.map(\.addressText))
            .compactMap { $0.flatMap(Self.nodeKey) })
        let papProduct = app.laserWriterUtility.diagnostics?.product
        var entities: [NetworkMapNBPEntityInput] = []
        var seen = Set<String>()

        func add(_ entry: DiscoveredServer, isAFP: Bool = false, isPrinter: Bool = false) {
            if ownNodes.contains("\(entry.network).\(entry.node)"), isOwnService(entry.object) { return }
            let interface = entry.interface.isEmpty ? app.links.defaultInterface : entry.interface
            guard seen.insert(Self.entityKey(
                interface, entry.object, entry.type, entry.network, entry.node, entry.socket
            )).inserted else { return }
            let hint = machineHints[entry.object.lowercased()]
            let counts = traffic(on: interface).counts(forNetwork: entry.network, node: entry.node)
            entities.append(NetworkMapNBPEntityInput(
                id: entry.id,
                object: entry.object,
                type: entry.type,
                zone: entry.zone,
                network: entry.network,
                node: entry.node,
                socket: entry.socket,
                interfaceName: interface,
                isAFP: isAFP || afpIDs.contains(entry.id) || entry.type.caseInsensitiveCompare("AFPServer") == .orderedSame,
                isPrinter: isPrinter || ClassicPrinterType.from(nbpType: entry.type) != nil,
                osVersion: hint?.osVersion,
                machineType: hint?.machineType,
                papProduct: app.laserWriterUtility.selectedPrinterID == entry.id && papProduct?.isEmpty == false
                    ? papProduct : nil,
                afpVersions: hint?.afpVersions ?? [],
                packetCounter: counts.totalPackets,
                rxPacketCounter: counts.rxPackets,
                txPacketCounter: counts.txPackets
            ))
        }

        for server in app.discovery.nbpServers { add(server, isAFP: true) }
        for printer in app.chooserPrinters.printers { add(printer, isPrinter: true) }
        for entry in app.discovery.nbp.allEntries + app.discovery.nbp.entriesInOtherZones { add(entry) }
        for entity in app.networkInspector.inspection.entities {
            if ownNodes.contains("\(entity.network).\(entity.node)"), isOwnService(entity.object) { continue }
            let interface = entity.interface.isEmpty ? app.networkInspector.lastScannedInterface : entity.interface
            guard seen.insert(Self.entityKey(
                interface, entity.object, entity.type, entity.network, entity.node, entity.socket
            )).inserted else { continue }
            let hint = machineHints[entity.object.lowercased()]
            let counts = traffic(on: interface).counts(forNetwork: entity.network, node: entity.node)
            entities.append(NetworkMapNBPEntityInput(
                id: entity.id,
                object: entity.object,
                type: entity.type,
                zone: entity.zone,
                network: entity.network,
                node: entity.node,
                socket: entity.socket,
                interfaceName: interface,
                isAFP: entity.type.caseInsensitiveCompare("AFPServer") == .orderedSame,
                isPrinter: ClassicPrinterType.from(nbpType: entity.type) != nil,
                osVersion: hint?.osVersion,
                machineType: hint?.machineType,
                afpVersions: hint?.afpVersions ?? [],
                packetCounter: counts.totalPackets,
                rxPacketCounter: counts.rxPackets,
                txPacketCounter: counts.txPackets
            ))
        }
        return entities
    }

    private static func entityKey(
        _ interface: String, _ object: String, _ type: String, _ network: UInt16, _ node: UInt8, _ socket: UInt8
    ) -> String {
        "\(interface.lowercased())|\(object.lowercased())|\(type.lowercased())|\(network).\(node).\(socket)"
    }

    /// `net.node` of an address written `net.node` or `net.node.socket`.
    private static func nodeKey(_ address: String) -> String? {
        let parts = address.split(separator: ".")
        return parts.count >= 2 ? "\(parts[0]).\(parts[1])" : nil
    }

    private func isOwnService(_ object: String) -> Bool {
        var names = ["AfterTalk", "AfterTalk LaserWriter"]
        if app.printSharingService.isRunning {
            let name = app.printSharingService.printerName
            names += ClassicPrinterType.allCases.map { $0.derivedPrinterName(fromBaseName: name) }
        }
        if app.netBootService.isRunning {
            names.append(NetBootServerDefaults.serverName(computer: app.computerName.name))
        }
        if app.fileSharingService.isRunning { names.append(app.fileSharingService.serverName) }
        if app.timeServerService.isRunning { names.append(app.computerName.name) }
        if let room = app.chatRoomService.snapshot?.roomName { names.append(room) }
        if !app.p2pService.lobbyPlaces.isEmpty { names.append(LobbyRoom.name) }
        return names.contains { $0.caseInsensitiveCompare(object) == .orderedSame }
    }

    private func zones() -> [String] {
        Set(app.discovery.nbp.availableZones)
            .union(app.networkInspector.inspection.zones)
            .union(router.zones.map(\.zoneName))
            .subtracting(["", "*"])
            .sorted()
    }

    // MARK: - Servers and Computers

    /// AFP servers on TCP/IP, found with Bonjour and SLP.
    private func tcpServers() -> [NetworkMapTCPServerInput] {
        var tcpInputs: [NetworkMapTCPServerInput] = []
        for b in app.discovery.bonjourServers {
            let sigHex = b.serverSignature?.map { String(format: "%02x", $0) }.joined()
            let hint = machineHints[b.displayName.lowercased()]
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
        for s in app.discovery.slpServers {
            let sigHex = s.serverSignature?.map { String(format: "%02x", $0) }.joined()
            let hint = machineHints[s.displayName.lowercased()]
            let devModel = app.discovery.bonjour.deviceModel(forHostName: s.displayName)
                ?? app.discovery.bonjour.deviceModel(forHostName: s.serviceName)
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
        return tcpInputs
    }

    /// Computers found with Network Assistant, Timbuktu and Program Linking.
    private mutating func remoteHosts() -> [NetworkMapRemoteHostInput] {
        let anaMachineByID = Dictionary(uniqueKeysWithValues: app.anaService.machines.map { ($0.id, $0) })
        return app.remoteControlHosts.map { host in
            let net = host.anaEndpoint?.network ?? host.timbuktuEndpoint?.network ?? host.programLinkingEndpoint?.network
            let nd = host.anaEndpoint?.node ?? host.timbuktuEndpoint?.node ?? host.programLinkingEndpoint?.node
            let ip = host.anaEndpoint?.ipAddress ?? host.timbuktuEndpoint?.ipAddress ?? host.programLinkingEndpoint?.ipAddress
            let rawIface = host.anaEndpoint?.interface ?? host.timbuktuEndpoint?.interface ?? host.programLinkingEndpoint?.interface ?? ""

            let matchedANA: ANALabMachine? = {
                if let epID = host.anaEndpoint?.id, let direct = anaMachineByID[epID] {
                    return direct
                }
                if let net, let nd {
                    return app.anaService.machines.first { machine in
                        if case .appleTalk(let addr) = machine.endpoint.transportAddress {
                            return addr.network == net && addr.node == nd
                        }
                        return false
                    }
                }
                return nil
            }()

            let hint = machineHints[host.name.lowercased()]
            let osVersion = matchedANA?.inventory?.osVersion ?? host.anaEndpoint?.osVersion ?? hint?.osVersion
            let machineModel = matchedANA?.reportedModel ?? hint?.machineType
            let macAddress = matchedANA?.inventory?.macAddress

            let resolvedIface = rawIface.isEmpty ? app.links.defaultInterface : rawIface
            let peerCounts: AppleTalkPacketCounts = {
                if let net, let nd {
                    return traffic(on: resolvedIface).counts(forNetwork: net, node: nd)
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
    }

    private func macIPLeases() -> [NetworkMapMacIPLeaseInput] {
        app.macIPGatewayService.leases.map { lease in
            NetworkMapMacIPLeaseInput(
                ipAddress: lease.ipAddress.description,
                network: lease.appleTalkAddress.network,
                node: lease.appleTalkAddress.node,
                interfaceName: lease.interface,
                packetCounter: lease.packetsRx &+ lease.packetsTx
            )
        }
    }

    private func arapClients() -> [NetworkMapARAPClientInput] {
        app.arapService.snapshot.clients.map { client in
            NetworkMapARAPClientInput(
                id: client.id,
                label: client.userDisplay,
                protocolLabel: client.protocolDisplay,
                addressDisplay: client.addressDisplay,
                zone: app.arapService.snapshot.zone,
                network: client.assignedAddress?.network,
                node: client.assignedAddress?.node,
                isConnected: true,
                packetCounter: client.rxPackets &+ client.txPackets
            )
        }
    }

    /// AURP tunnels, and routers more than one hop away.
    private func routerGateways() -> [NetworkMapRouterGatewayInput] {
        var routerInputs: [NetworkMapRouterGatewayInput] = []
        let rSnap = app.routerService.snapshot
        if rSnap.isRunning {
            let routesByPort = Dictionary(grouping: rSnap.routes, by: \.portID)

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
                let port = rSnap.ports.first { $0.id == portID }
                routerInputs.append(NetworkMapRouterGatewayInput(
                    id: "rtmp-\(hopKey)",
                    label: "Router \(hopKey)",
                    isAURP: false,
                    portID: portID,
                    interfaceName: port?.interface,
                    nextHopAddress: routes.first?.nextHop.map { "\($0.network).\($0.node)" },
                    hopCount: minHops,
                    networkRanges: ranges,
                    zones: zones,
                    packetCounter: port?.forwardedPackets ?? 0
                ))
            }
        }
        return routerInputs
    }

    // MARK: - Peers

    /// Connected peers. A service that runs on a peer itself moves from `entities` to that peer.
    private func p2pPeers(takingServicesFrom entities: inout [NetworkMapNBPEntityInput]) -> [NetworkMapP2PPeerInput] {
        let p2p = app.p2pService.snapshot
        guard p2p.isRunning else { return [] }
        var peers: [NetworkMapP2PPeerInput] = []
        for peer in p2p.trustedPeers {
            let state = p2p.connectionStates[peer.peerID] ?? .offline
            guard state.isConnected else { continue }
            peers.append(p2pPeer(peer.peerID, name: peer.displayName, zone: peer.zoneName, state: state, entities: &entities))
        }
        // Guests from the public directory or another tab of the same browser.
        let trusted = Set(peers.map(\.peerID))
        for guest in p2p.activeGuestPeerIDs where !trusted.contains(guest) {
            let state = p2p.connectionStates[guest] ?? .connectedDirect(latencyMs: nil)
            guard state.isConnected else { continue }
            let card = p2p.directoryPeers.first { $0.peerID == guest }
            let zone = card.flatMap { $0.zoneName.isEmpty ? nil : $0.zoneName }
            peers.append(p2pPeer(
                guest, name: card?.displayName ?? "Guest Peer", zone: zone, state: state, entities: &entities
            ))
        }
        return peers
    }

    /// Without a `zone`, the peer is shown in the first zone routed through it.
    private func p2pPeer(
        _ peerID: String, name: String, zone: String?, state: PeerConnectionState,
        entities: inout [NetworkMapNBPEntityInput]
    ) -> NetworkMapP2PPeerInput {
        let p2p = app.p2pService.snapshot
        let id = peerID.lowercased()
        let portIDs = ["p2p-\(id.prefix(12))", "p2p:\(id)"]
        let port = portIDs.lazy.compactMap { id in router.ports.first { $0.id.lowercased() == id } }.first

        var zones = [zone ?? ""].filter { !$0.isEmpty }
        for route in router.routes where portIDs.contains(route.portID.lowercased()) {
            for zone in route.zones where !zone.isEmpty
                && !zones.contains(where: { AppleTalkNameCodec.equalsCaseInsensitive($0, zone) }) {
                zones.append(zone)
            }
        }
        // A wide range is cut off, since each network becomes an entry of its own.
        let networks = (p2p.activeAliases[peerID] ?? p2p.activeAliases[id] ?? []).flatMap { alias in
            let start = alias.localAliasRange.start
            let end = min(alias.localAliasRange.end, start &+ 16)
            return start <= end ? Array(start...end) : []
        }
        let (isRelayed, latency, label): (Bool, Int?, String) = switch state {
        case .connectedDirect(let ms): (false, ms, "Direct")
        case .connectedRelayed(let ms): (true, ms, "Relayed")
        default: (false, nil, state.displayLabel)
        }
        let hosted = takeServices(ofPeer: id, named: name, from: &entities)
        return NetworkMapP2PPeerInput(
            peerID: peerID,
            displayName: name,
            zoneName: zone ?? zones.first ?? "",
            isConnected: true,
            isRelayed: isRelayed,
            latencyMs: latency,
            stateLabel: label,
            virtualNetworks: networks,
            remoteZones: zones,
            hostedServices: hosted.services,
            hostedAppleTalkNetwork: hosted.network,
            hostedAppleTalkNode: hosted.node,
            hostedInterfaceName: hosted.interfaceName,
            hostedAFPServerID: hosted.afpServerID,
            hostedPrinterID: hosted.printerID,
            packetCounter: max(
                port.map { $0.rxPackets &+ $0.txPackets } ?? 0,
                p2p.peerPacketCounts[peerID] ?? p2p.peerPacketCounts[id] ?? 0
            )
        )
    }

    private struct HostedServices {
        var services: [NetworkMapServiceCapability] = []
        var network: UInt16?
        var node: UInt8?
        var interfaceName: String?
        var afpServerID: String?
        var printerID: String?
    }

    /// Remove from `entities` the services registered under the peer's own name, and return them.
    /// They become icons on the peer, which keeps their address and IDs for connecting.
    private func takeServices(
        ofPeer id: String, named name: String, from entities: inout [NetworkMapNBPEntityInput]
    ) -> HostedServices {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var hosted = HostedServices()
        guard !name.isEmpty else { return hosted }
        entities.removeAll { entity in
            guard entity.interfaceName.lowercased() == "p2p:\(id)",
                  entity.object.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == name
            else { return false }
            if hosted.network == nil {
                hosted.network = entity.network
                hosted.node = entity.node
                hosted.interfaceName = entity.interfaceName
            }
            let service: NetworkMapServiceCapability?
            let type = entity.type.lowercased()
            if entity.isAFP || type == "afpserver" {
                service = .afp
                hosted.afpServerID = hosted.afpServerID ?? entity.id
            } else if entity.isPrinter || ClassicPrinterType.from(nbpType: entity.type) != nil {
                service = .pap
                hosted.printerID = hosted.printerID ?? entity.id
            } else {
                service = ["timelord": .time, "ppctoolbox": .ppc, "ipgateway": .macIP, GlobalTalkChat.nbpType.lowercased(): .chat][type]
            }
            if let service, !hosted.services.contains(service) { hosted.services.append(service) }
            return true
        }
        return hosted
    }
}
