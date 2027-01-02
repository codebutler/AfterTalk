// NetworkMapModel.swift
// AfterTalkClient
//
// Pure-Swift live topology model for AfterTalk's interactive Network Map v2
// (zero SwiftImGui / UI dependencies).
//
// Spatial architecture (Strict 3-Level Orthogonal Tree — Top-Down & Left-to-Right):
// - Level 1: Local system hub card (actual host/server display name with AfterTalk icon
//   and frameless active service icons).
// - Level 2: Active Ports / Connected P2P Peers / Routers / ARAP Dial-In gateways.
//   Clean labels (`EtherTalk`, `LocalTalk`, `TCP/IP`, `ARAP Dial-In`, peer/router names;
//   interface suffix appended only when 2+ active ports share the same fabric).
// - Level 3: Active devices hanging cleanly from their Level-2 gateway.

public import Foundation
import PAPProtocol

// MARK: - Persisted Main Window View Mode & Map Orientation

/// Active body view inside the expanded main AfterTalk window.
public enum MainWindowViewMode: String, CaseIterable, Codable, Sendable, Hashable {
    case map
    case chooser

    /// `UserDefaults` key storing the persisted main window view mode.
    public static let userDefaultsKey = "AfterTalkGUI.MainWindowViewMode.v1"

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
    case tunnelGroup
    case zone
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
    case chat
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
        case .chat: return "Chat"
        case .router: return "Router"
        case .p2p: return "P2P"
        case .workstation: return "Mac"
        case .other: return "NBP"
        }
    }

    /// Full human-readable service name for hover tooltips and Get Info.
    public var displayName: String {
        switch self {
        case .afp: return "AppleShare"
        case .pap: return "PAP Printing"
        case .ana: return "Remote Control"
        case .timbuktu: return "Timbuktu Remote Control"
        case .game: return "LAN Game Lobby"
        case .ppc: return "Program Linking (PPC)"
        case .macIP: return "MacIP IPv4 Gateway"
        case .time: return "TimeLord Time Server"
        case .chat: return "Chat Room"
        case .router: return "AppleTalk Router"
        case .p2p: return "Peer Sharing"
        case .workstation: return "Vintage Mac"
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
        case .chat: return 8
        case .router: return 9
        case .p2p: return 10
        case .workstation: return 11
        case .other: return 12
        }
    }
}

/// What a Network Map node is, which also says where it is in the tree.
public enum NetworkMapNodeKind: String, Codable, Sendable, Hashable {
    /// Level 1: Local system hub card.
    case hub
    /// Level 2: Local LAN port gateway (`EtherTalk`, `LocalTalk`, `TCP/IP`).
    case localPort
    /// Level 2: Active connected P2P WebRTC peer gateway.
    case p2pPeer
    /// A router: an AURP tunnel at Level 2, or a router found by RTMP below the local port it is attached to.
    case routerGateway
    /// Level 2: Active ARAP / PPP Dial-In gateway.
    case arapGateway
    /// Level 2: All AURP tunnels in one item, when there are many.
    case tunnelGroup
    /// A zone below a `tunnelGroup` or a `routerGateway`, with its devices below it.
    case zone
    /// Level 3: Local LAN device hanging from a `localPort`.
    case localDevice
    /// Level 3: Remote device or zone hanging from a `p2pPeer` or `routerGateway`.
    case remoteDevice
    /// Level 3: Active ARAP / PPP Dial-In client hanging from `arapGateway`.
    case arapClient

    /// Whether this node leads to a network: a port, peer, router, dial-in server or group of tunnels.
    public var isGateway: Bool {
        switch self {
        case .localPort, .p2pPeer, .routerGateway, .arapGateway, .tunnelGroup:
            return true
        case .hub, .zone, .localDevice, .remoteDevice, .arapClient:
            return false
        }
    }

