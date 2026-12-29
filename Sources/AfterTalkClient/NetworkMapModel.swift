// NetworkMapModel.swift
// AfterTalkClient
//
// Pure-Swift live topology model and 3-level orthogonal tree layout engine for
// AfterTalk's interactive Network Map v2 (zero SwiftImGui / UI dependencies).
//
// Spatial architecture (Strict 3-Level Orthogonal Tree — Top-Down & Left-to-Right):
// - Level 1: Local system hub card (actual host/server display name with AfterTalk icon
//   and frameless active service icons).
// - Level 2: Active Ports / Connected P2P Peers / Routers / ARAP Dial-In gateways.
//   Clean labels (`EtherTalk`, `LocalTalk`, `TCP/IP`, `ARAP Dial-In`, peer/router names;
//   interface suffix appended only when 2+ active ports share the same fabric).
// - Level 3: Active devices hanging cleanly from their Level-2 gateway.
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

public import Foundation
import AppleTalkCore

// MARK: - Persisted Main Window View Mode & Map Orientation

/// Active body view inside the expanded main AfterTalk window.
public enum MainWindowViewMode: String, CaseIterable, Codable, Sendable, Hashable {
    case map
    case chooser

    /// `UserDefaults` key storing the persisted main window view mode.
    public static let userDefaultsKey = "AfterTalkGUI.MainWindowViewMode.v1"

    /// Concise segment label for the `Map | Chooser` main window view mode.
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

/// Persisted tree orientation for the Network Map canvas.
public enum NetworkMapOrientation: String, CaseIterable, Codable, Sendable, Hashable {
    case topDown
    case leftToRight

    /// `UserDefaults` key storing the persisted Network Map orientation.
    public static let userDefaultsKey = "networkMapOrientation"

    /// Human-readable menu and tooltip label.
    public var displayName: String {
        switch self {
        case .topDown: return "Top-Down"
        case .leftToRight: return "Left-to-Right"
        }
    }

    /// Loads the persisted orientation from `UserDefaults`, defaulting to `.topDown`.
    public static func load(from defaults: UserDefaults = .standard) -> NetworkMapOrientation {
        guard let raw = defaults.string(forKey: userDefaultsKey),
              let orientation = NetworkMapOrientation(rawValue: raw) else {
            return .topDown
        }
        return orientation
    }

    /// Persists the active orientation to `UserDefaults`.
    public static func save(
        _ orientation: NetworkMapOrientation,
        to defaults: UserDefaults = .standard
    ) {
        defaults.set(orientation.rawValue, forKey: userDefaultsKey)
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
        case .router: return "Router"
        case .arap: return "ARAP Dial-In"
        }
    }

    /// Whether the Level-1 Hub -> Level-2 Gateway trunk stub renders as a dashed stroke
    /// (remote/internet/tunnel/dial-in links).
    /// Solid for local LAN interfaces (`EtherTalk`, `LocalTalk`, `TCP/IP`); dashed for
    /// remote/tunneled/dial-in fabrics (`P2P`, remote/AURP `Router`, `ARAP Dial-In`).
    /// Level-2 Gateway -> Level-3 Device fabric spines are always solid.
    public var isDashed: Bool {
        switch self {
        case .etherTalk, .localTalk, .tcpIP:
            return false
        case .p2p, .router, .arap:
            return true
        }
    }

    /// Canonical ordering for legend chips and Level-2 gateway sorting.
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
    case macSystem6
    case macSystem7
    case macOS8
    case macOS9
    case macCompact
    case macPizzaBox
    case macDesktop
    case macBeigeTower
    case macAllInOne
    case macPowerBook
    case macIMacG3
    case macIBook
    case macTowerG4
    case macMiniG4
    case appleIIgs
    case fileServer
    case printer
    case imageWriter
    case styleWriter
    case remoteControl
    case workstation

    /// Matching `VintageHardwareIcon` when this icon represents a specific vintage Mac or printer silhouette.
    public var vintageHardwareIcon: VintageHardwareIcon? {
        switch self {
        case .macCompact: return .macCompact
        case .macPizzaBox: return .macPizzaBox
        case .macDesktop: return .macDesktop
        case .macBeigeTower: return .macBeigeTower
        case .macAllInOne: return .macAllInOne
        case .macPowerBook: return .macPowerBook
        case .macIMacG3: return .macIMacG3
        case .macIBook: return .macIBook
        case .macTowerG4: return .macTowerG4
        case .macMiniG4: return .macMiniG4
        case .appleIIgs: return .appleIIgs
        case .printer: return .laserWriter
        case .imageWriter: return .imageWriter
        case .styleWriter: return .styleWriter
        default: return nil
        }
    }
}

/// Normalized service capability badges merged onto a single deduplicated device or hub card.
public enum NetworkMapServiceCapability: String, CaseIterable, Codable, Sendable, Hashable {
    case afp
    case pap
    case ana
    case timbuktu
    case game
    case ppc
    case macIP
    case time
    case router
    case p2p
    case workstation
    case other

    /// Concise badge token used in footer & Get Info summaries.
    public var shortLabel: String {
        switch self {
        case .afp: return "AFP"
        case .pap: return "PAP"
        case .ana: return "ANA"
        case .timbuktu: return "Timbuktu"
        case .game: return "Game"
        case .ppc: return "PPC"
        case .macIP: return "MacIP"
        case .time: return "Time"
        case .router: return "Router"
        case .p2p: return "P2P"
        case .workstation: return "Mac"
        case .other: return "NBP"
        }
    }

