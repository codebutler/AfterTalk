// NetworkMapModel.swift
// AfterTalkClient
//
// Pure-Swift live topology model and centered orthogonal bus layout engine for
// AfterTalk's interactive Network Map (zero SwiftImGui / UI dependencies).
//
// Spatial architecture (Centered Orthogonal Bus — Radial Hub + Orthogonal Tree):
// - Center (0, 0): AfterTalk ("This Mac") hub with active service summary
// - Left side: Local fabric ports (EtherTalk, TashTalk USB, LToUDP, TCP/IP)
//   branching strictly horizontally/vertically to deduplicated local devices
//   (AFP servers, PAP printers, ANA/Timbuktu/PPC workstations) with MacIP IPv4
//   lease badges attached to matching AppleTalk nodes
// - Right side: Remote gateways (P2P WebRTC peers, RTMP multi-hop routers,
//   AURP tunnels) branching strictly horizontally/vertically to remote devices
//   and zones reachable through them
// - Bottom center: Active ARAP / PPP Dial-In clients hanging straight down
//   from the center hub on orthogonal dashed green lines
//
// Invariants enforced by `NetworkMapLayoutEngine`:
// 1. Every polyline segment in every edge is strictly horizontal or vertical
//    (`abs(p1.x - p2.x) < 0.001 || abs(p1.y - p2.y) < 0.001`) — ZERO diagonals.
// 2. No two node bounding boxes ever overlap for any topology size (0 to 40+ nodes).
// 3. Only active or populated fabrics appear (no empty ghost branches).

public import Foundation

// MARK: - Persisted Main Window View Mode

/// Active body view inside the expanded main AfterTalk window.
public enum MainWindowViewMode: String, CaseIterable, Codable, Sendable, Hashable {
    case map
    case chooser

    /// `UserDefaults` key storing the persisted main window view mode.
    public static let userDefaultsKey = "AfterTalkGUI.MainWindowViewMode.v1"

    /// Concise segment label shown in the bottom-left `Map | Chooser` Platinum toggle.
    public var segmentLabel: String {
        switch self {
        case .map: return "Map"
        case .chooser: return "Chooser"
        }
    }

    /// Loads the persisted view mode from `UserDefaults`, defaulting to `.map`.
    public static func load(from defaults: UserDefaults = .standard) -> MainWindowViewMode {
        guard let raw = defaults.string(forKey: userDefaultsKey),
              let mode = MainWindowViewMode(rawValue: raw) else {
            return .map
        }
        return mode
    }

    /// Persists the active view mode to `UserDefaults`.
    public static func save(
        _ mode: MainWindowViewMode,
        to defaults: UserDefaults = .standard
    ) {
        defaults.set(mode.rawValue, forKey: userDefaultsKey)
    }
}

// MARK: - Fabrics, Icons, Capabilities & Node Kinds

/// Color-coded transport fabric represented on the Network Map.
public enum NetworkMapFabric: String, CaseIterable, Codable, Sendable, Hashable {
    case etherTalk
    case localTalk
    case tcpIP
    case p2p
    case router
    case arap

    /// Human-readable fabric name for the inspector and tooltips.
    public var displayName: String {
        switch self {
        case .etherTalk: return "EtherTalk"
        case .localTalk: return "LocalTalk"
        case .tcpIP: return "TCP/IP"
        case .p2p: return "P2P WebRTC"
        case .router: return "Router / AURP"
        case .arap: return "ARAP Dial-In"
        }
    }

    /// Compact label used in the floating bottom-left canvas legend chip.
    public var legendLabel: String {
        switch self {
        case .etherTalk: return "EtherTalk"
        case .localTalk: return "LocalTalk"
        case .tcpIP: return "TCP/IP"
        case .p2p: return "P2P"
        case .router: return "Router/AURP"
        case .arap: return "Dial-In"
        }
    }

    /// Whether connector lines for this fabric render as dashed strokes.
    public var isDashed: Bool {
        switch self {
        case .p2p, .arap: return true
        case .etherTalk, .localTalk, .tcpIP, .router: return false
        }
    }

    /// Canonical ordering for legend chips and port sorting.
    public var sortRank: Int {
        switch self {
        case .etherTalk: return 0
        case .localTalk: return 1
        case .tcpIP: return 2
        case .p2p: return 3
        case .router: return 4
        case .arap: return 5
        }
    }
}

/// Semantic icon asset role mapped onto `SystemIconTextures.shared` in the GUI.
public enum NetworkMapIconKind: String, Codable, Sendable, Hashable {
    case aftertalk
    case etherTalkPort
    case localTalkPort
    case tcpIPPort
    case p2pPeer
    case routerGateway
    case arapClient
    case fileServer
    case printer
    case remoteControl
    case workstation
}

/// Normalized service capability badges merged onto a single deduplicated device card.
public enum NetworkMapServiceCapability: String, CaseIterable, Codable, Sendable, Hashable {
    case afp
    case pap
    case ana
    case timbuktu
    case ppc
    case time
    case macIP
    case workstation
    case other

    /// Concise badge token used in card subtitles (e.g. `"65280.128 · AFP, ANA"`).
    public var shortLabel: String {
        switch self {
        case .afp: return "AFP"
        case .pap: return "PAP"
        case .ana: return "ANA"
        case .timbuktu: return "Timbuktu"
        case .ppc: return "PPC"
        case .time: return "Time"
        case .macIP: return "MacIP"
        case .workstation: return "Mac"
        case .other: return "NBP"
        }
    }

    /// Sort priority so primary interactive services lead in card summaries.
    public var sortRank: Int {
        switch self {
        case .afp: return 0
        case .pap: return 1
        case .ana: return 2
        case .timbuktu: return 3
        case .ppc: return 4
        case .time: return 5
        case .macIP: return 6
        case .workstation: return 7
        case .other: return 8
        }
    }
}

/// Topological placement category of a Network Map node.
public enum NetworkMapNodeKind: String, Codable, Sendable, Hashable {
    case hub
    case localPort
    case localDevice
    case p2pPeer
    case routerGateway
    case remoteDevice
    case arapClient
}

// MARK: - Core Topology Graph Types

/// A single interactive card on the Network Map.
public struct NetworkMapNode: Identifiable, Equatable, Sendable, Codable {
    public let id: String
    public let kind: NetworkMapNodeKind
    public let fabric: NetworkMapFabric
    public let icon: NetworkMapIconKind
    public let title: String
    public let subtitle: String
    public let zone: String
    public let appleTalkAddress: String?
    public let appleTalkNetwork: UInt16?
    public let appleTalkNode: UInt8?
    public let interfaceName: String?
    public let tcpHost: String?
    public let tcpPort: UInt16?
    public let macIPAddress: String?
    public let hopCount: Int?
    public let latencyMs: Int?
    public let connectionStateLabel: String?
    public let services: [NetworkMapServiceCapability]
    public let rawServiceNames: [String]
    public let parentID: String?
    public let isOnline: Bool
    public let packetCounter: UInt64

    // Linked source identifiers for 1-click GUI actions
    public let afpServerID: String?
    public let afpTransportKind: String?
    public let printerID: String?
    public let remoteControlHostID: String?
    public let p2pPeerID: String?
    public let routerPortID: String?
    public let arapClientID: String?

