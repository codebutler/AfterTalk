// AppState+NetworkMapSnapshot.swift
// AfterTalkGUI
//
// Live multi-fabric topology collector: turns the state of AfterTalk's running services
// into a `NetworkMapSnapshot`, and watches the round-trip time of game lobby hosts.

import Foundation
import ARAPServer
import AfterTalkClient
import AppleNetworkAssistant
import AppleTalkCore
import AppleTalkP2P
import AppleTalkRouter
import MacIPGateway
import PAPProtocol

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

        // 8. RTMP Multi-Hop Routers & AURP Tunnels from `routerService`
        var routerInputs: [NetworkMapRouterGatewayInput] = []
        let rSnap = routerService.snapshot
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
        networkMapState.builds.update(for: input)
        let snapshot = networkMapState.builds.snapshot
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
}
