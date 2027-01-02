// NetworkMapSnapshot+Build.swift
// AfterTalkClient
//
// Pure topology builder: turns a `NetworkMapInput` into a deduplicated, active-only
// 3-level `NetworkMapSnapshot`.

import Foundation
import AppleTalkCore

// MARK: - Topology Builder, OS-Era Icon Resolution & Multi-Service Deduplication

extension NetworkMapSnapshot {
    /// The remote router of an AURP tunnel, from the name of its interface (`aurp://host:387?localPort=3870`) or
    /// from a router port (`aurp:host:387`). `nil` for anything else.
    static func tunnel(ofInterface name: String) -> (host: String, port: UInt16)? {
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard lower.hasPrefix("aurp:") else { return nil }
        let isURL = lower.hasPrefix(AURPConstants.interfacePrefix)
        let peer = AURPConstants.parseSpec(isURL ? lower : String(lower.dropFirst("aurp:".count)))
        return peer.map { ($0.peerHost, $0.peerPort) }
    }

    /// Classifies an AppleTalk interface specification string into its map fabric.
    public static func fabric(forInterface iface: String) -> NetworkMapFabric {
        let lower = iface.lowercased()
        if lower.hasPrefix("tashtalk:") || lower.hasPrefix("ltoudp:") || lower.hasPrefix("localtalk") {
            return .localTalk
        }
        if lower.hasPrefix("aurp:") {
            return .router
        }
        if lower.hasPrefix("p2p:") {
            return .p2p
        }
        if lower.hasPrefix("arap:") {
            return .arap
        }
        if lower == "tcp" || lower == "udp" || lower == "bonjour" || lower == "slp" {
            return .tcpIP
        }
        return .etherTalk
    }

    /// Maps an NBP service type string to a normalized capability enum.
    public static func capability(forNBPType rawType: String, isAFP: Bool = false, isPrinter: Bool = false) -> NetworkMapServiceCapability {
        if isAFP || rawType.caseInsensitiveCompare("AFPServer") == .orderedSame {
            return .afp
        }
        if isPrinter {
            return .pap
        }
        switch rawType.lowercased() {
        case "laserwriter", "imagewriter", "imagewriter ii", "lq", "imagewriter lq", "deskwriter", "epsonlq2", "epson stylus color 880", "colorstylewriter4000", "colorstylewriter6000", "lwselect300",
             "color stylewriter", "color stylewriter pro", "colorstylewriter", "stylewriter", "grayshare":
            return .pap
        case "mls 2.0", "network assistant":
            return .ana
        case "timbuktu", "timbuktu host", "timbuktu host windows":
            return .timbuktu
        case "ppctoolbox":
            return .ppc
        case "timelord":
            return .time
        case "globaltalk chat atp 2":
            return .chat
        case "ipgateway":
            return .macIP
        case "workstation":
            return .workstation
        default:
            if NBPZoneEntity.category(forType: rawType) == .game {
                return .game
            }
            return .other
        }
    }