    /// Full human-readable service name for hover tooltips and Get Info.
    public var displayName: String {
        switch self {
        case .afp: return "AFP File Sharing"
        case .pap: return "PAP Printing"
        case .ana: return "Remote Control"
        case .timbuktu: return "Timbuktu Remote Control"
        case .game: return "LAN Game Lobby"
        case .ppc: return "Program Linking (PPC)"
        case .macIP: return "MacIP IPv4 Gateway"
        case .time: return "TimeLord Time Server"
        case .router: return "AppleTalk Router"
        case .p2p: return "P2P Peering"
        case .workstation: return "Classic Mac Workstation"
        case .other: return "AppleTalk NBP Service"
        }
    }

    /// Sort priority so primary interactive services lead in card icon rows and summaries.
    public var sortRank: Int {
        switch self {
        case .afp: return 0
        case .ana: return 1
        case .timbuktu: return 2
        case .pap: return 3
        case .game: return 4
        case .ppc: return 5
        case .macIP: return 6
        case .time: return 7
        case .router: return 8
        case .p2p: return 9
        case .workstation: return 10
        case .other: return 11
        }
    }
}

/// Topological placement category of a Network Map node across the strict 3-level tree.
public enum NetworkMapNodeKind: String, Codable, Sendable, Hashable {
    /// Level 1: Local system hub card.
    case hub
    /// Level 2: Local LAN port gateway (`EtherTalk`, `LocalTalk`, `TCP/IP`).
    case localPort
    /// Level 2: Active connected P2P WebRTC peer gateway.
    case p2pPeer
    /// Level 2: Active RTMP / AURP router gateway.
    case routerGateway
    /// Level 2: Active ARAP / PPP Dial-In gateway.
    case arapGateway
    /// Level 3: Local LAN device hanging from a `localPort`.
    case localDevice
    /// Level 3: Remote device or zone hanging from a `p2pPeer` or `routerGateway`.
    case remoteDevice
    /// Level 3: Active ARAP / PPP Dial-In client hanging from `arapGateway`.
    case arapClient

    /// Whether this node sits at Level 2 (gateway / port / peer / router / dial-in).
    public var isGateway: Bool {
        switch self {
        case .localPort, .p2pPeer, .routerGateway, .arapGateway:
            return true
        case .hub, .localDevice, .remoteDevice, .arapClient:
            return false
        }
    }