    public init(
        id: String,
        kind: NetworkMapNodeKind,
        fabric: NetworkMapFabric,
        icon: NetworkMapIconKind,
        title: String,
        subtitle: String,
        zone: String = "*",
        appleTalkAddress: String? = nil,
        appleTalkNetwork: UInt16? = nil,
        appleTalkNode: UInt8? = nil,
        interfaceName: String? = nil,
        tcpHost: String? = nil,
        tcpPort: UInt16? = nil,
        macIPAddress: String? = nil,
        hopCount: Int? = nil,
        latencyMs: Int? = nil,
        connectionStateLabel: String? = nil,
        services: [NetworkMapServiceCapability] = [],
        rawServiceNames: [String] = [],
        parentID: String? = nil,
        isOnline: Bool = true,
        packetCounter: UInt64 = 0,
        afpServerID: String? = nil,
        afpTransportKind: String? = nil,
        printerID: String? = nil,
        remoteControlHostID: String? = nil,
        p2pPeerID: String? = nil,
        routerPortID: String? = nil,
        arapClientID: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.fabric = fabric
        self.icon = icon
        self.title = title
        self.subtitle = subtitle
        self.zone = zone
        self.appleTalkAddress = appleTalkAddress
        self.appleTalkNetwork = appleTalkNetwork
        self.appleTalkNode = appleTalkNode
        self.interfaceName = interfaceName
        self.tcpHost = tcpHost
        self.tcpPort = tcpPort
        self.macIPAddress = macIPAddress
        self.hopCount = hopCount
        self.latencyMs = latencyMs
        self.connectionStateLabel = connectionStateLabel
        self.services = services
        self.rawServiceNames = rawServiceNames
        self.parentID = parentID
        self.isOnline = isOnline
        self.packetCounter = packetCounter
        self.afpServerID = afpServerID
        self.afpTransportKind = afpTransportKind
        self.printerID = printerID
        self.remoteControlHostID = remoteControlHostID
        self.p2pPeerID = p2pPeerID
        self.routerPortID = routerPortID
        self.arapClientID = arapClientID
    }

    public var supportsAFP: Bool {
        afpServerID != nil || services.contains(.afp)
    }

    public var supportsPrinting: Bool {
        printerID != nil || services.contains(.pap)
    }

    public var supportsRemoteControl: Bool {
        remoteControlHostID != nil || services.contains(.ana) || services.contains(.timbuktu)
    }

    public var supportsPing: Bool {
        appleTalkNetwork != nil && appleTalkNode != nil
    }
}

/// Directed logical link between two nodes in `NetworkMapSnapshot`.
public struct NetworkMapEdge: Identifiable, Equatable, Sendable, Codable {
    public let id: String
    public let fromNodeID: String
    public let toNodeID: String
    public let fabric: NetworkMapFabric
    public let isDashed: Bool
    public let packetCounter: UInt64

    public init(
        id: String,
        fromNodeID: String,
        toNodeID: String,
        fabric: NetworkMapFabric,
        isDashed: Bool? = nil,
        packetCounter: UInt64 = 0
    ) {
        self.id = id
        self.fromNodeID = fromNodeID
        self.toNodeID = toNodeID
        self.fabric = fabric
        self.isDashed = isDashed ?? fabric.isDashed
        self.packetCounter = packetCounter
    }
}

/// Complete live topology snapshot assembled from all AfterTalk transports and services.
public struct NetworkMapSnapshot: Equatable, Sendable, Codable {
    public static let hubNodeID = "hub:aftertalk"

    public let hub: NetworkMapNode
    public let nodes: [NetworkMapNode]
    public let edges: [NetworkMapEdge]
    public let activeFabrics: [NetworkMapFabric]
    public let zones: [String]
    public let deviceCount: Int
    public let zoneCount: Int

    public init(
        hub: NetworkMapNode,
        nodes: [NetworkMapNode],
        edges: [NetworkMapEdge],
        activeFabrics: [NetworkMapFabric],
        zones: [String],
        deviceCount: Int,
        zoneCount: Int
    ) {
        self.hub = hub
        self.nodes = nodes
        self.edges = edges
        self.activeFabrics = activeFabrics
        self.zones = zones
        self.deviceCount = deviceCount
        self.zoneCount = zoneCount
    }

    public func node(withID id: String) -> NetworkMapNode? {
        nodes.first { $0.id == id }
    }
}

// MARK: - Pure Builder Inputs

public struct NetworkMapPortInput: Sendable, Equatable {
    public let id: String
    public let label: String
    public let fabric: NetworkMapFabric
    public let interfaceName: String
    public let networkSummary: String?
    public let isActive: Bool
    public let packetCounter: UInt64

    public init(
        id: String,
        label: String,
        fabric: NetworkMapFabric,
        interfaceName: String,
        networkSummary: String? = nil,
        isActive: Bool = true,
        packetCounter: UInt64 = 0
    ) {
        self.id = id
        self.label = label
        self.fabric = fabric
        self.interfaceName = interfaceName
        self.networkSummary = networkSummary
        self.isActive = isActive
        self.packetCounter = packetCounter
    }
}

public struct NetworkMapNBPEntityInput: Sendable, Equatable {
    public let id: String
    public let object: String
    public let type: String
    public let zone: String
    public let network: UInt16
    public let node: UInt8
    public let socket: UInt8
    public let interfaceName: String
    public let isAFP: Bool
    public let isPrinter: Bool

    public init(
        id: String,
        object: String,
        type: String,
        zone: String = "*",
        network: UInt16,
        node: UInt8,
        socket: UInt8,
        interfaceName: String,
        isAFP: Bool = false,
        isPrinter: Bool = false
    ) {
        self.id = id
        self.object = object
        self.type = type
        self.zone = zone
        self.network = network
        self.node = node
        self.socket = socket
        self.interfaceName = interfaceName
        self.isAFP = isAFP
        self.isPrinter = isPrinter
    }
}

public struct NetworkMapTCPServerInput: Sendable, Equatable {
    public let id: String
    public let name: String
    public let host: String
    public let port: UInt16
    public let transportKind: String // "bonjour" or "slp"
    public let serverSignatureHex: String?

    public init(
        id: String,
        name: String,
        host: String,
        port: UInt16 = 548,
        transportKind: String = "bonjour",
        serverSignatureHex: String? = nil
    ) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.transportKind = transportKind
        self.serverSignatureHex = serverSignatureHex
    }
}

public struct NetworkMapRemoteHostInput: Sendable, Equatable {
    public let id: String
    public let name: String
    public let zone: String
    public let network: UInt16?
    public let node: UInt8?
    public let ipAddress: String?
    public let port: UInt16?
    public let interfaceName: String
    public let hasANA: Bool
    public let hasTimbuktu: Bool
    public let hasPPC: Bool

    public init(
        id: String,
        name: String,
        zone: String = "*",
        network: UInt16? = nil,
        node: UInt8? = nil,
        ipAddress: String? = nil,
        port: UInt16? = nil,
        interfaceName: String = "",
        hasANA: Bool = false,
        hasTimbuktu: Bool = false,
        hasPPC: Bool = false
    ) {
        self.id = id
        self.name = name
        self.zone = zone
        self.network = network
        self.node = node
        self.ipAddress = ipAddress
        self.port = port
        self.interfaceName = interfaceName
        self.hasANA = hasANA
        self.hasTimbuktu = hasTimbuktu
        self.hasPPC = hasPPC
    }
}