    /// Whether this node sits at Level 3 (endpoint device / printer / dial-in client).
    public var isDevice: Bool {
        switch self {
        case .localDevice, .remoteDevice, .arapClient:
            return true
        case .hub, .localPort, .p2pPeer, .routerGateway, .arapGateway, .tunnelGroup, .zone:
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
    /// The node that this one hangs from, `nil` for the hub.
    public internal(set) var parentID: String?
    /// Whether the nodes below this one are shown. `nil` for a node that can't be closed.
    public internal(set) var isOpen: Bool?
    /// The names of the tunnels that a `tunnelGroup` stands for.
    public let tunnelNames: [String]
    public let isOnline: Bool
    public let packetCounter: UInt64
    public let rxPacketCounter: UInt64
    public let txPacketCounter: UInt64

    // Linked source identifiers for 1-click GUI actions
    public let afpServerID: String?
    public let afpTransportKind: String?
    public let printerID: String?
    public let chatRoomID: String?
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
        isOpen: Bool? = nil,
        tunnelNames: [String] = [],
        isOnline: Bool = true,
        packetCounter: UInt64 = 0,
        rxPacketCounter: UInt64 = 0,
        txPacketCounter: UInt64 = 0,
        afpServerID: String? = nil,
        afpTransportKind: String? = nil,
        printerID: String? = nil,
        chatRoomID: String? = nil,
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
        self.isOpen = isOpen
        self.tunnelNames = tunnelNames
        self.isOnline = isOnline
        self.packetCounter = max(packetCounter, rxPacketCounter &+ txPacketCounter)
        self.rxPacketCounter = rxPacketCounter
        self.txPacketCounter = txPacketCounter
        self.afpServerID = afpServerID
        self.afpTransportKind = afpTransportKind
        self.printerID = printerID
        self.chatRoomID = chatRoomID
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

    /// Whether AfterTalk can print to this node. Its printers may be of a kind without a driver
    /// (``PrinterDrivers``), which only Macs with that printer's own driver can use.
    public var canPrint: Bool {
        guard supportsPrinting else { return false }
        let printers = rawServiceNames.filter { ClassicPrinterType.from(nbpType: $0) != nil }
        return printers.isEmpty || printers.contains { PrinterDrivers.driver(forNBPType: $0) != nil }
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
        guard kind != .zone, !kind.isGateway || kind == .p2pPeer else { return [] }
        if isDedicatedPrinter { return [] }

        var result: [NetworkMapServiceCapability] = []
        var sawRemote = false
        let ordered = services.sorted { $0.sortRank < $1.sortRank }
        for svc in ordered {
            switch svc {
            case .afp, .pap, .game, .ppc, .macIP, .time, .chat, .router, .p2p:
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
    /// Fabric color used to render the traveling 5×5pt square packet pulse.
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
    public static let tunnelGroupNodeID = "gw:tunnels"
    /// What the item with all AURP tunnels is called until the user names it.
    public static let defaultTunnelGroupName = "AURP Tunnels"

    public let hub: NetworkMapNode
    public let nodes: [NetworkMapNode]
    public let edges: [NetworkMapEdge]
    public let activeFabrics: [NetworkMapFabric]
    public let zones: [String]
    public let deviceCount: Int
    public let zoneCount: Int
    /// Resolved direct `Node A -> Node B` third-party and routed AppleTalk flows.
    public let peerFlows: [NetworkMapResolvedPeerFlow]
    /// The parent of each node, without the hub's children.
    private let parentByID: [String: String]
    /// The closed node that stands for each hidden node.
    private let closedNodeByHiddenID: [String: String]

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

        var parents: [String: String] = [:]
        for node in nodes {
            if let parentID = node.parentID, parentID != hub.id { parents[node.id] = parentID }
        }
        parentByID = parents
        let closed = Set(nodes.filter { $0.isOpen == false }.map(\.id))
        var hidden: [String: String] = [:]
        if !closed.isEmpty {
            for node in nodes {
                // The outermost closed node is the one that is visible.
                if let shown = Self.ancestors(of: node.id, in: parents).last(where: closed.contains) {
                    hidden[node.id] = shown
                }
            }
        }
        closedNodeByHiddenID = hidden
    }

    /// The nodes above `nodeID`, the nearest first, without the hub.
    public func ancestors(of nodeID: String) -> [String] {
        Self.ancestors(of: nodeID, in: parentByID)
    }

    private static func ancestors(of nodeID: String, in parents: [String: String]) -> [String] {
        var result: [String] = []
        var current = nodeID
        while let parent = parents[current], !result.contains(parent) {
            result.append(parent)
            current = parent
        }
        return result
    }

    /// `nodeID`, or the closed node that hides it.
    public func shownNodeID(for nodeID: String) -> String {
        closedNodeByHiddenID[nodeID] ?? nodeID
    }

    /// Whether `nodeID` is inside a closed node.
    public func isHidden(_ nodeID: String) -> Bool {
        closedNodeByHiddenID[nodeID] != nil
    }

    /// The devices anywhere below a node.
    public func devices(below nodeID: String) -> [NetworkMapNode] {
        nodes.filter { $0.kind.isDevice && ancestors(of: $0.id).contains(nodeID) }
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
        let childNodes = devices(below: gatewayID).filter(\.hasActiveGameLobby)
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
        for child in devices(below: gatewayID) {
            result.append(contentsOf: child.gameLobbies)
        }
        return result
    }
}