    /// Whether this node sits at Level 3 (endpoint device / printer / dial-in client).
    public var isDevice: Bool {
        switch self {
        case .localDevice, .remoteDevice, .arapClient:
            return true
        case .hub, .localPort, .p2pPeer, .routerGateway, .arapGateway:
            return false
        }
    }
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
    public let isRelayed: Bool
    public let connectionStateLabel: String?
    public let osVersionBCD: UInt32?
    public let osVersion: String?
    public let machineType: String?
    public let macAddress: String?
    public let bonjourDeviceModel: String?
    public let gestaltMachineID: Int32?
    public let papProduct: String?
    public let isManualIconOverride: Bool
    public let afpVersions: [String]
    public let supportedUAMs: [String]
    public let services: [NetworkMapServiceCapability]
    public let rawServiceNames: [String]
    /// Active Classic Mac AppleTalk LAN game lobbies hosted on this node (discovered via NBP).
    public let gameLobbies: [NetworkMapGameLobby]
    /// Live AEP Echo latency & jitter measurement for active game traffic on this host or gateway link.
    public let gameLatency: NetworkMapGameLatencyMetrics?
    public let parentID: String?
    public let isOnline: Bool
    public let packetCounter: UInt64
    public let rxPacketCounter: UInt64
    public let txPacketCounter: UInt64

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
        isRelayed: Bool = false,
        connectionStateLabel: String? = nil,
        osVersionBCD: UInt32? = nil,
        osVersion: String? = nil,
        machineType: String? = nil,
        macAddress: String? = nil,
        bonjourDeviceModel: String? = nil,
        gestaltMachineID: Int32? = nil,
        papProduct: String? = nil,
        isManualIconOverride: Bool = false,
        afpVersions: [String] = [],
        supportedUAMs: [String] = [],
        services: [NetworkMapServiceCapability] = [],
        rawServiceNames: [String] = [],
        gameLobbies: [NetworkMapGameLobby] = [],
        gameLatency: NetworkMapGameLatencyMetrics? = nil,
        parentID: String? = nil,
        isOnline: Bool = true,
        packetCounter: UInt64 = 0,
        rxPacketCounter: UInt64 = 0,
        txPacketCounter: UInt64 = 0,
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
        self.isRelayed = isRelayed
        self.connectionStateLabel = connectionStateLabel
        self.osVersionBCD = osVersionBCD
        self.osVersion = osVersion
        self.machineType = machineType
        self.macAddress = macAddress
        self.bonjourDeviceModel = bonjourDeviceModel
        self.gestaltMachineID = gestaltMachineID
        self.papProduct = papProduct
        self.isManualIconOverride = isManualIconOverride
        self.afpVersions = afpVersions
        self.supportedUAMs = supportedUAMs
        self.services = services
        self.rawServiceNames = rawServiceNames
        self.gameLobbies = gameLobbies
        self.gameLatency = gameLatency
        self.parentID = parentID
        self.isOnline = isOnline
        self.packetCounter = max(packetCounter, rxPacketCounter &+ txPacketCounter)
        self.rxPacketCounter = rxPacketCounter
        self.txPacketCounter = txPacketCounter
        self.afpServerID = afpServerID
        self.afpTransportKind = afpTransportKind
        self.printerID = printerID
        self.remoteControlHostID = remoteControlHostID
        self.p2pPeerID = p2pPeerID
        self.routerPortID = routerPortID
        self.arapClientID = arapClientID
    }

    public var hasActiveGameLobby: Bool {
        !gameLobbies.isEmpty || services.contains(.game)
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

    /// Stable host identity used to persist and resolve per-host manual hardware icon overrides.
    public var hardwareHostIdentity: VintageHardwareHostIdentity {
        let atAddr: String? = {
            if let net = appleTalkNetwork, let nd = appleTalkNode {
                return "\(net).\(nd)"
            }
            return appleTalkAddress
        }()
        return VintageHardwareHostIdentity(
            macAddress: macAddress,
            appleTalkAddress: atAddr,
            tcpHost: tcpHost,
            hostname: title,
            nodeID: id
        )
    }

    /// True when the user can customize this node's 32×32 icon via the Get Info **Choose Icon** picker.
    public var supportsCustomHardwareIcon: Bool {
        kind.isDevice
    }

    /// True when this device node supports native bidirectional Classic Mac clipboard
    /// pull/push via Program Linking (PPC Toolbox / `eppc://`) or Timbuktu Pro Service 4.
    public var supportsClipboardSync: Bool {
        kind.isDevice && !isDedicatedPrinter && (services.contains(.ppc) || services.contains(.timbuktu))
    }

    /// True when this device node supports typing the host text clipboard as ADB keystrokes
    /// via Apple Network Assistant (ANA/ARD) or Timbuktu Pro Remote Control.
    public var supportsClipboardTyping: Bool {
        kind.isDevice && !isDedicatedPrinter && (services.contains(.ana) || services.contains(.timbuktu))
    }

    /// True when this device node is a standalone network printer whose only interactive
    /// service is PAP (hides redundant mini printer icon on the map card).
    public var isDedicatedPrinter: Bool {
        guard kind.isDevice else { return false }
        let meaningful = services.filter { $0 != .workstation && $0 != .other }
        return meaningful == [.pap] && (macIPAddress?.isEmpty ?? true)
    }

    /// Frameless 16x16 service icons rendered inside this node card.
    /// - Dedicated printers suppress the redundant mini printer icon so the card centers cleanly.
    /// - Macs sharing a printer, the Local Hub, and P2P peers hosting AfterTalk services include their active services.
    /// - Non-peer gateways (EtherTalk, LocalTalk, AURP, ARAP) render clean Icon + Title with no mini service icons.
    /// - Combined `.ana` + `.timbuktu` collapses to one Remote Control icon slot.
    public var visibleCardServices: [NetworkMapServiceCapability] {
        guard !kind.isGateway || kind == .p2pPeer else { return [] }
        if isDedicatedPrinter { return [] }

        var result: [NetworkMapServiceCapability] = []
        var sawRemote = false
        let ordered = services.sorted { $0.sortRank < $1.sortRank }
        for svc in ordered {
            switch svc {
            case .afp, .pap, .game, .ppc, .macIP, .time, .router, .p2p:
                if !result.contains(svc) {
                    result.append(svc)
                }
            case .ana, .timbuktu:
                if !sawRemote {
                    sawRemote = true
                    result.append(svc)
                }
            case .workstation, .other:
                continue
            }
        }
        if let ip = macIPAddress, !ip.isEmpty, !result.contains(.macIP) {
            result.append(.macIP)
            result.sort { $0.sortRank < $1.sortRank }
        }
        return result
    }
}

/// Stroke style for an orthogonal connector segment.
public enum NetworkMapEdgeStyle: String, Codable, Sendable, Hashable {
    /// Solid 2px stroke (local LAN & non-tunneled router trunk stubs, plus all Level 2 -> Level 3 fabric spines).
    case solid
    /// Symmetric crisp rectangular dashes (~5pt mark, ~3pt gap) for Hub -> direct remote/tunneled/dial-in gateway stubs (Direct P2P, AURP Router, ARAP Dial-In).
    case dashed
    /// Crisp 2x2pt square dots (~3pt gap) for Hub -> indirect Relayed TURN P2P peer trunk stubs.
    case dotted
}

/// Directed logical link between two nodes in `NetworkMapSnapshot`.
public struct NetworkMapEdge: Identifiable, Equatable, Sendable, Codable {
    public let id: String
    public let fromNodeID: String
    public let toNodeID: String
    public let fabric: NetworkMapFabric
    public let isTrunk: Bool
    public let style: NetworkMapEdgeStyle
    public let packetCounter: UInt64

    /// Convenience compatibility flag (`true` for `.dashed` or `.dotted` edges).
    public var isDashed: Bool {
        style == .dashed
    }

    public var isDotted: Bool {
        style == .dotted
    }