    /// Returns `true` when an AppleTalk NBP type string identifies a dot-matrix ImageWriter
    /// (`"ImageWriter"`, `"ImageWriter II"`, `"LQ"`, `"ImageWriter LQ"`).
    public static func isImageWriterNBPType(_ rawType: String) -> Bool {
        switch rawType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "imagewriter", "imagewriter ii", "lq", "imagewriter lq":
            return true
        default:
            return false
        }
    }

    /// Picks the hardware-specific or OS-era Classic Mac / printer icon dynamically:
    /// 0. Explicit per-host manual override from Get Info **Choose Icon** picker (highest priority)
    /// 1. Dedicated printer (only PAP) -> `.imageWriter` (`imageWriter_32`) for ImageWriter II / LQ,
    ///    `.styleWriter` (`styleWriter_32`) for StyleWriter / Color StyleWriter / GrayShare / DeskWriter,
    ///    or `.printer` (`laserWriter_32`) for LaserWriter and PostScript laser printers
    /// 2. Automatic hardware detection via `VintageHardwareIconCatalog`:
    ///    Bonjour `_device-info._tcp` `model=...` -> Apple `Gestalt('mach')` ID ->
    ///    classic model string / hostname heuristics
    /// 3. ANA `Gestalt('sysv')` BCD (`0x06xx` -> System 6, `0x07xx` -> System 7 Happy Mac,
    ///    `0x08xx`/`0x09xx` -> Mac OS 8/9, `0x10xx`+ -> `appleShare_32`)
    /// 4. Human-readable `osVersion` string fallback
    /// 5. AFP version / `machineType` hints (`AFPVersion 1.1`/`2.0` -> System 6,
    ///    `AFPVersion 2.1` -> System 7, `AFP2.2` -> Mac OS 8/9, `Netatalk`/`AFP3.x` -> `appleShare_32`)
    /// 6. Default Classic Mac -> System 7 Happy Mac (`.macSystem7`)
    public static func resolveDeviceIcon(
        capabilities: Set<NetworkMapServiceCapability>,
        fabric: NetworkMapFabric,
        osVersionBCD: UInt32? = nil,
        osVersion: String? = nil,
        machineType: String? = nil,
        afpVersions: [String] = [],
        rawServiceNames: [String] = [],
        displayName: String? = nil,
        bonjourDeviceModel: String? = nil,
        gestaltMachineID: Int32? = nil,
        papProduct: String? = nil,
        manualOverride: VintageHardwareIcon? = nil
    ) -> NetworkMapIconKind {
        if let manualOverride {
            return manualOverride.networkMapIconKind
        }

        let meaningful = capabilities.filter { $0 != .workstation && $0 != .other }
        let isDedicatedPrinter = (meaningful == [.pap])
        if isDedicatedPrinter {
            return VintageHardwareIconCatalog.hardwareIconForPrinter(
                nbpTypes: rawServiceNames,
                papProduct: papProduct,
                displayName: displayName
            ).networkMapIconKind
        }

        if let detectedHardware = VintageHardwareIconCatalog.detectAutomaticHardwareIcon(
            isDedicatedPrinter: false,
            bonjourModel: bonjourDeviceModel,
            gestaltMachineID: gestaltMachineID,
            machineType: machineType,
            displayName: displayName,
            nbpTypes: rawServiceNames,
            papProduct: papProduct
        ) {
            return detectedHardware.networkMapIconKind
        }

        // 1. Authoritative Gestalt('sysv') BCD from Apple Network Assistant
        if let bcd = osVersionBCD, bcd != 0 {
            let major = (bcd >> 8) & 0xFF
            if major >= 0x10 {
                return .fileServer
            }
            switch major {
            case 0x06:
                return .macSystem6
            case 0x07:
                return .macSystem7
            case 0x08:
                return .macOS8
            case 0x09:
                return .macOS9
            default:
                break
            }
        }

        // 2. OS version text fallback (e.g. from ANAInventoryReport)
        if let os = osVersion?.lowercased(), !os.isEmpty {
            if os.contains("mac os x") || os.contains("os x") || os.contains("macos") || os.contains("10.") {
                return .fileServer
            }
            if os.contains("mac os 9") || os.contains("os 9") {
                return .macOS9
            }
            if os.contains("mac os 8") || os.contains("os 8") || os.contains("system 8") {
                return .macOS8
            }
            if os.contains("system 7") || os.contains("mac os 7") {
                return .macSystem7
            }
            if os.contains("system 6") {
                return .macSystem6
            }
        }

        // 3. Machine type & AFP version hints
        if let mt = machineType?.lowercased(), !mt.isEmpty {
            if mt.contains("netatalk") || mt.contains("mac os x") || mt.contains("os x")
                || mt.contains("darwin") || mt.contains("linux") || mt.contains("synology")
                || mt.contains("aftertalk") || mt.contains("appleshare ip") || mt.contains("unix")
                || mt.contains("windows") || mt.contains("nas") {
                return .fileServer
            }
        }

        if !afpVersions.isEmpty {
            let normalized = afpVersions.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            if normalized.contains(where: { $0.hasPrefix("afp3") || $0.hasPrefix("afpx") }) {
                return .fileServer
            }
            if normalized.contains(where: { $0.contains("2.2") }) {
                return .macOS9
            }
            if normalized.contains(where: { $0.contains("2.1") }) {
                return .macSystem7
            }
            if normalized.contains(where: { $0.contains("1.1") || $0.contains("2.0") }) {
                return .macSystem6
            }
        }

        if fabric == .tcpIP {
            return .fileServer
        }

        // Default Classic Mac -> System 7 Happy Mac
        return .macSystem7
    }

    /// Maps hub service labels (e.g. `"AFP"`, `"PAP"`, `"MacIP"`, `"Time"`, `"Router"`)
    /// into normalized `NetworkMapServiceCapability` icons when `hubCapabilities` wasn't passed directly.
    private static func deriveHubCapabilities(from input: NetworkMapInput) -> [NetworkMapServiceCapability] {
        if !input.hubCapabilities.isEmpty {
            return input.hubCapabilities.sorted { $0.sortRank < $1.sortRank }
        }
        var caps: [NetworkMapServiceCapability] = []
        for raw in input.activeHubServices {
            let lower = raw.lowercased()
            let mapped: NetworkMapServiceCapability?
            switch lower {
            case "afp", "file sharing", "appleshare": mapped = .afp
            case "pap", "printing", "print server": mapped = .pap
            case "macip": mapped = .macIP
            case "time", "timelord": mapped = .time
            case "chat": mapped = .chat
            case "router": mapped = .router
            case "p2p", "peers", "p2p peering": mapped = .p2p
            default: mapped = nil
            }
            if let mapped, !caps.contains(mapped) {
                caps.append(mapped)
            }
        }
        return caps.sorted { $0.sortRank < $1.sortRank }
    }

    /// Builds a deduplicated, active-only, strict 3-level `NetworkMapSnapshot` from live service inputs.
    /// `zones` in order, without names that differ only in case. Zone names ignore case (Inside AppleTalk, 2nd Ed.,
    /// Ch. 8), node IDs hold them in lower case, and a router or peer may send any list.
    static func distinctZones(_ zones: [String]) -> [String] {
        var seen: Set<String> = []
        return zones.sorted().filter { seen.insert(zoneKey($0)).inserted }
    }

    /// The same text for all spellings of one zone. AppleTalk ignores the case of letters, but not for all letters
    /// with accents: "LAB" is "Lab", while "Á" is not "á" (*Inside AppleTalk*, 2nd Ed., Appendix D, Table D-2).
    public static func zoneKey(_ name: String) -> String {
        AppleTalkNameCodec.decode(AppleTalkNameCodec.normalizedBytes(name))
    }

    public static func build(from input: NetworkMapInput) -> NetworkMapSnapshot {
        // 1. Level 1 Hub (displays local system's actual display name with AfterTalk icon)
        let cleanHubName = input.hubName.trimmingCharacters(in: .whitespacesAndNewlines)
        let hubSubtitle: String
        if let addr = input.hubAddress, !addr.isEmpty {
            if !input.activeHubServices.isEmpty {
                hubSubtitle = "\(addr), \(input.activeHubServices.joined(separator: ", "))"
            } else {
                hubSubtitle = "This Computer, \(addr)"
            }
        } else if !input.activeHubServices.isEmpty {
            hubSubtitle = input.activeHubServices.joined(separator: ", ")
        } else {
            hubSubtitle = "This Computer"
        }

        let hubCapabilities = deriveHubCapabilities(from: input)
        let hubNode = NetworkMapNode(
            id: Self.hubNodeID,
            kind: .hub,
            fabric: .etherTalk,
            icon: .aftertalk,
            title: cleanHubName.isEmpty ? "AfterTalk" : cleanHubName,
            subtitle: hubSubtitle,
            zone: input.zones.first ?? "*",
            appleTalkAddress: input.hubAddress,
            connectionStateLabel: input.activeHubServices.isEmpty ? "Ready" : "\(input.activeHubServices.count) active",
            services: hubCapabilities,
            rawServiceNames: input.activeHubServices,
            parentID: nil,
            isOnline: true,
            packetCounter: input.hubPacketCounter
        )

        var nodes: [NetworkMapNode] = [hubNode]
        var edges: [NetworkMapEdge] = []
        var activeFabricsSet = Set<NetworkMapFabric>()
        var zonesSet = Set<String>()
        for z in input.zones where !z.isEmpty && z != "*" {
            zonesSet.insert(z)
        }

        // Index MacIP leases by (network, node) for O(1) attachment onto AppleTalk device cards.
        // Without a router every network has number 0, so the interface counts as well when the lease has one.
        struct NodeAddrKey: Hashable {
            let network: UInt16
            let node: UInt8
            let interface: String
        }
        var leaseByAddr: [NodeAddrKey: NetworkMapMacIPLeaseInput] = [:]
        for lease in input.macIPLeases {
            leaseByAddr[NodeAddrKey(
                network: lease.network, node: lease.node, interface: lease.interfaceName.lowercased()
            )] = lease
        }
        var consumedLeaseKeys = Set<NodeAddrKey>()

        // Active-only P2P peers: strictly hide disconnected / offline peers!
        let activeP2PPeers = input.p2pPeers
            .filter(\.isConnected)
            .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }

        let activeRouterGateways = input.routerGateways
            .sorted { lhs, rhs in
                if lhs.isAURP != rhs.isAURP { return lhs.isAURP }
                return lhs.label.localizedCaseInsensitiveCompare(rhs.label) == .orderedAscending
            }

        // A zone can hold several networks (*Inside AppleTalk, 2nd Ed.*, Ch. 8), so its name alone does not say where
        // a Mac is. It decides only for a gateway that told no network numbers, or for a Mac that was not seen on
        // one of this computer's own ports.
        let activeLocalInterfaces = Set(input.localPorts.filter(\.isActive).map { $0.interfaceName.lowercased() })
        func zoneDecides(hasNetworkNumbers: Bool, interfaceName: String) -> Bool {
            !hasNetworkNumbers || !activeLocalInterfaces.contains(
                interfaceName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            )
        }

        func matchingP2PPeer(network: UInt16, zone: String, interfaceName: String) -> NetworkMapP2PPeerInput? {
            // What a tunnel leads to is behind its remote router, also when a peer's zone has the same name.
            if Self.tunnel(ofInterface: interfaceName) != nil { return nil }
            if interfaceName.lowercased().hasPrefix("p2p:") {
                let targetID = String(interfaceName.dropFirst(4))
                if let direct = activeP2PPeers.first(where: { $0.peerID.caseInsensitiveCompare(targetID) == .orderedSame }) {
                    return direct
                }
            }
            if let byNet = activeP2PPeers.first(where: { $0.virtualNetworks.contains(network) }) {
                return byNet
            }
            if !zone.isEmpty && zone != "*" {
                if let byZone = activeP2PPeers.first(where: { peer in
                    zoneDecides(hasNetworkNumbers: !peer.virtualNetworks.isEmpty, interfaceName: interfaceName)
                        && (peer.zoneName.caseInsensitiveCompare(zone) == .orderedSame
                            || peer.remoteZones.contains(where: { $0.caseInsensitiveCompare(zone) == .orderedSame }))
                }) {
                    return byZone
                }
            }
            return nil
        }

        func matchingRouterGateway(network: UInt16, zone: String, interfaceName: String) -> NetworkMapRouterGatewayInput? {
            let tunnel = Self.tunnel(ofInterface: interfaceName)
            if let tunnel, let exact = activeRouterGateways.first(where: {
                $0.isAURP && Self.tunnel(ofInterface: $0.portID).map { $0 == tunnel } == true
            }) {
                return exact
            }
            if let byRange = activeRouterGateways.first(where: { gw in
                gw.networkRanges.contains { network >= $0.start && network <= $0.end }
            }) {
                return byRange
            }
            if !zone.isEmpty && zone != "*" {
                if let byZone = activeRouterGateways.first(where: { gw in
                    zoneDecides(hasNetworkNumbers: !gw.networkRanges.isEmpty, interfaceName: interfaceName)
                        && gw.zones.contains { $0.caseInsensitiveCompare(zone) == .orderedSame }
                }) {
                    return byZone
                }
            }
            return nil
        }

        // 2. Group & deduplicate AppleTalk entities by (parentGroupKey, network, node)
        struct MergedAppleTalkDevice {
            let parentID: String
            let isRemote: Bool
            let fabric: NetworkMapFabric
            let interfaceName: String
            let network: UInt16
            let node: UInt8
            var zone: String
            var bestTitle: String
            var titlePriority: Int
            var capabilities: Set<NetworkMapServiceCapability>
            var rawServiceNames: [String]
            var gameLobbies: [NetworkMapGameLobby]
            var gameLatency: NetworkMapGameLatencyMetrics?
            var afpServerID: String?
            var printerID: String?
            var chatRoomID: String?
            var remoteControlHostID: String?
            var macIPAddress: String?
            var hopCount: Int?
            var leasePacketCounter: UInt64
            var peerPacketCounter: UInt64
            var rxPacketCounter: UInt64
            var txPacketCounter: UInt64
            var osVersionBCD: UInt32?
            var osVersion: String?
            var machineType: String?
            var macAddress: String?
            var gestaltMachineID: Int32?
            var papProduct: String?
            var afpVersions: [String]
            var supportedUAMs: [String]
        }

        struct DeviceMergeKey: Hashable {
            let parentID: String
            let network: UInt16
            let node: UInt8
        }

        let activeConfiguredLocalPorts = input.localPorts.filter(\.isActive)
        var portInputByInterface: [String: NetworkMapPortInput] = [:]
        for port in activeConfiguredLocalPorts {
            portInputByInterface[port.interfaceName.lowercased()] = port
        }

        func resolveLocalPortID(forInterface rawIface: String, fabric: NetworkMapFabric) -> (portID: String, resolvedIface: String) {
            let trimmed = rawIface.trimmingCharacters(in: .whitespacesAndNewlines)
            if let exact = portInputByInterface[trimmed.lowercased()] {
                return (exact.id, exact.interfaceName)
            }
            if let sameFabric = activeConfiguredLocalPorts.first(where: { $0.fabric == fabric }) {
                return (sameFabric.id, sameFabric.interfaceName)
            }
            let key = trimmed.isEmpty ? fabric.rawValue : trimmed.lowercased()
            return ("port:\(fabric.rawValue):\(key)", trimmed)
        }

        var mergedDevices: [DeviceMergeKey: MergedAppleTalkDevice] = [:]
        var synthesizedLocalPorts: [String: NetworkMapPortInput] = [:]
        var dynamicRouterGateways: [String: NetworkMapRouterGatewayInput] = [:]

        func ensureLocalPort(_ portID: String, interfaceName: String, fabric: NetworkMapFabric) {
            guard synthesizedLocalPorts[portID] == nil else { return }
            if let configured = activeConfiguredLocalPorts.first(where: { $0.id == portID }) {
                synthesizedLocalPorts[portID] = configured
                return
            }
            let label: String
            switch fabric {
            case .localTalk:
                if interfaceName.lowercased().hasPrefix("tashtalk:") {
                    label = "LocalTalk (TashTalk)"
                } else if interfaceName.lowercased().hasPrefix("ltoudp:") {
                    label = "LocalTalk (LToUDP)"
                } else {
                    label = "LocalTalk"
                }
            case .etherTalk:
                label = interfaceName.isEmpty ? "EtherTalk" : "EtherTalk (\(interfaceName))"
            case .tcpIP:
                label = "TCP/IP"
            default:
                label = interfaceName.isEmpty ? fabric.displayName : interfaceName
            }
            synthesizedLocalPorts[portID] = NetworkMapPortInput(
                id: portID,
                label: label,
                fabric: fabric,
                interfaceName: interfaceName,
                isActive: true
            )
        }

        func mergeAppleTalkEntity(
            name: String,
            zone: String,
            network: UInt16,
            node: UInt8,
            interfaceName: String,
            capability: NetworkMapServiceCapability,
            rawType: String,
            titlePriority: Int,
            gameLobby: NetworkMapGameLobby? = nil,
            afpServerID: String? = nil,
            printerID: String? = nil,
            chatRoomID: String? = nil,
            remoteControlHostID: String? = nil,
            osVersionBCD: UInt32? = nil,
            osVersion: String? = nil,
            machineType: String? = nil,
            macAddress: String? = nil,
            gestaltMachineID: Int32? = nil,
            papProduct: String? = nil,
            afpVersions: [String] = [],
            supportedUAMs: [String] = [],
            packetCounter: UInt64 = 0,
            rxPacketCounter: UInt64 = 0,
            txPacketCounter: UInt64 = 0
        ) {
            if !zone.isEmpty && zone != "*" {
                zonesSet.insert(zone)
            }
            let parentID: String
            let isRemote: Bool
            let fabric: NetworkMapFabric
            var hopCount: Int? = nil

            if let p2p = matchingP2PPeer(network: network, zone: zone, interfaceName: interfaceName) {
                parentID = "p2p:\(p2p.peerID)"
                isRemote = true
                fabric = .p2p
            } else if interfaceName.lowercased().hasPrefix("p2p:") {
                // Entity belongs to a disconnected P2P peer -> strictly hide on active-only map!
                return
            } else if let router = matchingRouterGateway(network: network, zone: zone, interfaceName: interfaceName) {
                parentID = "router:\(router.id)"
                isRemote = true
                fabric = .router
                hopCount = router.hopCount
            } else if let tunnel = Self.tunnel(ofInterface: interfaceName) {
                let peerLabel = tunnel.port == AURPConstants.defaultPort ? tunnel.host : "\(tunnel.host):\(tunnel.port)"
                let gwID = "aurp-\(peerLabel)"
                if dynamicRouterGateways[gwID] == nil {
                    dynamicRouterGateways[gwID] = NetworkMapRouterGatewayInput(
                        id: gwID,
                        label: "AURP \(peerLabel)",
                        isAURP: true,
                        portID: interfaceName,
                        hopCount: 1
                    )
                }
                parentID = "router:\(gwID)"
                isRemote = true
                fabric = .router
                hopCount = 1
            } else {
                fabric = Self.fabric(forInterface: interfaceName)
                let resolved = resolveLocalPortID(forInterface: interfaceName, fabric: fabric)
                parentID = resolved.portID
                isRemote = false
                ensureLocalPort(parentID, interfaceName: resolved.resolvedIface, fabric: fabric)
            }

            let key = DeviceMergeKey(parentID: parentID, network: network, node: node)
            let matchedKey = [interfaceName.lowercased(), ""].lazy
                .map { NodeAddrKey(network: network, node: node, interface: $0) }
                .first { leaseByAddr[$0] != nil }
            let matchedLease = matchedKey.flatMap { leaseByAddr[$0] }
            if let matchedKey { consumedLeaseKeys.insert(matchedKey) }
            let nodeLatency = input.gameLatencyByNodeKey[NetworkMapGameLobby.latencyKey(
                network: network, node: node, interfaceName: interfaceName
            )]

            if var existing = mergedDevices[key] {
                if titlePriority > existing.titlePriority && !name.isEmpty {
                    existing.bestTitle = name
                    existing.titlePriority = titlePriority
                }
                if (existing.zone.isEmpty || existing.zone == "*") && !zone.isEmpty && zone != "*" {
                    existing.zone = zone
                }
                existing.capabilities.insert(capability)
                if matchedLease != nil {
                    existing.capabilities.insert(.macIP)
                }
                if !rawType.isEmpty && !existing.rawServiceNames.contains(rawType) {
                    existing.rawServiceNames.append(rawType)
                }
                if let lobby = gameLobby, !existing.gameLobbies.contains(where: { $0.id == lobby.id }) {
                    existing.gameLobbies.append(lobby)
                    existing.gameLatency = NetworkMapGameLatencyMetrics.worst(existing.gameLatency, lobby.latency ?? nodeLatency)
                }
                if existing.afpServerID == nil, let afpServerID {
                    existing.afpServerID = afpServerID
                }
                if existing.printerID == nil, let printerID {
                    existing.printerID = printerID
                }
                if existing.chatRoomID == nil, let chatRoomID {
                    existing.chatRoomID = chatRoomID
                }
                if existing.remoteControlHostID == nil, let remoteControlHostID {
                    existing.remoteControlHostID = remoteControlHostID
                }
                if existing.macIPAddress == nil, let lease = matchedLease {
                    existing.macIPAddress = lease.ipAddress
                    existing.leasePacketCounter &+= lease.packetCounter
                }
                // Per-node AppleTalk DDP counts are shared across all NBP/remote entities on
                // the same `(parentID, network, node)` — take `max` so multiple NBP registrations
                // on one Mac never multiply its packet counter.
                existing.peerPacketCounter = max(existing.peerPacketCounter, max(packetCounter, rxPacketCounter &+ txPacketCounter))
                existing.rxPacketCounter = max(existing.rxPacketCounter, rxPacketCounter)
                existing.txPacketCounter = max(existing.txPacketCounter, txPacketCounter)
                if existing.osVersionBCD == nil, let bcd = osVersionBCD, bcd != 0 {
                    existing.osVersionBCD = bcd
                }
                if (existing.osVersion?.isEmpty ?? true), let os = osVersion, !os.isEmpty {
                    existing.osVersion = os
                }
                if (existing.machineType?.isEmpty ?? true), let mt = machineType, !mt.isEmpty {
                    existing.machineType = mt
                }
                if (existing.macAddress?.isEmpty ?? true), let mac = macAddress, !mac.isEmpty {
                    existing.macAddress = mac
                }
                if existing.gestaltMachineID == nil, let machID = gestaltMachineID {
                    existing.gestaltMachineID = machID
                }
                if (existing.papProduct?.isEmpty ?? true), let prod = papProduct, !prod.isEmpty {
                    existing.papProduct = prod
                }
                for v in afpVersions where !existing.afpVersions.contains(v) {
                    existing.afpVersions.append(v)
                }
                for u in supportedUAMs where !existing.supportedUAMs.contains(u) {
                    existing.supportedUAMs.append(u)
                }
                mergedDevices[key] = existing
            } else {
                var caps: Set<NetworkMapServiceCapability> = [capability]
                if matchedLease != nil {
                    caps.insert(.macIP)
                }
                mergedDevices[key] = MergedAppleTalkDevice(
                    parentID: parentID,
                    isRemote: isRemote,
                    fabric: fabric,
                    interfaceName: interfaceName,
                    network: network,
                    node: node,
                    zone: zone.isEmpty ? "*" : zone,
                    bestTitle: name.isEmpty ? "\(network).\(node)" : name,
                    titlePriority: titlePriority,
                    capabilities: caps,
                    rawServiceNames: rawType.isEmpty ? [] : [rawType],
                    gameLobbies: gameLobby.map { [$0] } ?? [],
                    gameLatency: gameLobby != nil ? (gameLobby?.latency ?? nodeLatency) : nil,
                    afpServerID: afpServerID,
                    printerID: printerID,
                    chatRoomID: chatRoomID,
                    remoteControlHostID: remoteControlHostID,
                    macIPAddress: matchedLease?.ipAddress,
                    hopCount: hopCount,
                    leasePacketCounter: matchedLease?.packetCounter ?? 0,
                    peerPacketCounter: max(packetCounter, rxPacketCounter &+ txPacketCounter),
                    rxPacketCounter: rxPacketCounter,
                    txPacketCounter: txPacketCounter,
                    osVersionBCD: (osVersionBCD ?? 0) != 0 ? osVersionBCD : nil,
                    osVersion: osVersion,
                    machineType: machineType,
                    macAddress: macAddress,
                    gestaltMachineID: gestaltMachineID,
                    papProduct: papProduct,
                    afpVersions: afpVersions,
                    supportedUAMs: supportedUAMs
                )
            }
        }

        // Ingest NBP entities
        for entity in input.nbpEntities {
            let cap = Self.capability(forNBPType: entity.type, isAFP: entity.isAFP, isPrinter: entity.isPrinter)
            if cap == .macIP || cap == .time {
                continue
            }
            let isUnnamed = entity.object.caseInsensitiveCompare("<Unnamed>") == .orderedSame
                || entity.object.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let displayName = (isUnnamed && !entity.type.isEmpty) ? entity.type : entity.object
            let priority: Int
            switch cap {
            case .afp: priority = 50
            case .ana, .timbuktu: priority = 45
            case .pap: priority = 40
            case .workstation: priority = isUnnamed ? 15 : 35
            case .ppc: priority = 30
            case .game: priority = isUnnamed ? 15 : 25
            default: priority = isUnnamed ? 15 : 20
            }
            let gameLobby: NetworkMapGameLobby?
            if cap == .game {
                let nodeLatency = input.gameLatencyByNodeKey[NetworkMapGameLobby.latencyKey(
                    network: entity.network, node: entity.node, interfaceName: entity.interfaceName
                )]
                gameLobby = NetworkMapGameLobby(
                    gameTitle: NBPZoneEntity.friendlyTypeName(forType: entity.type),
                    lobbyName: entity.object,
                    nbpType: entity.type,
                    zone: entity.zone,
                    network: entity.network,
                    node: entity.node,
                    socket: entity.socket,
                    interfaceName: entity.interfaceName,
                    latency: nodeLatency
                )
            } else {
                gameLobby = nil
            }
            mergeAppleTalkEntity(
                name: displayName,
                zone: entity.zone,
                network: entity.network,
                node: entity.node,
                interfaceName: entity.interfaceName,
                capability: cap,
                rawType: entity.type,
                titlePriority: priority,
                gameLobby: gameLobby,
                afpServerID: cap == .afp ? entity.id : nil,
                printerID: cap == .pap ? entity.id : nil,
                chatRoomID: cap == .chat ? entity.id : nil,
                osVersion: entity.osVersion,
                machineType: entity.machineType,
                papProduct: entity.papProduct,
                afpVersions: entity.afpVersions,
                supportedUAMs: entity.supportedUAMs,
                packetCounter: entity.packetCounter,
                rxPacketCounter: entity.rxPacketCounter,
                txPacketCounter: entity.txPacketCounter
            )
        }

        // Ingest Remote Control hosts (ANA/ARD, Timbuktu, PPC)
        var tcpRemoteHosts: [NetworkMapRemoteHostInput] = []
        for host in input.remoteControlHosts {
            if let net = host.network, let node = host.node {
                if host.hasANA {
                    mergeAppleTalkEntity(
                        name: host.name,
                        zone: host.zone,
                        network: net,
                        node: node,
                        interfaceName: host.interfaceName,
                        capability: .ana,
                        rawType: "ANA",
                        titlePriority: 46,
                        remoteControlHostID: host.id,
                        osVersionBCD: host.osVersionBCD,
                        osVersion: host.osVersion,
                        machineType: host.machineModel,
                        macAddress: host.macAddress,
                        gestaltMachineID: host.gestaltMachineID,
                        packetCounter: host.packetCounter,
                        rxPacketCounter: host.rxPacketCounter,
                        txPacketCounter: host.txPacketCounter
                    )
                }
                if host.hasTimbuktu {
                    mergeAppleTalkEntity(
                        name: host.name,
                        zone: host.zone,
                        network: net,
                        node: node,
                        interfaceName: host.interfaceName,
                        capability: .timbuktu,
                        rawType: "Timbuktu",
                        titlePriority: 45,
                        remoteControlHostID: host.id,
                        osVersionBCD: host.osVersionBCD,
                        osVersion: host.osVersion,
                        machineType: host.machineModel,
                        macAddress: host.macAddress,
                        gestaltMachineID: host.gestaltMachineID,
                        packetCounter: host.packetCounter,
                        rxPacketCounter: host.rxPacketCounter,
                        txPacketCounter: host.txPacketCounter
                    )
                }
                if host.hasPPC {
                    mergeAppleTalkEntity(
                        name: host.name,
                        zone: host.zone,
                        network: net,
                        node: node,
                        interfaceName: host.interfaceName,
                        capability: .ppc,
                        rawType: "PPCToolBox",
                        titlePriority: 30,
                        remoteControlHostID: host.id,
                        osVersionBCD: host.osVersionBCD,
                        osVersion: host.osVersion,
                        machineType: host.machineModel,
                        macAddress: host.macAddress,
                        gestaltMachineID: host.gestaltMachineID,
                        packetCounter: host.packetCounter,
                        rxPacketCounter: host.rxPacketCounter,
                        txPacketCounter: host.txPacketCounter
                    )
                }
            } else {
                tcpRemoteHosts.append(host)
            }
        }

        // Attach any unmatched MacIP leases as LocalTalk/EtherTalk clients
        for lease in input.macIPLeases {
            let addrKey = NodeAddrKey(
                network: lease.network, node: lease.node, interface: lease.interfaceName.lowercased()
            )
            guard !consumedLeaseKeys.contains(addrKey) else { continue }
            let iface = lease.interfaceName.isEmpty
                ? (activeConfiguredLocalPorts.first(where: { $0.fabric == .localTalk || $0.fabric == .etherTalk })?.interfaceName ?? "en0")
                : lease.interfaceName
            mergeAppleTalkEntity(
                name: "MacIP \(lease.network).\(lease.node)",
                zone: "*",
                network: lease.network,
                node: lease.node,
                interfaceName: iface,
                capability: .macIP,
                rawType: "MacIP",
                titlePriority: 20
            )
        }

        // 3. Deduplicate TCP/IP AFP servers + TCP remote hosts (under local TCP/IP port when present)
        var tcpDevices: [NetworkMapNode] = []
        let tcpPortID = "port:tcpIP:tcp"
        var seenTCPKeys = Set<String>()

        for srv in input.tcpServers {
            let dedupeKey = srv.serverSignatureHex?.lowercased()
                ?? "\(srv.host.lowercased()):\(srv.port)"
            guard seenTCPKeys.insert(dedupeKey).inserted else { continue }
            ensureLocalPort(tcpPortID, interfaceName: "tcp", fabric: .tcpIP)
            let hostDisplay = srv.port == 548 ? srv.host : "\(srv.host):\(srv.port)"
            let nodeID = "dev:tcp:\(srv.id)"
            let identity = VintageHardwareHostIdentity(
                tcpHost: srv.host,
                hostname: srv.name,
                nodeID: nodeID
            )
            let overrideIcon = VintageHardwareIconOverrideStore.resolveOverride(
                for: identity,
                in: input.hardwareIconOverrides
            )
            let icon = Self.resolveDeviceIcon(
                capabilities: [.afp],
                fabric: .tcpIP,
                machineType: srv.machineType,
                afpVersions: srv.afpVersions,
                displayName: srv.name,
                bonjourDeviceModel: srv.bonjourDeviceModel,
                manualOverride: overrideIcon
            )
            tcpDevices.append(NetworkMapNode(
                id: nodeID,
                kind: .localDevice,
                fabric: .tcpIP,
                icon: icon,
                title: srv.name,
                subtitle: "\(hostDisplay), AFP",
                zone: "*",
                interfaceName: "tcp",
                tcpHost: srv.host,
                tcpPort: srv.port,
                machineType: srv.machineType,
                bonjourDeviceModel: srv.bonjourDeviceModel,
                isManualIconOverride: overrideIcon != nil,
                afpVersions: srv.afpVersions,
                supportedUAMs: srv.supportedUAMs,
                services: [.afp],
                rawServiceNames: [srv.transportKind == "slp" ? "SLP AFP" : "Bonjour AFP"],
                parentID: tcpPortID,
                isOnline: true,
                afpServerID: srv.id,
                afpTransportKind: srv.transportKind
            ))
        }

        for host in tcpRemoteHosts {
            ensureLocalPort(tcpPortID, interfaceName: "tcp", fabric: .tcpIP)
            var caps: [NetworkMapServiceCapability] = []
            if host.hasANA { caps.append(.ana) }
            if host.hasTimbuktu { caps.append(.timbuktu) }
            if host.hasPPC { caps.append(.ppc) }
            let capText = caps.map(\.shortLabel).joined(separator: ", ")
            let hostStr = host.ipAddress ?? host.name
            let nodeID = "dev:tcp:rc:\(host.id)"
            let identity = VintageHardwareHostIdentity(
                macAddress: host.macAddress,
                tcpHost: host.ipAddress,
                hostname: host.name,
                nodeID: nodeID
            )
            let overrideIcon = VintageHardwareIconOverrideStore.resolveOverride(
                for: identity,
                in: input.hardwareIconOverrides
            )
            let icon = Self.resolveDeviceIcon(
                capabilities: Set(caps),
                fabric: .tcpIP,
                osVersionBCD: host.osVersionBCD,
                osVersion: host.osVersion,
                machineType: host.machineModel,
                displayName: host.name,
                gestaltMachineID: host.gestaltMachineID,
                manualOverride: overrideIcon
            )
            tcpDevices.append(NetworkMapNode(
                id: nodeID,
                kind: .localDevice,
                fabric: .tcpIP,
                icon: icon,
                title: host.name,
                subtitle: capText.isEmpty ? hostStr : "\(hostStr), \(capText)",
                zone: host.zone,
                interfaceName: "tcp",
                tcpHost: host.ipAddress,
                tcpPort: host.port,
                osVersionBCD: host.osVersionBCD,
                osVersion: host.osVersion,
                machineType: host.machineModel,
                macAddress: host.macAddress,
                gestaltMachineID: host.gestaltMachineID,
                isManualIconOverride: overrideIcon != nil,
                services: caps,
                rawServiceNames: caps.map(\.shortLabel),
                parentID: tcpPortID,
                isOnline: true,
                remoteControlHostID: host.id
            ))
        }

        // Convert merged AppleTalk devices into `NetworkMapNode`s
        var localDeviceNodes: [NetworkMapNode] = tcpDevices
        var remoteDeviceNodes: [NetworkMapNode] = []

        for dev in mergedDevices.values {
            let sortedCaps = dev.capabilities.sorted { $0.sortRank < $1.sortRank }
            let displayCaps: [NetworkMapServiceCapability] = {
                let primary = sortedCaps.filter { $0 != .workstation && $0 != .other }
                return primary.isEmpty ? sortedCaps : primary
            }()
            let capsLabel = displayCaps.map(\.shortLabel).joined(separator: ", ")
            let addrStr = "\(dev.network).\(dev.node)"
            let subtitle = capsLabel.isEmpty ? addrStr : "\(addrStr), \(capsLabel)"
            let nodeID = "dev:\(dev.parentID):\(dev.network).\(dev.node)"
            let identity = VintageHardwareHostIdentity(
                macAddress: dev.macAddress,
                appleTalkAddress: addrStr,
                hostname: dev.bestTitle,
                nodeID: nodeID
            )
            let overrideIcon = VintageHardwareIconOverrideStore.resolveOverride(
                for: identity,
                in: input.hardwareIconOverrides
            )

            let icon = Self.resolveDeviceIcon(
                capabilities: dev.capabilities,
                fabric: dev.fabric,
                osVersionBCD: dev.osVersionBCD,
                osVersion: dev.osVersion,
                machineType: dev.machineType,
                afpVersions: dev.afpVersions,
                rawServiceNames: dev.rawServiceNames,
                displayName: dev.bestTitle,
                gestaltMachineID: dev.gestaltMachineID,
                papProduct: dev.papProduct,
                manualOverride: overrideIcon
            )

            let nodeObj = NetworkMapNode(
                id: nodeID,
                kind: dev.isRemote ? .remoteDevice : .localDevice,
                fabric: dev.fabric,
                icon: icon,
                title: dev.bestTitle,
                subtitle: subtitle,
                zone: dev.zone,
                appleTalkAddress: addrStr,
                appleTalkNetwork: dev.network,
                appleTalkNode: dev.node,
                interfaceName: dev.interfaceName,
                macIPAddress: dev.macIPAddress,
                hopCount: dev.hopCount,
                osVersionBCD: dev.osVersionBCD,
                osVersion: dev.osVersion,
                machineType: dev.machineType,
                macAddress: dev.macAddress,
                gestaltMachineID: dev.gestaltMachineID,
                papProduct: dev.papProduct,
                isManualIconOverride: overrideIcon != nil,
                afpVersions: dev.afpVersions,
                supportedUAMs: dev.supportedUAMs,
                services: sortedCaps,
                rawServiceNames: dev.rawServiceNames,
                gameLobbies: dev.gameLobbies.sorted { a, b in
                    if a.gameTitle != b.gameTitle { return a.gameTitle < b.gameTitle }
                    return a.id < b.id
                },
                gameLatency: dev.gameLatency,
                parentID: dev.parentID,
                isOnline: true,
                packetCounter: dev.peerPacketCounter &+ dev.leasePacketCounter,
                rxPacketCounter: dev.rxPacketCounter,
                txPacketCounter: dev.txPacketCounter,
                afpServerID: dev.afpServerID,
                afpTransportKind: dev.afpServerID != nil ? "nbp" : nil,
                printerID: dev.printerID,
                chatRoomID: dev.chatRoomID,
                remoteControlHostID: dev.remoteControlHostID
            )

            if dev.isRemote {
                remoteDeviceNodes.append(nodeObj)
            } else {
                localDeviceNodes.append(nodeObj)
            }
        }

        // Sort device lists deterministically
        localDeviceNodes.sort { a, b in
            if a.parentID != b.parentID { return (a.parentID ?? "") < (b.parentID ?? "") }
            let cmp = a.title.localizedCaseInsensitiveCompare(b.title)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return a.id < b.id
        }
        remoteDeviceNodes.sort { a, b in
            if a.parentID != b.parentID { return (a.parentID ?? "") < (b.parentID ?? "") }
            let cmp = a.title.localizedCaseInsensitiveCompare(b.title)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return a.id < b.id
        }

        let allRouters = activeRouterGateways + dynamicRouterGateways.values.sorted { $0.id < $1.id }
        let groupsTunnels = allRouters.filter(\.isAURP).count >= Self.groupingThreshold

        /// The port whose network a router is attached to. `nil` for a tunnel, and for a port the map doesn't have.
        func attachedPortID(of router: NetworkMapRouterGatewayInput) -> String? {
            guard !router.isAURP else { return nil }
            let interface = router.interfaceName.lowercased()
            return portInputByInterface[interface]?.id
                ?? synthesizedLocalPorts.values.first { $0.interfaceName.lowercased() == interface }?.id
        }
        let routerCountByPort = Dictionary(
            allRouters.compactMap(attachedPortID).map { ($0, 1) }, uniquingKeysWith: +
        )

        /// Put a device that was found behind a router below `parentID`.
        func addDevice(_ device: NetworkMapNode, below parentID: String, extraPackets: UInt64) {
            var device = device
            device.parentID = parentID
            nodes.append(device)
            edges.append(NetworkMapEdge(
                id: "edge:\(parentID)->\(device.id)",
                fromNodeID: parentID,
                toNodeID: device.id,
                fabric: .router,
                isTrunk: false,
                style: .solid,
                packetCounter: device.packetCounter &+ extraPackets
            ))
        }

        /// Add a node for each zone below `parentID`, with its devices below it. Devices without a zone go
        /// directly below `parentID`.
        func addZones(_ names: [String], of devices: [NetworkMapNode], below parentID: String) {
            var devicesByZone = Dictionary(grouping: devices) { Self.zoneKey($0.zone) }
            for name in names {
                let members = devicesByZone.removeValue(forKey: Self.zoneKey(name)) ?? []
                let zoneID = "zone:\(parentID):\(Self.zoneKey(name))"
                addDevice(NetworkMapNode(
                    id: zoneID,
                    kind: .zone,
                    fabric: .router,
                    icon: .zone,
                    title: name,
                    subtitle: members.isEmpty && !input.searchedZones.contains(Self.zoneKey(name))
                        ? "" : Self.count(members.count, "device"),
                    zone: name,
                    packetCounter: members.reduce(UInt64(0)) { $0 &+ $1.packetCounter }
                ), below: parentID, extraPackets: 0)
                for device in members {
                    addDevice(device, below: zoneID, extraPackets: 0)
                }
            }
            for device in devices where devicesByZone[Self.zoneKey(device.zone)] != nil {
                addDevice(device, below: parentID, extraPackets: 0)
            }
        }

        // 4. Level 2 Local Ports — strictly active-only & populated (hide inactive/empty ports!)
        let populatedPortIDs = Set(localDeviceNodes.compactMap(\.parentID)).union(routerCountByPort.keys)
        var activeLocalPorts: [NetworkMapPortInput] = []
        for port in activeConfiguredLocalPorts where populatedPortIDs.contains(port.id) {
            activeLocalPorts.append(port)
        }
        for (pid, synth) in synthesizedLocalPorts where synth.isActive && populatedPortIDs.contains(pid) {
            if !activeLocalPorts.contains(where: { $0.id == pid }) {
                activeLocalPorts.append(synth)
            }
        }

        activeLocalPorts.sort { a, b in
            if a.fabric.sortRank != b.fabric.sortRank { return a.fabric.sortRank < b.fabric.sortRank }
            return a.interfaceName.localizedCaseInsensitiveCompare(b.interfaceName) == .orderedAscending
        }

        // Count simultaneous active ports per fabric so clean labels only disambiguate when 2+ exist!
        let etherTalkPortCount = activeLocalPorts.filter { $0.fabric == .etherTalk }.count
        let localTalkPortCount = activeLocalPorts.filter { $0.fabric == .localTalk }.count

        for port in activeLocalPorts {
            activeFabricsSet.insert(port.fabric)
            let childDevices = localDeviceNodes.filter { $0.parentID == port.id }

            // Clean gateway labels per spec:
            // - `EtherTalk` (only append `(en0)` / interface name when 2+ active EtherTalk interfaces exist!)
            // - `LocalTalk` (clean unless 2+ active LocalTalk ports exist)
            // - `TCP/IP` (no `, Bonjour` suffix)
            let cleanTitle: String
            switch port.fabric {
            case .etherTalk:
                if etherTalkPortCount >= 2 && !port.interfaceName.isEmpty {
                    cleanTitle = "EtherTalk (\(port.interfaceName))"
                } else {
                    cleanTitle = "EtherTalk"
                }
            case .localTalk:
                if localTalkPortCount >= 2 {
                    cleanTitle = port.label
                } else {
                    cleanTitle = "LocalTalk"
                }
            case .tcpIP:
                cleanTitle = "TCP/IP"
            default:
                cleanTitle = port.label
            }

            let countWord = childDevices.isEmpty
                ? Self.count(routerCountByPort[port.id] ?? 0, "router")
                : Self.count(childDevices.count, "device")
            let portSub: String
            if let summary = port.networkSummary, !summary.isEmpty {
                portSub = port.interfaceName.isEmpty ? "\(summary), \(countWord)" : "\(port.interfaceName), \(summary)"
            } else if !port.interfaceName.isEmpty && port.fabric != .tcpIP {
                portSub = "\(port.interfaceName), \(countWord)"
            } else {
                portSub = countWord
            }

            let icon: NetworkMapIconKind = switch port.fabric {
            case .localTalk: .localTalkPort
            case .tcpIP: .tcpIPPort
            default: .etherTalkPort
            }
            let portNode = NetworkMapNode(
                id: port.id,
                kind: .localPort,
                fabric: port.fabric,
                icon: icon,
                title: cleanTitle,
                subtitle: portSub,
                interfaceName: port.interfaceName,
                connectionStateLabel: "Active",
                parentID: Self.hubNodeID,
                isOnline: true,
                packetCounter: port.packetCounter,
                rxPacketCounter: port.rxPacketCounter,
                txPacketCounter: port.txPacketCounter
            )
            nodes.append(portNode)
            edges.append(NetworkMapEdge(
                id: "edge:\(Self.hubNodeID)->\(port.id)",
                fromNodeID: Self.hubNodeID,
                toNodeID: port.id,
                fabric: port.fabric,
                isTrunk: true,
                style: .solid,
                packetCounter: port.packetCounter
            ))

            for dev in childDevices {
                nodes.append(dev)
                edges.append(NetworkMapEdge(
                    id: "edge:\(port.id)->\(dev.id)",
                    fromNodeID: port.id,
                    toNodeID: dev.id,
                    fabric: dev.fabric,
                    isTrunk: false,
                    style: .solid,
                    packetCounter: dev.packetCounter &+ port.packetCounter
                ))
            }
        }

        // 5. Level 2 Active Connected P2P WebRTC Peers (strictly no wrapper layer, no offline peers!)
        for peer in activeP2PPeers {
            activeFabricsSet.insert(.p2p)
            let peerNodeID = "p2p:\(peer.peerID)"
            if !peer.zoneName.isEmpty && peer.zoneName != "*" {
                zonesSet.insert(peer.zoneName)
            }
            for rz in peer.remoteZones where !rz.isEmpty && rz != "*" {
                zonesSet.insert(rz)
            }
            let peerSub: String = {
                if !peer.stateLabel.isEmpty {
                    return peer.stateLabel
                }
                let mode = peer.isRelayed ? "Relayed" : "Direct"
                if let ms = peer.latencyMs {
                    return "\(mode), \(ms) ms"
                }
                return mode
            }()

            let peerATAddr: String? = {
                if let net = peer.hostedAppleTalkNetwork, let nd = peer.hostedAppleTalkNode {
                    return "\(net).\(nd)"
                }
                return nil
            }()
            let peerNode = NetworkMapNode(
                id: peerNodeID,
                kind: .p2pPeer,
                fabric: .p2p,
                icon: .p2pPeer,
                title: peer.displayName,
                subtitle: peerSub,
                zone: peer.zoneName.isEmpty ? "*" : peer.zoneName,
                appleTalkAddress: peerATAddr,
                appleTalkNetwork: peer.hostedAppleTalkNetwork,
                appleTalkNode: peer.hostedAppleTalkNode,
                interfaceName: peer.hostedInterfaceName ?? "p2p:\(peer.peerID)",
                latencyMs: peer.latencyMs,
                isRelayed: peer.isRelayed,
                connectionStateLabel: peerSub,
                services: peer.hostedServices,
                rawServiceNames: peer.hostedServices.map(\.displayName),
                parentID: Self.hubNodeID,
                isOnline: true,
                packetCounter: peer.packetCounter,
                afpServerID: peer.hostedAFPServerID,
                printerID: peer.hostedPrinterID,
                p2pPeerID: peer.peerID
            )
            nodes.append(peerNode)
            // Top trunk stub entering a P2P peer is dotted for Relayed TURN peers and dashed for Direct P2P!
            edges.append(NetworkMapEdge(
                id: "edge:\(Self.hubNodeID)->\(peerNodeID)",
                fromNodeID: Self.hubNodeID,
                toNodeID: peerNodeID,
                fabric: .p2p,
                isTrunk: true,
                style: peer.isRelayed ? .dotted : .dashed,
                packetCounter: peer.packetCounter
            ))

            let peerDevices = remoteDeviceNodes.filter { $0.parentID == peerNodeID }
            if !peerDevices.isEmpty {
                for dev in peerDevices {
                    nodes.append(dev)
                    edges.append(NetworkMapEdge(
                        id: "edge:\(peerNodeID)->\(dev.id)",
                        fromNodeID: peerNodeID,
                        toNodeID: dev.id,
                        fabric: .p2p,
                        isTrunk: false,
                        style: .solid,
                        packetCounter: dev.packetCounter &+ peer.packetCounter
                    ))
                }
            } else if peer.hostedServices.isEmpty && !peer.remoteZones.isEmpty {
                for rz in Self.distinctZones(peer.remoteZones) {
                    let rzID = "remzone:\(peerNodeID):\(Self.zoneKey(rz))"
                    let rzNode = NetworkMapNode(
                        id: rzID,
                        kind: .remoteDevice,
                        fabric: .p2p,
                        icon: .macSystem7,
                        title: rz,
                        subtitle: "Remote Zone, P2P",
                        zone: rz,
                        parentID: peerNodeID,
                        isOnline: true,
                        packetCounter: peer.packetCounter,
                        p2pPeerID: peer.peerID
                    )
                    nodes.append(rzNode)
                    edges.append(NetworkMapEdge(
                        id: "edge:\(peerNodeID)->\(rzID)",
                        fromNodeID: peerNodeID,
                        toNodeID: rzID,
                        fabric: .p2p,
                        isTrunk: false,
                        style: .solid,
                        packetCounter: peer.packetCounter
                    ))
                }
            }
        }

        // 6. AURP tunnels, and routers found by RTMP
        if groupsTunnels {
            activeFabricsSet.insert(.router)
            let tunnels = allRouters.filter(\.isAURP)
            let name = input.tunnelGroupName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let tunnelDevices = remoteDeviceNodes.filter { device in
                tunnels.contains { device.parentID == "router:\($0.id)" }
            }
            let packets = tunnels.reduce(UInt64(0)) { $0 &+ $1.packetCounter }
            let zoneNames = Self.zoneNames(of: tunnels, and: tunnelDevices)
            zonesSet.formUnion(zoneNames)
            nodes.append(NetworkMapNode(
                id: Self.tunnelGroupNodeID,
                kind: .tunnelGroup,
                fabric: .router,
                icon: .tunnelGroup,
                title: name.isEmpty ? Self.defaultTunnelGroupName : name,
                // Not "0 devices" before all zones have been searched.
                subtitle: Self.count(zoneNames.count, "zone")
                    + (tunnelDevices.isEmpty && !input.searchedZones.isSuperset(of: zoneNames.map(Self.zoneKey))
                        ? "" : ", " + Self.count(tunnelDevices.count, "device")),
                connectionStateLabel: Self.count(tunnels.count, "tunnel"),
                parentID: Self.hubNodeID,
                tunnelNames: tunnels.map(\.label),
                packetCounter: packets
            ))
            edges.append(NetworkMapEdge(
                id: "edge:\(Self.hubNodeID)->\(Self.tunnelGroupNodeID)",
                fromNodeID: Self.hubNodeID,
                toNodeID: Self.tunnelGroupNodeID,
                fabric: .router,
                isTrunk: true,
                style: .dashed,
                packetCounter: packets
            ))
            addZones(zoneNames, of: tunnelDevices, below: Self.tunnelGroupNodeID)
        }

        for router in allRouters where !(groupsTunnels && router.isAURP) {
            activeFabricsSet.insert(.router)
            let gwNodeID = "router:\(router.id)"
            for rz in router.zones where !rz.isEmpty && rz != "*" {
                zonesSet.insert(rz)
            }
            let hopText = Self.count(router.hopCount, "hop")
            let rangeText: String = {
                guard let first = router.networkRanges.first else { return "" }
                return first.start == first.end ? "Net \(first.start)" : "Net \(first.start)–\(first.end)"
            }()
            let gwSub: String
            if router.isAURP {
                gwSub = rangeText.isEmpty ? "AURP, \(hopText)" : "AURP, \(hopText), \(rangeText)"
            } else {
                gwSub = rangeText.isEmpty ? "RTMP, \(hopText)" : "\(hopText), \(rangeText)"
            }
            let parentID = attachedPortID(of: router) ?? Self.hubNodeID

            nodes.append(NetworkMapNode(
                id: gwNodeID,
                kind: .routerGateway,
                fabric: .router,
                icon: .routerGateway,
                title: router.label,
                subtitle: gwSub,
                zone: router.zones.first ?? "*",
                appleTalkAddress: router.nextHopAddress,
                interfaceName: router.interfaceName,
                hopCount: router.hopCount,
                connectionStateLabel: gwSub,
                parentID: parentID,
                isOnline: true,
                packetCounter: router.packetCounter,
                routerPortID: router.portID
            ))
            // Remote/tunneled AURP router trunk stub is dashed; local non-tunneled RTMP router stays solid!
            edges.append(NetworkMapEdge(
                id: "edge:\(parentID)->\(gwNodeID)",
                fromNodeID: parentID,
                toNodeID: gwNodeID,
                fabric: .router,
                isTrunk: parentID == Self.hubNodeID,
                style: router.isAURP ? .dashed : .solid,
                packetCounter: router.packetCounter
            ))

            let gwDevices = remoteDeviceNodes.filter { $0.parentID == gwNodeID }
            let zoneNames = Self.zoneNames(of: [router], and: gwDevices)
            if !router.isAURP && zoneNames.count >= Self.groupingThreshold {
                addZones(zoneNames, of: gwDevices, below: gwNodeID)
            } else if !gwDevices.isEmpty {
                for dev in gwDevices {
                    addDevice(dev, below: gwNodeID, extraPackets: router.packetCounter)
                }
            } else {
                for rz in zoneNames {
                    addDevice(NetworkMapNode(
                        id: "remzone:\(gwNodeID):\(Self.zoneKey(rz))",
                        kind: .remoteDevice,
                        fabric: .router,
                        icon: .macSystem7,
                        title: rz,
                        subtitle: rangeText.isEmpty ? "\(hopText), Zone" : "\(rangeText), \(hopText)",
                        zone: rz,
                        hopCount: router.hopCount,
                        isOnline: true,
                        packetCounter: router.packetCounter,
                        routerPortID: router.portID
                    ), below: gwNodeID, extraPackets: 0)
                }
            }
        }

        // 7. Level 2 ARAP Dial-In Gateway + Level 3 Active Connected ARAP / PPP Clients
        let activeARAP = input.arapClients
            .filter(\.isConnected)
            .sorted { $0.label.localizedCaseInsensitiveCompare($1.label) == .orderedAscending }
        if !activeARAP.isEmpty {
            activeFabricsSet.insert(.arap)
            let arapTotalPackets = activeARAP.reduce(UInt64(0)) { $0 &+ $1.packetCounter }
            let arapGw = NetworkMapNode(
                id: Self.arapGatewayNodeID,
                kind: .arapGateway,
                fabric: .arap,
                icon: .arapClient,
                title: "ARAP Dial-In",
                subtitle: activeARAP.count == 1 ? "1 active client" : "\(activeARAP.count) active clients",
                zone: activeARAP.first?.zone ?? "*",
                connectionStateLabel: "\(activeARAP.count) active",
                parentID: Self.hubNodeID,
                isOnline: true,
                packetCounter: arapTotalPackets
            )
            nodes.append(arapGw)
            // Dial-in link between Hub and ARAP Dial-In gateway uses a dashed trunk stub.
            edges.append(NetworkMapEdge(
                id: "edge:\(Self.hubNodeID)->\(Self.arapGatewayNodeID)",
                fromNodeID: Self.hubNodeID,
                toNodeID: Self.arapGatewayNodeID,
                fabric: .arap,
                isTrunk: true,
                style: .dashed,
                packetCounter: arapTotalPackets
            ))

            for client in activeARAP {
                if !client.zone.isEmpty && client.zone != "*" {
                    zonesSet.insert(client.zone)
                }
                let clientNodeID = "arap:\(client.id)"
                let subParts = [client.addressDisplay, client.protocolLabel].filter { !$0.isEmpty && $0 != "—" }
                let clientCaps: [NetworkMapServiceCapability] = client.protocolLabel.uppercased().contains("PPP")
                    ? [.macIP]
                    : [.afp]
                let clientATAddr = client.network.flatMap { n in client.node.map { "\(n).\($0)" } }
                let clientIdentity = VintageHardwareHostIdentity(
                    appleTalkAddress: clientATAddr,
                    hostname: client.label,
                    nodeID: clientNodeID
                )
                let clientOverride = VintageHardwareIconOverrideStore.resolveOverride(
                    for: clientIdentity,
                    in: input.hardwareIconOverrides
                )
                let clientIcon = clientOverride?.networkMapIconKind
                    ?? VintageHardwareIconCatalog.hardwareIcon(forModelOrHostName: client.label)?.networkMapIconKind
                    ?? .arapClient
                let clientNode = NetworkMapNode(
                    id: clientNodeID,
                    kind: .arapClient,
                    fabric: .arap,
                    icon: clientIcon,
                    title: client.label,
                    subtitle: subParts.isEmpty ? "Dial-In Client" : subParts.joined(separator: ", "),
                    zone: client.zone,
                    appleTalkAddress: clientATAddr,
                    appleTalkNetwork: client.network,
                    appleTalkNode: client.node,
                    connectionStateLabel: client.protocolLabel,
                    isManualIconOverride: clientOverride != nil,
                    services: clientCaps,
                    rawServiceNames: [client.protocolLabel],
                    parentID: Self.arapGatewayNodeID,
                    isOnline: true,
                    packetCounter: client.packetCounter,
                    arapClientID: client.id
                )
                nodes.append(clientNode)
                edges.append(NetworkMapEdge(
                    id: "edge:\(Self.arapGatewayNodeID)->\(clientNodeID)",
                    fromNodeID: Self.arapGatewayNodeID,
                    toNodeID: clientNodeID,
                    fabric: .arap,
                    isTrunk: false,
                    style: .solid,
                    packetCounter: client.packetCounter
                ))
            }
        }

        let orderedFabrics = activeFabricsSet.sorted { $0.sortRank < $1.sortRank }
        let orderedZones = Self.distinctZones(Array(zonesSet)).sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        let discoveredDeviceCount = nodes.filter { $0.kind.isDevice }.count

        // 8. Resolve observed third-party bus and cross-fabric routed AppleTalk flows onto
        //    rendered node IDs (preferring exact `(network, node)` + interface match, with
        //    network `0` wildcard fallback for non-extended LocalTalk/LToUDP links).
        let resolvedPeerFlows = resolvePeerFlows(input.peerFlows, against: nodes)
        setOpenState(of: &nodes, chosen: input.openNodes)

        return NetworkMapSnapshot(
            hub: hubNode,
            nodes: nodes,
            edges: edges,
            activeFabrics: orderedFabrics,
            zones: orderedZones,
            deviceCount: discoveredDeviceCount,
            zoneCount: orderedZones.count,
            peerFlows: resolvedPeerFlows
        )
    }

    /// From this many AURP tunnels on, one node holds them all, and from this many zones on, the devices behind a
    /// router are grouped by zone.
    static let groupingThreshold = 3

    private static func count(_ count: Int, _ noun: String) -> String {
        count == 1 ? "1 \(noun)" : "\(count) \(noun)s"
    }

    /// The zones behind `routers`, including the ones that only their devices name.
    private static func zoneNames(
        of routers: [NetworkMapRouterGatewayInput], and devices: [NetworkMapNode]
    ) -> [String] {
        let names = distinctZones((routers.flatMap(\.zones) + devices.map(\.zone)).filter { !$0.isEmpty && $0 != "*" })
        return names.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    /// Mark the nodes that can be closed: the tunnels' item, zones, and routers on a local network, if anything is
    /// below them.
    private static func setOpenState(of nodes: inout [NetworkMapNode], chosen: [String: Bool]) {
        let parents = Set(nodes.compactMap(\.parentID))
        for index in nodes.indices where parents.contains(nodes[index].id) {
            let node = nodes[index]
            switch node.kind {
            case .tunnelGroup, .zone:
                nodes[index].isOpen = chosen[node.id] ?? false
            case .routerGateway where node.parentID != hubNodeID:
                nodes[index].isOpen = chosen[node.id] ?? true
            default:
                break
            }
        }
    }

    /// Resolves raw AppleTalk `(srcNet, srcNode) -> (dstNet, dstNode)` flow counters onto
    /// distinct rendered node IDs in `nodes`, merging wildcard network `0` and exact counts.
    private static func resolvePeerFlows(
        _ rawFlows: [NetworkMapPeerFlowInput],
        against nodes: [NetworkMapNode]
    ) -> [NetworkMapResolvedPeerFlow] {
        guard !rawFlows.isEmpty else { return [] }

        // Candidate addressable endpoints: Level-3 devices first, plus P2P peers hosting services.
        let addressableNodes = nodes.filter { node in
            node.id != Self.hubNodeID
                && node.appleTalkNetwork != nil
                && node.appleTalkNode != nil
                && (node.kind.isDevice || node.kind == .p2pPeer)
        }
        guard addressableNodes.count >= 2 else { return [] }

        func normalizedInterface(_ raw: String?) -> String? {
            guard let raw else { return nil }
            var slice = raw[...]
            while let first = slice.first, first.isWhitespace || first.isNewline {
                slice = slice.dropFirst()
            }
            while let last = slice.last, last.isWhitespace || last.isNewline {
                slice = slice.dropLast()
            }
            let lower = String(slice).lowercased()
            return lower.isEmpty ? nil : lower
        }

        func resolveEndpoint(network: UInt16, nodeID: UInt8, interfaceHint: String?) -> NetworkMapNode? {
            guard nodeID != 0 && nodeID != 0xFF else { return nil }
            // 1. Exact (network, node) match, preferring matching interface when specified
            let exactMatches = addressableNodes.filter {
                $0.appleTalkNetwork == network && $0.appleTalkNode == nodeID
            }
            if let iface = interfaceHint,
               let ifaceExact = exactMatches.first(where: { normalizedInterface($0.interfaceName) == iface }) {
                return ifaceExact
            }
            if let firstExact = exactMatches.first {
                return firstExact
            }

            // 2. Wildcard network 0 fallback (Inside AppleTalk Ch. 4 p. 4-8: net 0 = "this network"
            //    on unseeded / non-extended LocalTalk links). Match same node on the hinted interface,
            //    or uniquely across nodes whose network is 0.
            let nodeMatches = addressableNodes.filter { $0.appleTalkNode == nodeID }
            guard !nodeMatches.isEmpty else { return nil }
            if let iface = interfaceHint {
                let onIface = nodeMatches.filter { normalizedInterface($0.interfaceName) == iface }
                if onIface.count == 1, network == 0 || onIface[0].appleTalkNetwork == 0 {
                    return onIface[0]
                }
            }
            if network == 0, nodeMatches.count == 1 {
                return nodeMatches[0]
            }
            if network != 0 {
                let wildcardNodes = nodeMatches.filter { $0.appleTalkNetwork == 0 }
                if wildcardNodes.count == 1 {
                    return wildcardNodes[0]
                }
            }
            return nil
        }

        var aggregated: [String: (src: NetworkMapNode, dst: NetworkMapNode, count: UInt64)] = [:]
        for flow in rawFlows where flow.packetCounter > 0 {
            let ifaceHint = normalizedInterface(flow.interfaceName)
            guard let srcNode = resolveEndpoint(network: flow.sourceNetwork, nodeID: flow.sourceNode, interfaceHint: ifaceHint),
                  let dstNode = resolveEndpoint(network: flow.destinationNetwork, nodeID: flow.destinationNode, interfaceHint: ifaceHint),
                  srcNode.id != dstNode.id else {
                continue
            }
            let key = "\(srcNode.id)->\(dstNode.id)"
            if var existing = aggregated[key] {
                existing.count &+= flow.packetCounter
                aggregated[key] = existing
            } else {
                aggregated[key] = (srcNode, dstNode, flow.packetCounter)
            }
        }

        return aggregated.values
            .map { entry in
                NetworkMapResolvedPeerFlow(
                    sourceNodeID: entry.src.id,
                    destinationNodeID: entry.dst.id,
                    fabric: entry.src.fabric,
                    packetCounter: entry.count
                )
            }
            .sorted { $0.id < $1.id }
    }
}