public struct NetworkMapMacIPLeaseInput: Sendable, Equatable {
    public let ipAddress: String
    public let network: UInt16
    public let node: UInt8
    public let interfaceName: String
    public let packetCounter: UInt64

    public init(
        ipAddress: String,
        network: UInt16,
        node: UInt8,
        interfaceName: String = "",
        packetCounter: UInt64 = 0
    ) {
        self.ipAddress = ipAddress
        self.network = network
        self.node = node
        self.interfaceName = interfaceName
        self.packetCounter = packetCounter
    }
}

public struct NetworkMapP2PPeerInput: Sendable, Equatable {
    public let peerID: String
    public let displayName: String
    public let zoneName: String
    public let isConnected: Bool
    public let isRelayed: Bool
    public let latencyMs: Int?
    public let stateLabel: String
    public let virtualNetworks: [UInt16]
    public let remoteZones: [String]
    public let packetCounter: UInt64

    public init(
        peerID: String,
        displayName: String,
        zoneName: String = "",
        isConnected: Bool,
        isRelayed: Bool = false,
        latencyMs: Int? = nil,
        stateLabel: String = "",
        virtualNetworks: [UInt16] = [],
        remoteZones: [String] = [],
        packetCounter: UInt64 = 0
    ) {
        self.peerID = peerID
        self.displayName = displayName
        self.zoneName = zoneName
        self.isConnected = isConnected
        self.isRelayed = isRelayed
        self.latencyMs = latencyMs
        self.stateLabel = stateLabel
        self.virtualNetworks = virtualNetworks
        self.remoteZones = remoteZones
        self.packetCounter = packetCounter
    }
}

public struct NetworkMapRouterGatewayInput: Sendable, Equatable {
    public let id: String
    public let label: String
    public let isAURP: Bool
    public let portID: String
    public let nextHopAddress: String?
    public let hopCount: Int
    public let networkRanges: [(start: UInt16, end: UInt16)]
    public let zones: [String]
    public let packetCounter: UInt64

    public init(
        id: String,
        label: String,
        isAURP: Bool,
        portID: String,
        nextHopAddress: String? = nil,
        hopCount: Int = 1,
        networkRanges: [(start: UInt16, end: UInt16)] = [],
        zones: [String] = [],
        packetCounter: UInt64 = 0
    ) {
        self.id = id
        self.label = label
        self.isAURP = isAURP
        self.portID = portID
        self.nextHopAddress = nextHopAddress
        self.hopCount = hopCount
        self.networkRanges = networkRanges
        self.zones = zones
        self.packetCounter = packetCounter
    }

    public static func == (lhs: NetworkMapRouterGatewayInput, rhs: NetworkMapRouterGatewayInput) -> Bool {
        lhs.id == rhs.id
            && lhs.label == rhs.label
            && lhs.isAURP == rhs.isAURP
            && lhs.portID == rhs.portID
            && lhs.nextHopAddress == rhs.nextHopAddress
            && lhs.hopCount == rhs.hopCount
            && lhs.zones == rhs.zones
            && lhs.packetCounter == rhs.packetCounter
            && lhs.networkRanges.count == rhs.networkRanges.count
            && zip(lhs.networkRanges, rhs.networkRanges).allSatisfy { $0.start == $1.start && $0.end == $1.end }
    }
}

public struct NetworkMapARAPClientInput: Sendable, Equatable {
    public let id: String
    public let label: String
    public let protocolLabel: String
    public let addressDisplay: String
    public let zone: String
    public let network: UInt16?
    public let node: UInt8?
    public let isConnected: Bool
    public let packetCounter: UInt64

    public init(
        id: String,
        label: String,
        protocolLabel: String = "ARAP 2.0",
        addressDisplay: String = "",
        zone: String = "*",
        network: UInt16? = nil,
        node: UInt8? = nil,
        isConnected: Bool = true,
        packetCounter: UInt64 = 0
    ) {
        self.id = id
        self.label = label
        self.protocolLabel = protocolLabel
        self.addressDisplay = addressDisplay
        self.zone = zone
        self.network = network
        self.node = node
        self.isConnected = isConnected
        self.packetCounter = packetCounter
    }
}

/// Consolidated pure inputs fed into `NetworkMapSnapshot.build(from:)`.
public struct NetworkMapInput: Sendable, Equatable {
    public var hubName: String
    public var hubAddress: String?
    public var activeHubServices: [String]
    public var hubPacketCounter: UInt64
    public var localPorts: [NetworkMapPortInput]
    public var nbpEntities: [NetworkMapNBPEntityInput]
    public var tcpServers: [NetworkMapTCPServerInput]
    public var remoteControlHosts: [NetworkMapRemoteHostInput]
    public var macIPLeases: [NetworkMapMacIPLeaseInput]
    public var p2pPeers: [NetworkMapP2PPeerInput]
    public var routerGateways: [NetworkMapRouterGatewayInput]
    public var arapClients: [NetworkMapARAPClientInput]
    public var zones: [String]

    public init(
        hubName: String = "AfterTalk",
        hubAddress: String? = nil,
        activeHubServices: [String] = [],
        hubPacketCounter: UInt64 = 0,
        localPorts: [NetworkMapPortInput] = [],
        nbpEntities: [NetworkMapNBPEntityInput] = [],
        tcpServers: [NetworkMapTCPServerInput] = [],
        remoteControlHosts: [NetworkMapRemoteHostInput] = [],
        macIPLeases: [NetworkMapMacIPLeaseInput] = [],
        p2pPeers: [NetworkMapP2PPeerInput] = [],
        routerGateways: [NetworkMapRouterGatewayInput] = [],
        arapClients: [NetworkMapARAPClientInput] = [],
        zones: [String] = []
    ) {
        self.hubName = hubName
        self.hubAddress = hubAddress
        self.activeHubServices = activeHubServices
        self.hubPacketCounter = hubPacketCounter
        self.localPorts = localPorts
        self.nbpEntities = nbpEntities
        self.tcpServers = tcpServers
        self.remoteControlHosts = remoteControlHosts
        self.macIPLeases = macIPLeases
        self.p2pPeers = p2pPeers
        self.routerGateways = routerGateways
        self.arapClients = arapClients
        self.zones = zones
    }
}

// MARK: - Topology Builder & Multi-Service Deduplication