    public init(
        id: String,
        fromNodeID: String,
        toNodeID: String,
        fabric: NetworkMapFabric,
        isTrunk: Bool = false,
        style: NetworkMapEdgeStyle? = nil,
        isDashed: Bool? = nil,
        packetCounter: UInt64 = 0
    ) {
        self.id = id
        self.fromNodeID = fromNodeID
        self.toNodeID = toNodeID
        self.fabric = fabric
        self.isTrunk = isTrunk
        if let style {
            self.style = style
        } else if let isDashed {
            self.style = isDashed ? .dashed : .solid
        } else if isTrunk {
            self.style = fabric.isDashed ? .dashed : .solid
        } else {
            self.style = .solid
        }
        self.packetCounter = packetCounter
    }
}

/// Directed unicast peer-to-peer or cross-fabric routed AppleTalk flow observed on the wire
/// and resolved onto two rendered nodes in a ``NetworkMapSnapshot``.
public struct NetworkMapResolvedPeerFlow: Equatable, Sendable, Codable {
    /// Stable flow identifier (`"<sourceNodeID>-><destinationNodeID>"`).
    public var id: String { "\(sourceNodeID)->\(destinationNodeID)" }
    /// Rendered source ``NetworkMapNode/id`` (blinks green TX LED).
    public let sourceNodeID: String
    /// Rendered destination ``NetworkMapNode/id`` (blinks amber RX LED upon pulse arrival).
    public let destinationNodeID: String
    /// Fabric color used to render the traveling 6×6 square packet pulse.
    public let fabric: NetworkMapFabric
    /// Monotonic packet counter observed for this directed flow.
    public let packetCounter: UInt64

    /// Creates a resolved peer-to-peer flow entry.
    public init(
        sourceNodeID: String,
        destinationNodeID: String,
        fabric: NetworkMapFabric,
        packetCounter: UInt64
    ) {
        self.sourceNodeID = sourceNodeID
        self.destinationNodeID = destinationNodeID
        self.fabric = fabric
        self.packetCounter = packetCounter
    }
}

/// Complete live topology snapshot assembled from all AfterTalk transports and services.
public struct NetworkMapSnapshot: Equatable, Sendable, Codable {
    public static let hubNodeID = "hub:aftertalk"
    public static let arapGatewayNodeID = "gw:arap"

    public let hub: NetworkMapNode
    public let nodes: [NetworkMapNode]
    public let edges: [NetworkMapEdge]
    public let activeFabrics: [NetworkMapFabric]
    public let zones: [String]
    public let deviceCount: Int
    public let zoneCount: Int
    /// Resolved direct `Node A -> Node B` third-party and routed AppleTalk flows.
    public let peerFlows: [NetworkMapResolvedPeerFlow]

    public init(
        hub: NetworkMapNode,
        nodes: [NetworkMapNode],
        edges: [NetworkMapEdge],
        activeFabrics: [NetworkMapFabric],
        zones: [String],
        deviceCount: Int,
        zoneCount: Int,
        peerFlows: [NetworkMapResolvedPeerFlow] = []
    ) {
        self.hub = hub
        self.nodes = nodes
        self.edges = edges
        self.activeFabrics = activeFabrics
        self.zones = zones
        self.deviceCount = deviceCount
        self.zoneCount = zoneCount
        self.peerFlows = peerFlows
    }

    public func node(withID id: String) -> NetworkMapNode? {
        nodes.first { $0.id == id }
    }

    /// All active AppleTalk LAN game lobbies discovered across every node in this snapshot.
    public var activeGameLobbies: [NetworkMapGameLobby] {
        nodes.flatMap(\.gameLobbies)
    }

    /// Returns the worst-case live AEP latency/jitter across active game lobbies hosted on
    /// or behind a Level-2 gateway (`p2pPeer` or `routerGateway`), or `nil` when that gateway
    /// hosts no active game lobbies.
    public func activeGameLobbyLatency(forGatewayID gatewayID: String) -> NetworkMapGameLatencyMetrics? {
        guard let gw = node(withID: gatewayID) else { return nil }
        let childNodes = nodes.filter { $0.parentID == gatewayID && $0.hasActiveGameLobby }
        let hasGames = gw.hasActiveGameLobby || !childNodes.isEmpty
        guard hasGames else { return nil }

        var worst = gw.gameLatency
        for child in childNodes {
            worst = NetworkMapGameLatencyMetrics.worst(worst, child.gameLatency)
            for lobby in child.gameLobbies {
                worst = NetworkMapGameLatencyMetrics.worst(worst, lobby.latency)
            }
        }
        // Fallback to P2P peer connection RTT when an active game lobby is behind a peer
        // and the first AEP Echo probe hasn't landed yet.
        if worst == nil, let peerMs = gw.latencyMs {
            return NetworkMapGameLatencyMetrics(rttMs: Double(peerMs), jitterMs: 0.0, sampleCount: 1)
        }
        return worst
    }

    /// Returns all active game lobbies hosted directly on or behind a Level-2 gateway node.
    public func activeGameLobbies(forGatewayID gatewayID: String) -> [NetworkMapGameLobby] {
        var result: [NetworkMapGameLobby] = []
        if let gw = node(withID: gatewayID) {
            result.append(contentsOf: gw.gameLobbies)
        }
        for child in nodes where child.parentID == gatewayID {
            result.append(contentsOf: child.gameLobbies)
        }
        return result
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
    public let rxPacketCounter: UInt64
    public let txPacketCounter: UInt64

    public init(
        id: String,
        label: String,
        fabric: NetworkMapFabric,
        interfaceName: String,
        networkSummary: String? = nil,
        isActive: Bool = true,
        packetCounter: UInt64 = 0,
        rxPacketCounter: UInt64 = 0,
        txPacketCounter: UInt64 = 0
    ) {
        self.id = id
        self.label = label
        self.fabric = fabric
        self.interfaceName = interfaceName
        self.networkSummary = networkSummary
        self.isActive = isActive
        self.packetCounter = max(packetCounter, rxPacketCounter &+ txPacketCounter)
        self.rxPacketCounter = rxPacketCounter
        self.txPacketCounter = txPacketCounter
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
    public let osVersion: String?
    public let machineType: String?
    public let papProduct: String?
    public let afpVersions: [String]
    public let supportedUAMs: [String]
    public let packetCounter: UInt64
    public let rxPacketCounter: UInt64
    public let txPacketCounter: UInt64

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
        isPrinter: Bool = false,
        osVersion: String? = nil,
        machineType: String? = nil,
        papProduct: String? = nil,
        afpVersions: [String] = [],
        supportedUAMs: [String] = [],
        packetCounter: UInt64 = 0,
        rxPacketCounter: UInt64 = 0,
        txPacketCounter: UInt64 = 0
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
        self.osVersion = osVersion
        self.machineType = machineType
        self.papProduct = papProduct
        self.afpVersions = afpVersions
        self.supportedUAMs = supportedUAMs
        self.packetCounter = max(packetCounter, rxPacketCounter &+ txPacketCounter)
        self.rxPacketCounter = rxPacketCounter
        self.txPacketCounter = txPacketCounter
    }
}

public struct NetworkMapTCPServerInput: Sendable, Equatable {
    public let id: String
    public let name: String
    public let host: String
    public let port: UInt16
    public let transportKind: String // "bonjour" or "slp"
    public let serverSignatureHex: String?
    public let machineType: String?
    public let bonjourDeviceModel: String?
    public let afpVersions: [String]
    public let supportedUAMs: [String]

    public init(
        id: String,
        name: String,
        host: String,
        port: UInt16 = 548,
        transportKind: String = "bonjour",
        serverSignatureHex: String? = nil,
        machineType: String? = nil,
        bonjourDeviceModel: String? = nil,
        afpVersions: [String] = [],
        supportedUAMs: [String] = []
    ) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.transportKind = transportKind
        self.serverSignatureHex = serverSignatureHex
        self.machineType = machineType
        self.bonjourDeviceModel = bonjourDeviceModel
        self.afpVersions = afpVersions
        self.supportedUAMs = supportedUAMs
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
    public let osVersionBCD: UInt32?
    public let osVersion: String?
    public let machineModel: String?
    public let gestaltMachineID: Int32?
    public let macAddress: String?
    public let packetCounter: UInt64
    public let rxPacketCounter: UInt64
    public let txPacketCounter: UInt64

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
        hasPPC: Bool = false,
        osVersionBCD: UInt32? = nil,
        osVersion: String? = nil,
        machineModel: String? = nil,
        gestaltMachineID: Int32? = nil,
        macAddress: String? = nil,
        packetCounter: UInt64 = 0,
        rxPacketCounter: UInt64 = 0,
        txPacketCounter: UInt64 = 0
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
        self.osVersionBCD = osVersionBCD
        self.osVersion = osVersion
        self.machineModel = machineModel
        self.gestaltMachineID = gestaltMachineID
        self.macAddress = macAddress
        self.packetCounter = max(packetCounter, rxPacketCounter &+ txPacketCounter)
        self.rxPacketCounter = rxPacketCounter
        self.txPacketCounter = txPacketCounter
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
    public let hostedServices: [NetworkMapServiceCapability]
    public let hostedAppleTalkNetwork: UInt16?
    public let hostedAppleTalkNode: UInt8?
    public let hostedInterfaceName: String?
    public let hostedAFPServerID: String?
    public let hostedPrinterID: String?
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
        hostedServices: [NetworkMapServiceCapability] = [],
        hostedAppleTalkNetwork: UInt16? = nil,
        hostedAppleTalkNode: UInt8? = nil,
        hostedInterfaceName: String? = nil,
        hostedAFPServerID: String? = nil,
        hostedPrinterID: String? = nil,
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
        self.hostedServices = hostedServices
        self.hostedAppleTalkNetwork = hostedAppleTalkNetwork
        self.hostedAppleTalkNode = hostedAppleTalkNode
        self.hostedInterfaceName = hostedInterfaceName
        self.hostedAFPServerID = hostedAFPServerID
        self.hostedPrinterID = hostedPrinterID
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

/// Observed third-party bus or cross-fabric routed AppleTalk unicast flow `(source -> destination)`
/// fed into ``NetworkMapInput`` to drive direct `Node A -> Node B` packet pulses on the map.
public struct NetworkMapPeerFlowInput: Sendable, Equatable, Codable {
    /// Originating AppleTalk network number (`0` for unnumbered/non-extended links).
    public let sourceNetwork: UInt16
    /// Originating AppleTalk unicast node ID (`1...254`).
    public let sourceNode: UInt8
    /// Destination AppleTalk network number (`0` for unnumbered/non-extended links).
    public let destinationNetwork: UInt16
    /// Destination AppleTalk unicast node ID (`1...254`).
    public let destinationNode: UInt8
    /// Optional interface name scoping unnumbered (`network == 0`) local bus flows;
    /// `nil` for cross-fabric routed flows forwarded by `AppleTalkRouter`.
    public let interfaceName: String?
    /// Monotonic packet count observed for this directed flow.
    public let packetCounter: UInt64