extension NetworkMapSnapshot {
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
        case "laserwriter", "imagewriter", "lq", "deskwriter",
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
        case "ipgateway":
            return .macIP
        case "workstation":
            return .workstation
        default:
            return .other
        }
    }

    /// Builds a deduplicated, multi-fabric `NetworkMapSnapshot` from live service inputs.
    public static func build(from input: NetworkMapInput) -> NetworkMapSnapshot {
        // 1. Center hub ("AfterTalk" — This Mac)
        let hubSubtitle: String
        if !input.activeHubServices.isEmpty {
            hubSubtitle = input.activeHubServices.joined(separator: " · ")
        } else if let addr = input.hubAddress, !addr.isEmpty {
            hubSubtitle = "This Mac · \(addr)"
        } else {
            hubSubtitle = "This Mac"
        }

        let hubNode = NetworkMapNode(
            id: Self.hubNodeID,
            kind: .hub,
            fabric: .etherTalk,
            icon: .aftertalk,
            title: input.hubName.isEmpty ? "AfterTalk" : input.hubName,
            subtitle: hubSubtitle,
            zone: input.zones.first ?? "*",
            appleTalkAddress: input.hubAddress,
            connectionStateLabel: input.activeHubServices.isEmpty ? "Ready" : "\(input.activeHubServices.count) active",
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
        struct NodeAddrKey: Hashable {
            let network: UInt16
            let node: UInt8
        }
        var leaseByAddr: [NodeAddrKey: NetworkMapMacIPLeaseInput] = [:]
        for lease in input.macIPLeases {
            leaseByAddr[NodeAddrKey(network: lease.network, node: lease.node)] = lease
        }
        var consumedLeaseKeys = Set<NodeAddrKey>()

        // Index active P2P peers & Router/AURP gateways so discovered devices on remote networks
        // attach cleanly under their remote gateway on the right side!
        let activeP2PPeers = input.p2pPeers
            .filter { $0.isConnected || !$0.virtualNetworks.isEmpty || !$0.remoteZones.isEmpty }
            .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }

        let activeRouterGateways = input.routerGateways
            .sorted { lhs, rhs in
                if lhs.isAURP != rhs.isAURP { return lhs.isAURP }
                return lhs.label.localizedCaseInsensitiveCompare(rhs.label) == .orderedAscending
            }

        func matchingP2PPeer(network: UInt16, zone: String, interfaceName: String) -> NetworkMapP2PPeerInput? {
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
                    peer.zoneName.caseInsensitiveCompare(zone) == .orderedSame
                        || peer.remoteZones.contains(where: { $0.caseInsensitiveCompare(zone) == .orderedSame })
                }) {
                    return byZone
                }
            }
            return nil
        }

        func matchingRouterGateway(network: UInt16, zone: String, interfaceName: String) -> NetworkMapRouterGatewayInput? {
            let lowerIface = interfaceName.lowercased()
            if lowerIface.hasPrefix("aurp:") {
                if let exact = activeRouterGateways.first(where: {
                    $0.isAURP && (lowerIface.contains($0.portID.lowercased()) || lowerIface.contains($0.label.lowercased()))
                }) {
                    return exact
                }
            }
            if let byRange = activeRouterGateways.first(where: { gw in
                gw.networkRanges.contains { network >= $0.start && network <= $0.end }
            }) {
                return byRange
            }
            if !zone.isEmpty && zone != "*" {
                if let byZone = activeRouterGateways.first(where: { gw in
                    gw.zones.contains { $0.caseInsensitiveCompare(zone) == .orderedSame }
                }) {
                    return byZone
                }
            }
            if lowerIface.hasPrefix("aurp:"),
               let firstAURP = activeRouterGateways.first(where: \.isAURP) {
                return firstAURP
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
            var titlePriority: Int // higher wins: AFP/ANA/Workstation > generic
            var capabilities: Set<NetworkMapServiceCapability>
            var rawServiceNames: [String]
            var afpServerID: String?
            var printerID: String?
            var remoteControlHostID: String?
            var macIPAddress: String?
            var hopCount: Int?
            var packetCounter: UInt64
        }

        struct DeviceMergeKey: Hashable {
            let parentID: String
            let network: UInt16
            let node: UInt8
        }

        // Helper to normalize local port lookup
        var portInputByInterface: [String: NetworkMapPortInput] = [:]
        for port in input.localPorts {
            portInputByInterface[port.interfaceName.lowercased()] = port
        }

        func resolveLocalPortID(forInterface rawIface: String, fabric: NetworkMapFabric) -> (portID: String, resolvedIface: String) {
            let trimmed = rawIface.trimmingCharacters(in: .whitespacesAndNewlines)
            if let exact = portInputByInterface[trimmed.lowercased()] {
                return (exact.id, exact.interfaceName)
            }
            if let sameFabric = input.localPorts.first(where: { $0.fabric == fabric }) {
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
            if let configured = input.localPorts.first(where: { $0.id == portID }) {
                synthesizedLocalPorts[portID] = configured
                return
            }
            let label: String
            switch fabric {
            case .localTalk:
                if interfaceName.lowercased().hasPrefix("tashtalk:") {
                    label = "TashTalk USB"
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
            afpServerID: String? = nil,
            printerID: String? = nil,
            remoteControlHostID: String? = nil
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
            } else if let router = matchingRouterGateway(network: network, zone: zone, interfaceName: interfaceName) {
                parentID = "router:\(router.id)"
                isRemote = true
                fabric = .router
                hopCount = router.hopCount
            } else if interfaceName.lowercased().hasPrefix("aurp:") {
                let peerLabel = String(interfaceName.dropFirst(5))
                let gwID = "aurp-\(peerLabel.lowercased())"
                if dynamicRouterGateways[gwID] == nil {
                    dynamicRouterGateways[gwID] = NetworkMapRouterGatewayInput(
                        id: gwID,
                        label: peerLabel.isEmpty ? "AURP Tunnel" : "AURP \(peerLabel)",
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
            let addrKey = NodeAddrKey(network: network, node: node)
            let matchedLease = leaseByAddr[addrKey]
            if matchedLease != nil {
                consumedLeaseKeys.insert(addrKey)
            }

            if var existing = mergedDevices[key] {
                if titlePriority > existing.titlePriority && !name.isEmpty {
                    existing.bestTitle = name
                    existing.titlePriority = titlePriority
                }
                if (existing.zone.isEmpty || existing.zone == "*") && !zone.isEmpty && zone != "*" {
                    existing.zone = zone
                }
                existing.capabilities.insert(capability)
                if !rawType.isEmpty && !existing.rawServiceNames.contains(rawType) {
                    existing.rawServiceNames.append(rawType)
                }
                if existing.afpServerID == nil, let afpServerID {
                    existing.afpServerID = afpServerID
                }
                if existing.printerID == nil, let printerID {
                    existing.printerID = printerID
                }
                if existing.remoteControlHostID == nil, let remoteControlHostID {
                    existing.remoteControlHostID = remoteControlHostID
                }
                if existing.macIPAddress == nil, let lease = matchedLease {
                    existing.macIPAddress = lease.ipAddress
                    existing.packetCounter &+= lease.packetCounter
                }
                mergedDevices[key] = existing
            } else {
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
                    capabilities: [capability],
                    rawServiceNames: rawType.isEmpty ? [] : [rawType],
                    afpServerID: afpServerID,
                    printerID: printerID,
                    remoteControlHostID: remoteControlHostID,
                    macIPAddress: matchedLease?.ipAddress,
                    hopCount: hopCount,
                    packetCounter: matchedLease?.packetCounter ?? 0
                )
            }
        }

        // Ingest NBP entities
        for entity in input.nbpEntities {
            let cap = Self.capability(forNBPType: entity.type, isAFP: entity.isAFP, isPrinter: entity.isPrinter)
            // Skip AfterTalk's own MacIP IPGATEWAY / TimeLord announcements if they share no separate host identity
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
            default: priority = isUnnamed ? 15 : 20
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
                afpServerID: cap == .afp ? entity.id : nil,
                printerID: cap == .pap ? entity.id : nil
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
                        remoteControlHostID: host.id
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
                        remoteControlHostID: host.id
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
                        remoteControlHostID: host.id
                    )
                }
            } else {
                tcpRemoteHosts.append(host)
            }
        }

        // Attach any unmatched MacIP leases as LocalTalk/EtherTalk clients so leased IPv4 Macs stay visible!
        for lease in input.macIPLeases {
            let addrKey = NodeAddrKey(network: lease.network, node: lease.node)
            guard !consumedLeaseKeys.contains(addrKey) else { continue }
            let iface = lease.interfaceName.isEmpty
                ? (input.localPorts.first(where: { $0.fabric == .localTalk || $0.fabric == .etherTalk })?.interfaceName ?? "en0")
                : lease.interfaceName
            mergeAppleTalkEntity(
                name: "MacIP \(lease.network).\(lease.node)",
                zone: "*",
                network: lease.network,
                node: lease.node,
                interfaceName: iface,
                capability: .workstation,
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
            tcpDevices.append(NetworkMapNode(
                id: "dev:tcp:\(srv.id)",
                kind: .localDevice,
                fabric: .tcpIP,
                icon: .fileServer,
                title: srv.name,
                subtitle: "\(hostDisplay) · AFP",
                zone: "*",
                interfaceName: "tcp",
                tcpHost: srv.host,
                tcpPort: srv.port,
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
            tcpDevices.append(NetworkMapNode(
                id: "dev:tcp:rc:\(host.id)",
                kind: .localDevice,
                fabric: .tcpIP,
                icon: .remoteControl,
                title: host.name,
                subtitle: capText.isEmpty ? hostStr : "\(hostStr) · \(capText)",
                zone: host.zone,
                interfaceName: "tcp",
                tcpHost: host.ipAddress,
                tcpPort: host.port,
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
            // Display primary capabilities concisely (omit redundant "Mac" if AFP/ANA/PAP already shown)
            let displayCaps: [NetworkMapServiceCapability] = {
                let primary = sortedCaps.filter { $0 != .workstation && $0 != .other }
                return primary.isEmpty ? sortedCaps : primary
            }()
            let capsLabel = displayCaps.map(\.shortLabel).joined(separator: ", ")
            let addrStr = "\(dev.network).\(dev.node)"
            let subtitle = capsLabel.isEmpty ? addrStr : "\(addrStr) · \(capsLabel)"

            let icon: NetworkMapIconKind
            if dev.capabilities.contains(.afp) {
                icon = .fileServer
            } else if dev.capabilities.contains(.pap) && !dev.capabilities.contains(.ana) && !dev.capabilities.contains(.timbuktu) {
                icon = .printer
            } else if dev.capabilities.contains(.ana) || dev.capabilities.contains(.timbuktu) {
                icon = .remoteControl
            } else {
                icon = .workstation
            }

            let nodeObj = NetworkMapNode(
                id: "dev:\(dev.parentID):\(dev.network).\(dev.node)",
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
                services: sortedCaps,
                rawServiceNames: dev.rawServiceNames,
                parentID: dev.parentID,
                isOnline: true,
                packetCounter: dev.packetCounter,
                afpServerID: dev.afpServerID,
                afpTransportKind: dev.afpServerID != nil ? "nbp" : nil,
                printerID: dev.printerID,
                remoteControlHostID: dev.remoteControlHostID
            )

            if dev.isRemote {
                remoteDeviceNodes.append(nodeObj)
            } else {
                localDeviceNodes.append(nodeObj)
            }
        }

        // Sort device lists deterministically for stable layouts across refreshes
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

        // 4. Finalize Left-Side Local Ports (ONLY show populated ports, or fallback to primary active port if zero devices exist)
        let populatedPortIDs = Set(localDeviceNodes.compactMap(\.parentID))
        var activeLocalPorts: [NetworkMapPortInput] = []
        for port in input.localPorts {
            if populatedPortIDs.contains(port.id) {
                activeLocalPorts.append(port)
            }
        }
        for (pid, synth) in synthesizedLocalPorts where populatedPortIDs.contains(pid) {
            if !activeLocalPorts.contains(where: { $0.id == pid }) {
                activeLocalPorts.append(synth)
            }
        }
        // If zero local devices exist anywhere AND no remote/ARAP branches exist, show the primary active local port so the map isn't a bare box.
        if activeLocalPorts.isEmpty && activeP2PPeers.isEmpty && activeRouterGateways.isEmpty && dynamicRouterGateways.isEmpty && input.arapClients.isEmpty {
            if let primary = input.localPorts.first(where: \.isActive) {
                activeLocalPorts.append(primary)
            }
        }

        activeLocalPorts.sort { a, b in
            if a.fabric.sortRank != b.fabric.sortRank { return a.fabric.sortRank < b.fabric.sortRank }
            return a.label.localizedCaseInsensitiveCompare(b.label) == .orderedAscending
        }

        for port in activeLocalPorts {
            activeFabricsSet.insert(port.fabric)
            let childDevices = localDeviceNodes.filter { $0.parentID == port.id }
            let portSub: String
            if let summary = port.networkSummary, !summary.isEmpty {
                portSub = summary
            } else if childDevices.isEmpty {
                portSub = port.isActive ? "Scanning..." : "Idle"
            } else {
                let countWord = childDevices.count == 1 ? "1 device" : "\(childDevices.count) devices"
                portSub = port.interfaceName.isEmpty || port.label.contains(port.interfaceName)
                    ? countWord
                    : "\(port.interfaceName) · \(countWord)"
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
                title: port.label,
                subtitle: portSub,
                interfaceName: port.interfaceName,
                parentID: Self.hubNodeID,
                isOnline: port.isActive,
                packetCounter: port.packetCounter
            )
            nodes.append(portNode)
            edges.append(NetworkMapEdge(
                id: "edge:\(Self.hubNodeID)->\(port.id)",
                fromNodeID: Self.hubNodeID,
                toNodeID: port.id,
                fabric: port.fabric,
                packetCounter: port.packetCounter
            ))

            for dev in childDevices {
                nodes.append(dev)
                edges.append(NetworkMapEdge(
                    id: "edge:\(port.id)->\(dev.id)",
                    fromNodeID: port.id,
                    toNodeID: dev.id,
                    fabric: dev.fabric,
                    packetCounter: dev.packetCounter &+ port.packetCounter
                ))
            }
        }

        // 5. Finalize Right-Side Remote Gateways: P2P WebRTC Peers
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
                if peer.isConnected {
                    let mode = peer.isRelayed ? "Relayed" : "Direct"
                    if let ms = peer.latencyMs {
                        return "\(mode) · \(ms) ms"
                    }
                    return mode
                }
                return "Trusted Peer"
            }()

            let peerNode = NetworkMapNode(
                id: peerNodeID,
                kind: .p2pPeer,
                fabric: .p2p,
                icon: .p2pPeer,
                title: peer.displayName,
                subtitle: peerSub,
                zone: peer.zoneName.isEmpty ? "*" : peer.zoneName,
                latencyMs: peer.latencyMs,
                connectionStateLabel: peerSub,
                parentID: Self.hubNodeID,
                isOnline: peer.isConnected,
                packetCounter: peer.packetCounter,
                p2pPeerID: peer.peerID
            )
            nodes.append(peerNode)
            edges.append(NetworkMapEdge(
                id: "edge:\(Self.hubNodeID)->\(peerNodeID)",
                fromNodeID: Self.hubNodeID,
                toNodeID: peerNodeID,
                fabric: .p2p,
                isDashed: true,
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
                        isDashed: true,
                        packetCounter: dev.packetCounter &+ peer.packetCounter
                    ))
                }
            } else if !peer.remoteZones.isEmpty {
                // Show advertised remote zones when no individual NBP devices have been scanned yet
                for rz in peer.remoteZones.sorted() {
                    let rzID = "remzone:\(peerNodeID):\(rz.lowercased())"
                    let rzNode = NetworkMapNode(
                        id: rzID,
                        kind: .remoteDevice,
                        fabric: .p2p,
                        icon: .fileServer,
                        title: rz,
                        subtitle: "Remote Zone · P2P",
                        zone: rz,
                        parentID: peerNodeID,
                        isOnline: peer.isConnected,
                        packetCounter: peer.packetCounter,
                        p2pPeerID: peer.peerID
                    )
                    nodes.append(rzNode)
                    edges.append(NetworkMapEdge(
                        id: "edge:\(peerNodeID)->\(rzID)",
                        fromNodeID: peerNodeID,
                        toNodeID: rzID,
                        fabric: .p2p,
                        isDashed: true,
                        packetCounter: peer.packetCounter
                    ))
                }
            }
        }

        // 6. Finalize Right-Side Remote Gateways: RTMP Multi-Hop Routers / AURP Tunnels
        let allRouters = activeRouterGateways + dynamicRouterGateways.values.sorted { $0.id < $1.id }
        for router in allRouters {
            activeFabricsSet.insert(.router)
            let gwNodeID = "router:\(router.id)"
            for rz in router.zones where !rz.isEmpty && rz != "*" {
                zonesSet.insert(rz)
            }
            let hopText = router.hopCount == 1 ? "1 hop" : "\(router.hopCount) hops"
            let rangeText: String = {
                guard let first = router.networkRanges.first else { return "" }
                return first.start == first.end ? "Net \(first.start)" : "Net \(first.start)-\(first.end)"
            }()
            let gwSub: String
            if router.isAURP {
                gwSub = rangeText.isEmpty ? "AURP · \(hopText)" : "AURP · \(hopText) · \(rangeText)"
            } else {
                gwSub = rangeText.isEmpty ? "RTMP · \(hopText)" : "\(hopText) · \(rangeText)"
            }

            let gwNode = NetworkMapNode(
                id: gwNodeID,
                kind: .routerGateway,
                fabric: .router,
                icon: .routerGateway,
                title: router.label,
                subtitle: gwSub,
                zone: router.zones.first ?? "*",
                appleTalkAddress: router.nextHopAddress,
                interfaceName: router.portID,
                hopCount: router.hopCount,
                connectionStateLabel: gwSub,
                parentID: Self.hubNodeID,
                isOnline: true,
                packetCounter: router.packetCounter,
                routerPortID: router.portID
            )
            nodes.append(gwNode)
            edges.append(NetworkMapEdge(
                id: "edge:\(Self.hubNodeID)->\(gwNodeID)",
                fromNodeID: Self.hubNodeID,
                toNodeID: gwNodeID,
                fabric: .router,
                packetCounter: router.packetCounter
            ))

            let gwDevices = remoteDeviceNodes.filter { $0.parentID == gwNodeID }
            if !gwDevices.isEmpty {
                for dev in gwDevices {
                    nodes.append(dev)
                    edges.append(NetworkMapEdge(
                        id: "edge:\(gwNodeID)->\(dev.id)",
                        fromNodeID: gwNodeID,
                        toNodeID: dev.id,
                        fabric: .router,
                        packetCounter: dev.packetCounter &+ router.packetCounter
                    ))
                }
            } else if !router.zones.isEmpty {
                for rz in router.zones.sorted() {
                    let rzID = "remzone:\(gwNodeID):\(rz.lowercased())"
                    let rzNode = NetworkMapNode(
                        id: rzID,
                        kind: .remoteDevice,
                        fabric: .router,
                        icon: .workstation,
                        title: rz,
                        subtitle: rangeText.isEmpty ? "\(hopText) · Zone" : "\(rangeText) · \(hopText)",
                        zone: rz,
                        hopCount: router.hopCount,
                        parentID: gwNodeID,
                        isOnline: true,
                        packetCounter: router.packetCounter,
                        routerPortID: router.portID
                    )
                    nodes.append(rzNode)
                    edges.append(NetworkMapEdge(
                        id: "edge:\(gwNodeID)->\(rzID)",
                        fromNodeID: gwNodeID,
                        toNodeID: rzID,
                        fabric: .router,
                        packetCounter: router.packetCounter
                    ))
                }
            }
        }

        // 7. Finalize Bottom-Center ARAP / PPP Dial-In Clients
        let sortedARAP = input.arapClients.sorted {
            $0.label.localizedCaseInsensitiveCompare($1.label) == .orderedAscending
        }
        for client in sortedARAP {
            activeFabricsSet.insert(.arap)
            if !client.zone.isEmpty && client.zone != "*" {
                zonesSet.insert(client.zone)
            }
            let clientNodeID = "arap:\(client.id)"
            let subParts = [client.addressDisplay, client.protocolLabel].filter { !$0.isEmpty && $0 != "—" }
            let clientNode = NetworkMapNode(
                id: clientNodeID,
                kind: .arapClient,
                fabric: .arap,
                icon: .arapClient,
                title: client.label,
                subtitle: subParts.isEmpty ? "Dial-In Client" : subParts.joined(separator: " · "),
                zone: client.zone,
                appleTalkAddress: client.network.flatMap { n in client.node.map { "\(n).\($0)" } },
                appleTalkNetwork: client.network,
                appleTalkNode: client.node,
                connectionStateLabel: client.protocolLabel,
                parentID: Self.hubNodeID,
                isOnline: client.isConnected,
                packetCounter: client.packetCounter,
                arapClientID: client.id
            )
            nodes.append(clientNode)
            edges.append(NetworkMapEdge(
                id: "edge:\(Self.hubNodeID)->\(clientNodeID)",
                fromNodeID: Self.hubNodeID,
                toNodeID: clientNodeID,
                fabric: .arap,
                isDashed: true,
                packetCounter: client.packetCounter
            ))
        }

        let orderedFabrics = activeFabricsSet.sorted { $0.sortRank < $1.sortRank }
        let orderedZones = zonesSet.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        let discoveredDeviceCount = nodes.filter { node in
            switch node.kind {
            case .localDevice, .remoteDevice, .arapClient:
                return true
            case .hub, .localPort, .p2pPeer, .routerGateway:
                return false
            }
        }.count

        return NetworkMapSnapshot(
            hub: hubNode,
            nodes: nodes,
            edges: edges,
            activeFabrics: orderedFabrics,
            zones: orderedZones,
            deviceCount: discoveredDeviceCount,
            zoneCount: orderedZones.count
        )
    }
}

// MARK: - Orthogonal Geometry & Layout Engine

/// Pure 2D point in Network Map world coordinates.
public struct NetworkMapPoint: Equatable, Sendable, Codable {
    public let x: Double
    public let y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

/// Pure 2D axis-aligned rectangle in Network Map world coordinates.
public struct NetworkMapRect: Equatable, Sendable, Codable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public var minX: Double { x }
    public var minY: Double { y }
    public var maxX: Double { x + width }
    public var maxY: Double { y + height }
    public var midX: Double { x + width * 0.5 }
    public var midY: Double { y + height * 0.5 }

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public init(centerX: Double, centerY: Double, width: Double, height: Double) {
        self.x = centerX - width * 0.5
        self.y = centerY - height * 0.5
        self.width = width
        self.height = height
    }

    /// True if two rects strictly overlap (touching edges without penetration does not overlap).
    public func overlaps(_ other: NetworkMapRect, epsilon: Double = 0.001) -> Bool {
        minX < other.maxX - epsilon
            && maxX > other.minX + epsilon
            && minY < other.maxY - epsilon
            && maxY > other.minY + epsilon
    }

    public func contains(_ point: NetworkMapPoint) -> Bool {
        point.x >= minX && point.x <= maxX && point.y >= minY && point.y <= maxY
    }
}

/// Placed node card with exact world bounding rectangle.
public struct NetworkMapNodeLayout: Identifiable, Equatable, Sendable, Codable {
    public var id: String { node.id }
    public let node: NetworkMapNode
    public let rect: NetworkMapRect

    public init(node: NetworkMapNode, rect: NetworkMapRect) {
        self.node = node
        self.rect = rect
    }
}

/// Routed orthogonal polyline edge guaranteed to contain only 90° horizontal/vertical segments.
public struct NetworkMapEdgeLayout: Identifiable, Equatable, Sendable, Codable {
    public var id: String { edge.id }
    public let edge: NetworkMapEdge
    public let points: [NetworkMapPoint]

    public init(edge: NetworkMapEdge, points: [NetworkMapPoint]) {
        self.edge = edge
        self.points = points
    }

    /// Total polyline arc length in world units.
    public var totalLength: Double {
        guard points.count >= 2 else { return 0 }
        var total = 0.0
        for i in 0..<(points.count - 1) {
            let dx = points[i + 1].x - points[i].x
            let dy = points[i + 1].y - points[i].y
            total += (dx * dx + dy * dy).squareRoot()
        }
        return total
    }

    /// Evaluates a point along the orthogonal polyline at normalized parameter `t ∈ [0, 1]`.
    public func point(atNormalized t: Double) -> NetworkMapPoint {
        guard let first = points.first else { return NetworkMapPoint(x: 0, y: 0) }
        guard points.count >= 2 else { return first }
        let clamped = min(max(t, 0.0), 1.0)
        let targetDist = totalLength * clamped
        var walked = 0.0
        for i in 0..<(points.count - 1) {
            let p0 = points[i]
            let p1 = points[i + 1]
            let dx = p1.x - p0.x
            let dy = p1.y - p0.y
            let segLen = (dx * dx + dy * dy).squareRoot()
            if segLen > 0.0001 && walked + segLen >= targetDist {
                let frac = (targetDist - walked) / segLen
                return NetworkMapPoint(x: p0.x + dx * frac, y: p0.y + dy * frac)
            }
            walked += segLen
        }
        return points.last ?? first
    }
}

/// Complete deterministic layout produced by `NetworkMapLayoutEngine.layout(snapshot:)`.
public struct NetworkMapLayout: Equatable, Sendable, Codable {
    public let nodes: [NetworkMapNodeLayout]
    public let edges: [NetworkMapEdgeLayout]
    public let bounds: NetworkMapRect

    public init(
        nodes: [NetworkMapNodeLayout],
        edges: [NetworkMapEdgeLayout],
        bounds: NetworkMapRect
    ) {
        self.nodes = nodes
        self.edges = edges
        self.bounds = bounds
    }
}

/// Deterministic Centered Orthogonal Bus layout engine.
public enum NetworkMapLayoutEngine {
    // Card dimensions (logical points)
    public static let hubSize = (width: 196.0, height: 64.0)
    public static let gatewaySize = (width: 168.0, height: 52.0)
    public static let deviceSize = (width: 194.0, height: 54.0)
    public static let deviceWithPillHeight = 68.0
    public static let arapSize = (width: 176.0, height: 54.0)

    // Orthogonal bus spacing
    public static let trunkGapX = 56.0
    public static let childGapX = 48.0
    public static let deviceGapY = 14.0
    public static let branchGapY = 26.0
    public static let arapDropY = 52.0
    public static let arapGapX = 18.0

    /// Computes exact non-overlapping card placements and strictly orthogonal connector polylines.
    public static func layout(snapshot: NetworkMapSnapshot) -> NetworkMapLayout {
        var placed: [NetworkMapNodeLayout] = []
        var rectByID: [String: NetworkMapRect] = [:]

        // 1. Center Hub ALWAYS sits dead-center at (0, 0).
        let hubRect = NetworkMapRect(
            centerX: 0,
            centerY: 0,
            width: hubSize.width,
            height: hubSize.height
        )
        placed.append(NetworkMapNodeLayout(node: snapshot.hub, rect: hubRect))
        rectByID[snapshot.hub.id] = hubRect

        func cardSize(for node: NetworkMapNode) -> (width: Double, height: Double) {
            switch node.kind {
            case .hub:
                return hubSize
            case .localPort, .p2pPeer, .routerGateway:
                return gatewaySize
            case .localDevice, .remoteDevice:
                let h = (node.macIPAddress != nil && !node.macIPAddress!.isEmpty)
                    ? deviceWithPillHeight
                    : deviceSize.height
                return (deviceSize.width, h)
            case .arapClient:
                return arapSize
            }
        }

        // Helper to lay out one horizontal wing (left = -1, right = +1)
        func layoutWing(
            gateways: [NetworkMapNode],
            childrenByParent: [String: [NetworkMapNode]],
            direction: Double
        ) {
            guard !gateways.isEmpty else { return }

            let gwCenterX = direction * (hubSize.width * 0.5 + trunkGapX + gatewaySize.width * 0.5)
            let devCenterX = direction * (hubSize.width * 0.5 + trunkGapX + gatewaySize.width + childGapX + deviceSize.width * 0.5)

            // Compute each branch's required vertical span
            struct BranchMetrics {
                let gateway: NetworkMapNode
                let children: [NetworkMapNode]
                let childHeights: [Double]
                let subtreeHeight: Double
            }

            let branches: [BranchMetrics] = gateways.map { gw in
                let kids = childrenByParent[gw.id] ?? []
                let heights = kids.map { cardSize(for: $0).height }
                let kidsTotalH: Double = heights.isEmpty
                    ? 0
                    : heights.reduce(0, +) + Double(kids.count - 1) * deviceGapY
                let span = max(gatewaySize.height, kidsTotalH)
                return BranchMetrics(gateway: gw, children: kids, childHeights: heights, subtreeHeight: span)
            }

            let totalWingH = branches.reduce(0.0) { $0 + $1.subtreeHeight }
                + Double(max(0, branches.count - 1)) * branchGapY
            var cursorY = -totalWingH * 0.5

            for branch in branches {
                let branchCenterY = (cursorY + branch.subtreeHeight * 0.5).rounded()
                let gwRect = NetworkMapRect(
                    centerX: gwCenterX.rounded(),
                    centerY: branchCenterY,
                    width: gatewaySize.width,
                    height: gatewaySize.height
                )
                placed.append(NetworkMapNodeLayout(node: branch.gateway, rect: gwRect))
                rectByID[branch.gateway.id] = gwRect

                if !branch.children.isEmpty {
                    let kidsTotalH = branch.childHeights.reduce(0, +)
                        + Double(branch.children.count - 1) * deviceGapY
                    var kidTopY = (branchCenterY - kidsTotalH * 0.5).rounded()
                    for (idx, kid) in branch.children.enumerated() {
                        let h = branch.childHeights[idx]
                        let kidRect = NetworkMapRect(
                            x: (devCenterX - deviceSize.width * 0.5).rounded(),
                            y: kidTopY.rounded(),
                            width: deviceSize.width,
                            height: h
                        )
                        placed.append(NetworkMapNodeLayout(node: kid, rect: kidRect))
                        rectByID[kid.id] = kidRect
                        kidTopY += h + deviceGapY
                    }
                }

                cursorY += branch.subtreeHeight + branchGapY
            }
        }

        // Partition nodes by wing
        let leftPorts = snapshot.nodes.filter { $0.kind == .localPort }
        let rightGateways = snapshot.nodes.filter { $0.kind == .p2pPeer || $0.kind == .routerGateway }
        let arapClients = snapshot.nodes.filter { $0.kind == .arapClient }

        var childrenByParent: [String: [NetworkMapNode]] = [:]
        for node in snapshot.nodes where node.kind == .localDevice || node.kind == .remoteDevice {
            if let pid = node.parentID {
                childrenByParent[pid, default: []].append(node)
            }
        }

        layoutWing(gateways: leftPorts, childrenByParent: childrenByParent, direction: -1.0)
        layoutWing(gateways: rightGateways, childrenByParent: childrenByParent, direction: +1.0)

        // 2. Bottom-center ARAP Dial-In clients hanging cleanly beneath the hub
        if !arapClients.isEmpty {
            let totalRowW = Double(arapClients.count) * arapSize.width
                + Double(max(0, arapClients.count - 1)) * arapGapX
            let centerCorridorW = (hubSize.width * 0.5 + trunkGapX) * 2.0 - 16.0
            let sideMaxY = placed.map(\.rect.maxY).max() ?? hubRect.maxY

            // Single narrow client fits cleanly inside the center corridor right below the hub;
            // wider rows drop cleanly below the tallest side wing to guarantee zero overlap.
            let arapTopY: Double
            if totalRowW <= centerCorridorW {
                arapTopY = (hubRect.maxY + arapDropY).rounded()
            } else {
                arapTopY = max(hubRect.maxY + arapDropY, sideMaxY + 34.0).rounded()
            }

            var cursorX = (-totalRowW * 0.5).rounded()
            for client in arapClients {
                let rect = NetworkMapRect(
                    x: cursorX.rounded(),
                    y: arapTopY,
                    width: arapSize.width,
                    height: arapSize.height
                )
                placed.append(NetworkMapNodeLayout(node: client, rect: rect))
                rectByID[client.id] = rect
                cursorX += arapSize.width + arapGapX
            }
        }

        // 3. Route strictly orthogonal 90° polylines for every edge (ZERO diagonals!)
        var routedEdges: [NetworkMapEdgeLayout] = []
        routedEdges.reserveCapacity(snapshot.edges.count)

        let nodeByID = Dictionary(uniqueKeysWithValues: snapshot.nodes.map { ($0.id, $0) })

        for edge in snapshot.edges {
            guard let fromRect = rectByID[edge.fromNodeID],
                  let toRect = rectByID[edge.toNodeID],
                  let toNode = nodeByID[edge.toNodeID] else {
                continue
            }

            let points: [NetworkMapPoint]
            switch toNode.kind {
            case .arapClient:
                // Vertical dashed green trunk down from hub bottom-center
                let start = NetworkMapPoint(x: fromRect.midX.rounded(), y: fromRect.maxY.rounded())
                let end = NetworkMapPoint(x: toRect.midX.rounded(), y: toRect.minY.rounded())
                if abs(start.x - end.x) < 0.001 {
                    points = [start, end]
                } else {
                    let busY = (end.y - 22.0).rounded()
                    points = [
                        start,
                        NetworkMapPoint(x: start.x, y: busY),
                        NetworkMapPoint(x: end.x, y: busY),
                        end,
                    ]
                }

            case .localPort, .localDevice:
                // Leftward orthogonal elbow: from left edge -> shared vertical bus -> target right edge
                let start = NetworkMapPoint(x: fromRect.minX.rounded(), y: fromRect.midY.rounded())
                let end = NetworkMapPoint(x: toRect.maxX.rounded(), y: toRect.midY.rounded())
                if abs(start.y - end.y) < 0.001 {
                    points = [start, end]
                } else {
                    let busX = ((start.x + end.x) * 0.5).rounded()
                    points = [
                        start,
                        NetworkMapPoint(x: busX, y: start.y),
                        NetworkMapPoint(x: busX, y: end.y),
                        end,
                    ]
                }

            case .p2pPeer, .routerGateway, .remoteDevice:
                // Rightward orthogonal elbow: from right edge -> shared vertical bus -> target left edge
                let start = NetworkMapPoint(x: fromRect.maxX.rounded(), y: fromRect.midY.rounded())
                let end = NetworkMapPoint(x: toRect.minX.rounded(), y: toRect.midY.rounded())
                if abs(start.y - end.y) < 0.001 {
                    points = [start, end]
                } else {
                    let busX = ((start.x + end.x) * 0.5).rounded()
                    points = [
                        start,
                        NetworkMapPoint(x: busX, y: start.y),
                        NetworkMapPoint(x: busX, y: end.y),
                        end,
                    ]
                }

            case .hub:
                points = []
            }

            if points.count >= 2 {
                routedEdges.append(NetworkMapEdgeLayout(edge: edge, points: points))
            }
        }

        // 4. Compute tight world bounding box encompassing all nodes & edges
        var minX = hubRect.minX
        var minY = hubRect.minY
        var maxX = hubRect.maxX
        var maxY = hubRect.maxY
        for item in placed {
            minX = min(minX, item.rect.minX)
            minY = min(minY, item.rect.minY)
            maxX = max(maxX, item.rect.maxX)
            maxY = max(maxY, item.rect.maxY)
        }
        for edge in routedEdges {
            for pt in edge.points {
                minX = min(minX, pt.x)
                minY = min(minY, pt.y)
                maxX = max(maxX, pt.x)
                maxY = max(maxY, pt.y)
            }
        }

        let bounds = NetworkMapRect(
            x: minX,
            y: minY,
            width: max(1, maxX - minX),
            height: max(1, maxY - minY)
        )

        return NetworkMapLayout(nodes: placed, edges: routedEdges, bounds: bounds)
    }
}