    /// Creates a peer-to-peer flow input.
    public init(
        sourceNetwork: UInt16,
        sourceNode: UInt8,
        destinationNetwork: UInt16,
        destinationNode: UInt8,
        interfaceName: String? = nil,
        packetCounter: UInt64
    ) {
        self.sourceNetwork = sourceNetwork
        self.sourceNode = sourceNode
        self.destinationNetwork = destinationNetwork
        self.destinationNode = destinationNode
        self.interfaceName = interfaceName
        self.packetCounter = packetCounter
    }
}

/// Consolidated pure inputs fed into `NetworkMapSnapshot.build(from:)`.
public struct NetworkMapInput: Sendable, Equatable {
    public var hubName: String
    public var hubAddress: String?
    public var activeHubServices: [String]
    public var hubCapabilities: [NetworkMapServiceCapability]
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
    public var hardwareIconOverrides: [String: VintageHardwareIcon]
    /// Live AEP Echo latency/jitter snapshots keyed by AppleTalk `"net.node"` string.
    public var gameLatencyByNodeKey: [String: NetworkMapGameLatencyMetrics]
    /// Observed third-party bus & cross-fabric routed `(source -> destination)` AppleTalk flows.
    public var peerFlows: [NetworkMapPeerFlowInput]

    public init(
        hubName: String = "AfterTalk",
        hubAddress: String? = nil,
        activeHubServices: [String] = [],
        hubCapabilities: [NetworkMapServiceCapability] = [],
        hubPacketCounter: UInt64 = 0,
        localPorts: [NetworkMapPortInput] = [],
        nbpEntities: [NetworkMapNBPEntityInput] = [],
        tcpServers: [NetworkMapTCPServerInput] = [],
        remoteControlHosts: [NetworkMapRemoteHostInput] = [],
        macIPLeases: [NetworkMapMacIPLeaseInput] = [],
        p2pPeers: [NetworkMapP2PPeerInput] = [],
        routerGateways: [NetworkMapRouterGatewayInput] = [],
        arapClients: [NetworkMapARAPClientInput] = [],
        zones: [String] = [],
        hardwareIconOverrides: [String: VintageHardwareIcon] = [:],
        gameLatencyByNodeKey: [String: NetworkMapGameLatencyMetrics] = [:],
        peerFlows: [NetworkMapPeerFlowInput] = []
    ) {
        self.hubName = hubName
        self.hubAddress = hubAddress
        self.activeHubServices = activeHubServices
        self.hubCapabilities = hubCapabilities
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
        self.hardwareIconOverrides = hardwareIconOverrides
        self.gameLatencyByNodeKey = gameLatencyByNodeKey
        self.peerFlows = peerFlows
    }
}

// MARK: - Topology Builder, OS-Era Icon Resolution & Multi-Service Deduplication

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
        case "laserwriter", "imagewriter", "imagewriter ii", "lq", "imagewriter lq", "deskwriter",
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
    public static func build(from input: NetworkMapInput) -> NetworkMapSnapshot {
        // 1. Level 1 Hub (displays local system's actual display name with AfterTalk icon)
        let cleanHubName = input.hubName.trimmingCharacters(in: .whitespacesAndNewlines)
        let hubSubtitle: String
        if let addr = input.hubAddress, !addr.isEmpty {
            if !input.activeHubServices.isEmpty {
                hubSubtitle = "\(addr) · \(input.activeHubServices.joined(separator: ", "))"
            } else {
                hubSubtitle = "This Computer · \(addr)"
            }
        } else if !input.activeHubServices.isEmpty {
            hubSubtitle = input.activeHubServices.joined(separator: " · ")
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
        struct NodeAddrKey: Hashable {
            let network: UInt16
            let node: UInt8
        }
        var leaseByAddr: [NodeAddrKey: NetworkMapMacIPLeaseInput] = [:]
        for lease in input.macIPLeases {
            leaseByAddr[NodeAddrKey(network: lease.network, node: lease.node)] = lease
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
            var titlePriority: Int
            var capabilities: Set<NetworkMapServiceCapability>
            var rawServiceNames: [String]
            var gameLobbies: [NetworkMapGameLobby]
            var gameLatency: NetworkMapGameLatencyMetrics?
            var afpServerID: String?
            var printerID: String?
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
            let nodeLatency = input.gameLatencyByNodeKey["\(network).\(node)"]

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
                let nodeLatency = input.gameLatencyByNodeKey["\(entity.network).\(entity.node)"]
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
            let addrKey = NodeAddrKey(network: lease.network, node: lease.node)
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
                subtitle: "\(hostDisplay) · AFP",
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
                subtitle: capText.isEmpty ? hostStr : "\(hostStr) · \(capText)",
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
            let subtitle = capsLabel.isEmpty ? addrStr : "\(addrStr) · \(capsLabel)"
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

        // 4. Level 2 Local Ports — strictly active-only & populated (hide inactive/empty ports!)
        let populatedPortIDs = Set(localDeviceNodes.compactMap(\.parentID))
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
            // - `TCP/IP` (no `· Bonjour` suffix)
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

            let countWord = childDevices.count == 1 ? "1 device" : "\(childDevices.count) devices"
            let portSub: String
            if let summary = port.networkSummary, !summary.isEmpty {
                portSub = port.interfaceName.isEmpty ? "\(summary) · \(countWord)" : "\(port.interfaceName) · \(summary)"
            } else if !port.interfaceName.isEmpty && port.fabric != .tcpIP {
                portSub = "\(port.interfaceName) · \(countWord)"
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
                    return "\(mode) · \(ms) ms"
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
                for rz in peer.remoteZones.sorted() {
                    let rzID = "remzone:\(peerNodeID):\(rz.lowercased())"
                    let rzNode = NetworkMapNode(
                        id: rzID,
                        kind: .remoteDevice,
                        fabric: .p2p,
                        icon: .macSystem7,
                        title: rz,
                        subtitle: "Remote Zone · P2P",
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

        // 6. Level 2 RTMP Multi-Hop Routers / AURP Tunnels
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
                return first.start == first.end ? "Net \(first.start)" : "Net \(first.start)–\(first.end)"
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
            // Remote/tunneled AURP router trunk stub is dashed; local non-tunneled RTMP router stays solid!
            edges.append(NetworkMapEdge(
                id: "edge:\(Self.hubNodeID)->\(gwNodeID)",
                fromNodeID: Self.hubNodeID,
                toNodeID: gwNodeID,
                fabric: .router,
                isTrunk: true,
                style: router.isAURP ? .dashed : .solid,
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
                        isTrunk: false,
                        style: .solid,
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
                        icon: .macSystem7,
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
                        isTrunk: false,
                        style: .solid,
                        packetCounter: router.packetCounter
                    ))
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
                    subtitle: subParts.isEmpty ? "Dial-In Client" : subParts.joined(separator: " · "),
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
        let orderedZones = zonesSet.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        let discoveredDeviceCount = nodes.filter { $0.kind.isDevice }.count

        // 8. Resolve observed third-party bus and cross-fabric routed AppleTalk flows onto
        //    rendered node IDs (preferring exact `(network, node)` + interface match, with
        //    network `0` wildcard fallback for non-extended LocalTalk/LToUDP links).
        let resolvedPeerFlows = resolvePeerFlows(input.peerFlows, against: nodes)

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

// MARK: - Orthogonal Geometry & Strict 3-Level Tree Layout Engine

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

/// Crisp 5x5 pixel square junction/tap dot placed at device tap points along a fabric bus spine
/// and at interior T/cross split junctions along the neutral hub distribution trunk (keeping outer
/// 90° elbows clean).
public struct NetworkMapTapDot: Equatable, Sendable, Codable {
    public let x: Double
    public let y: Double
    public let fabric: NetworkMapFabric
    /// True when this dot sits on the neutral hub distribution trunk (rendered with `trunkColor`).
    public let isTrunk: Bool

    public init(x: Double, y: Double, fabric: NetworkMapFabric, isTrunk: Bool = false) {
        self.x = x
        self.y = y
        self.fabric = fabric
        self.isTrunk = isTrunk
    }
}

/// Routed orthogonal wire segment guaranteed to be strictly horizontal or vertical.
public struct NetworkMapEdgeLayout: Identifiable, Equatable, Sendable, Codable {
    public let id: String
    public let edge: NetworkMapEdge
    public let points: [NetworkMapPoint]
    public let tapStart: Bool

    public init(
        id: String? = nil,
        edge: NetworkMapEdge,
        points: [NetworkMapPoint],
        tapStart: Bool = false
    ) {
        self.id = id ?? edge.id
        self.edge = edge
        self.points = points
        self.tapStart = tapStart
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

/// Complete deterministic layout produced by `NetworkMapLayoutEngine.layout(snapshot:orientation:)`.
public struct NetworkMapLayout: Equatable, Sendable, Codable {
    public let orientation: NetworkMapOrientation
    public let nodes: [NetworkMapNodeLayout]
    public let edges: [NetworkMapEdgeLayout]
    public let tapDots: [NetworkMapTapDot]
    public let pulsePathsByNodeID: [String: [NetworkMapPoint]]
    public let bounds: NetworkMapRect

    public init(
        orientation: NetworkMapOrientation = .topDown,
        nodes: [NetworkMapNodeLayout],
        edges: [NetworkMapEdgeLayout],
        tapDots: [NetworkMapTapDot] = [],
        pulsePathsByNodeID: [String: [NetworkMapPoint]] = [:],
        bounds: NetworkMapRect
    ) {
        self.orientation = orientation
        self.nodes = nodes
        self.edges = edges
        self.tapDots = tapDots
        self.pulsePathsByNodeID = pulsePathsByNodeID
        self.bounds = bounds
    }

    /// Returns the exact 90° orthogonal path from the Level-1 hub to `nodeID` (for packet pulses).
    public func wirePath(fromHubTo nodeID: String) -> [NetworkMapPoint]? {
        pulsePathsByNodeID[nodeID]
    }

    /// Computes the exact shortest 90° orthogonal wire path along the drawn edges between
    /// `fromNodeID` and `toNodeID` by splicing their Hub-rooted paths at their deepest shared
    /// orthogonal junction (handling both exact shared vertices and perpendicular taps branching
    /// off the same horizontal or vertical fabric bus spine).
    ///
    /// - Same-fabric devices (e.g., two Macs sharing an EtherTalk vertical spine or horizontal
    ///   bus row) glide directly along their shared spine (`A -> tapA -> tapB -> B`) without ever
    ///   climbing up to the gateway card or AfterTalk Hub.
    /// - Cross-fabric devices (e.g., local EtherTalk Mac <-> remote P2P peer Mac or LocalTalk Mac)
    ///   splice cleanly through their lowest common junction on the Hub trunk (`A -> gwA -> trunk -> gwB -> B`).
    /// - Returns `nil` if either node has no wire path or `fromNodeID == toNodeID`.
    public func wirePath(fromNodeID: String, toNodeID: String) -> [NetworkMapPoint]? {
        guard fromNodeID != toNodeID else { return nil }
        if fromNodeID == NetworkMapSnapshot.hubNodeID {
            return wirePath(fromHubTo: toNodeID)
        }
        if toNodeID == NetworkMapSnapshot.hubNodeID {
            return wirePath(fromHubTo: fromNodeID).map { Array($0.reversed()) }
        }
        guard let rawA = pulsePathsByNodeID[fromNodeID],
              let rawB = pulsePathsByNodeID[toNodeID] else {
            return nil
        }

        let pathA = NetworkMapLayoutEngine.simplifyOrthogonal(rawA)
        let pathB = NetworkMapLayoutEngine.simplifyOrthogonal(rawB)
        let eps = 0.001
        guard pathA.count >= 2,
              pathB.count >= 2,
              abs(pathA[0].x - pathB[0].x) < eps,
              abs(pathA[0].y - pathB[0].y) < eps else {
            return nil
        }

        // Advance along both Hub-rooted polylines while their current orthogonal segments
        // travel along the exact same axis-aligned ray, stopping at the deepest shared junction.
        var i = 0
        var j = 0
        var cur = pathA[0]

        while i < pathA.count - 1 && j < pathB.count - 1 {
            let nextA = pathA[i + 1]
            let nextB = pathB[j + 1]
            let dxA = nextA.x - cur.x
            let dyA = nextA.y - cur.y
            let dxB = nextB.x - cur.x
            let dyB = nextB.y - cur.y

            let aHoriz = abs(dyA) < eps && abs(dxA) >= eps
            let aVert = abs(dxA) < eps && abs(dyA) >= eps
            let bHoriz = abs(dyB) < eps && abs(dxB) >= eps
            let bVert = abs(dxB) < eps && abs(dyB) >= eps

            let sameHoriz = aHoriz && bHoriz && ((dxA > 0 && dxB > 0) || (dxA < 0 && dxB < 0))
            let sameVert = aVert && bVert && ((dyA > 0 && dyB > 0) || (dyA < 0 && dyB < 0))

            if sameHoriz {
                let lenA = abs(dxA)
                let lenB = abs(dxB)
                let step = min(lenA, lenB)
                let sign = dxA > 0 ? 1.0 : -1.0
                cur = NetworkMapPoint(x: cur.x + sign * step, y: cur.y)
                if abs(lenA - step) < eps { i += 1 }
                if abs(lenB - step) < eps { j += 1 }
            } else if sameVert {
                let lenA = abs(dyA)
                let lenB = abs(dyB)
                let step = min(lenA, lenB)
                let sign = dyA > 0 ? 1.0 : -1.0
                cur = NetworkMapPoint(x: cur.x, y: cur.y + sign * step)
                if abs(lenA - step) < eps { i += 1 }
                if abs(lenB - step) < eps { j += 1 }
            } else {
                break
            }
        }

        var suffixA: [NetworkMapPoint] = [cur]
        if i + 1 < pathA.count {
            suffixA.append(contentsOf: pathA[(i + 1)...])
        }
        var suffixB: [NetworkMapPoint] = [cur]
        if j + 1 < pathB.count {
            suffixB.append(contentsOf: pathB[(j + 1)...])
        }

        let spliced = NetworkMapLayoutEngine.simplifyOrthogonal(Array(suffixA.reversed()) + suffixB)
        return spliced.count >= 2 ? spliced : nil
    }

    /// Evaluates a point along an arbitrary orthogonal polyline at normalized parameter `t ∈ [0, 1]`.
    public static func interpolate(path: [NetworkMapPoint], at t: Double) -> NetworkMapPoint {
        guard let first = path.first else { return NetworkMapPoint(x: 0, y: 0) }
        guard path.count >= 2 else { return first }
        var total = 0.0
        for i in 0..<(path.count - 1) {
            let dx = path[i + 1].x - path[i].x
            let dy = path[i + 1].y - path[i].y
            total += (dx * dx + dy * dy).squareRoot()
        }
        guard total > 0.001 else { return first }
        let clamped = min(max(t, 0.0), 1.0)
        let target = total * clamped
        var walked = 0.0
        for i in 0..<(path.count - 1) {
            let p0 = path[i]
            let p1 = path[i + 1]
            let dx = p1.x - p0.x
            let dy = p1.y - p0.y
            let seg = (dx * dx + dy * dy).squareRoot()
            if seg > 0.0001 && walked + seg >= target {
                let frac = (target - walked) / seg
                return NetworkMapPoint(x: p0.x + dx * frac, y: p0.y + dy * frac)
            }
            walked += seg
        }
        return path.last ?? first
    }
}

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
        let edgeByToID = Dictionary(uniqueKeysWithValues: snapshot.edges.map { ($0.toNodeID, $0) })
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
        let edgeByToID = Dictionary(uniqueKeysWithValues: snapshot.edges.map { ($0.toNodeID, $0) })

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
