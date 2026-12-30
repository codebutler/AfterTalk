// NetworkMapModel.swift
// AfterTalkClient
//
// Pure-Swift live topology model and recursive N-level orthogonal tree layout engine
// for AfterTalk's interactive Network Map (zero SwiftImGui / UI dependencies).
//
// Spatial architecture (Recursive N-Level Orthogonal Tree — Top-Down & Left-to-Right):
// - Depth 0 (Level 1): Local system hub card (actual host/server display name with
//   AfterTalk icon and frameless active service icons).
// - Depth 1 (Level 2): Active local ports (`EtherTalk`, `LocalTalk`, `TCP/IP`), connected
//   P2P peers, AURP gateways, and ARAP Dial-In gateways. Clean labels append an interface
//   suffix only when 2+ active ports share the same fabric.
// - Depth 2+ (Level 3..N): Direct local devices, RTMP-discovered `nextIR` downstream
//   routers and hardware LocalTalk bridges (e.g. Apple Internet Router, GatorBox,
//   Kinetics FastPath, LocalTalk-bridging Quadras) attached beneath the local fabric port
//   they were learned on, chained multi-hop sub-routers, collapsible external/AURP/GlobalTalk
//   zone groups, collapsible multi-fabric P2P peer zones, and remote devices nested cleanly
//   to arbitrary depth.
//
// Invariants enforced by `NetworkMapLayoutEngine`:
// 1. Every polyline segment in every edge and pulse path is strictly horizontal or vertical
//    (`abs(p1.x - p2.x) < 0.001 || abs(p1.y - p2.y) < 0.001`) — ZERO diagonals.
// 2. No two node bounding boxes ever overlap for any topology depth or size.
// 3. Zero visual regression for simple 3-level topologies (identical metrics, spacing,
//    single-fabric horizontal bus row, center snap-align, wires, and tap dots).
// 4. Active-only topology: disconnected/offline P2P peers and inactive/empty ports
//    are strictly hidden.
// 5. Collapsible intermediate branches hide their subtrees cleanly while preserving
//    orthogonal packet pulse routing to/from the nearest visible collapsed ancestor.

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
    case zoneGroup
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

/// Topological placement category of a Network Map node across the recursive N-level tree.
public enum NetworkMapNodeKind: String, Codable, Sendable, Hashable {
    /// Depth 0: Local system hub card.
    case hub
    /// Depth 1: Local LAN port gateway (`EtherTalk`, `LocalTalk`, `TCP/IP`).
    case localPort
    /// Depth 1: Active connected P2P WebRTC peer gateway.
    case p2pPeer
    /// Depth 1+: Active AURP tunnel gateway (depth 1) or downstream RTMP `nextIR` router /
    /// hardware LocalTalk bridge (depth 2+, nested beneath its parent fabric port or upstream router).
    case routerGateway
    /// Depth 1: Active ARAP / PPP Dial-In gateway.
    case arapGateway
    /// Depth 2+: Collapsible intermediate AppleTalk zone or remote-fabric group
    /// (e.g., GlobalTalk / AURP remote zone, multi-zone campus router zone, or multi-fabric P2P zone).
    case zoneGroup
    /// Leaf device hanging from a local fabric port.
    case localDevice
    /// Remote leaf device hanging from a `p2pPeer`, `routerGateway`, or `zoneGroup`.
    case remoteDevice
    /// Active ARAP / PPP Dial-In client hanging from `arapGateway`.
    case arapClient

    /// Whether this node is a transport, peer, router, or dial-in gateway (depth 1 or downstream router).
    public var isGateway: Bool {
        switch self {
        case .localPort, .p2pPeer, .routerGateway, .arapGateway:
            return true
        case .hub, .zoneGroup, .localDevice, .remoteDevice, .arapClient:
            return false
        }
    }

    /// Whether this node is any non-hub intermediate branch container (gateway, downstream router, or zone group).
    public var isBranch: Bool {
        switch self {
        case .localPort, .p2pPeer, .routerGateway, .arapGateway, .zoneGroup:
            return true
        case .hub, .localDevice, .remoteDevice, .arapClient:
            return false
        }
    }

    /// Whether this node is a leaf endpoint device / printer / dial-in client.
    public var isDevice: Bool {
        switch self {
        case .localDevice, .remoteDevice, .arapClient:
            return true
        case .hub, .localPort, .p2pPeer, .routerGateway, .arapGateway, .zoneGroup:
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
    /// Zero-based depth in the recursive topology tree (`0` = Hub, `1` = top-level port/peer/gateway,
    /// `2` = local device / downstream router / zone group, `3+` = deeper routed devices/zones/sub-routers).
    public let depth: Int
    /// Whether this intermediate branch node exposes a Classic Mac Platinum disclosure triangle
    /// to collapse/expand its subtree.
    public let isCollapsible: Bool
    /// Smart default collapsed state when the user has not explicitly toggled this node
    /// (e.g., `true` for GlobalTalk/AURP remote zones and large multi-zone gateways).
    public let defaultCollapsed: Bool
    /// Total leaf device descendants in this node's subtree (even when collapsed).
    public let descendantDeviceCount: Int
    /// Total intermediate zone-group descendants in this node's subtree.
    public let descendantZoneCount: Int
    /// Total downstream router/bridge descendants in this node's subtree.
    public let descendantRouterCount: Int
    /// Compact Classic Mac comma-delimited summary shown inside a collapsed branch card
    /// (e.g., `"6 zones, 24 hosts"` or `"4 devices"` — never middots).
    public let collapsedSummary: String?
    /// Optional fabric override for this node's outgoing child spine (e.g., `.localTalk` for a
    /// GatorBox / Kinetics FastPath / LocalTalk-bridging Quadra sitting on EtherTalk).
    public let downstreamFabric: NetworkMapFabric?
    /// True when this router node represents a detected hardware LocalTalk/EtherTalk bridge.
    public let isHardwareBridge: Bool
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
        depth: Int = 0,
        isCollapsible: Bool = false,
        defaultCollapsed: Bool = false,
        descendantDeviceCount: Int = 0,
        descendantZoneCount: Int = 0,
        descendantRouterCount: Int = 0,
        collapsedSummary: String? = nil,
        downstreamFabric: NetworkMapFabric? = nil,
        isHardwareBridge: Bool = false,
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
        self.depth = depth
        self.isCollapsible = isCollapsible
        self.defaultCollapsed = defaultCollapsed
        self.descendantDeviceCount = descendantDeviceCount
        self.descendantZoneCount = descendantZoneCount
        self.descendantRouterCount = descendantRouterCount
        self.collapsedSummary = collapsedSummary
        self.downstreamFabric = downstreamFabric
        self.isHardwareBridge = isHardwareBridge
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
        guard !kind.isBranch || kind == .p2pPeer else { return [] }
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

    public let hub: NetworkMapNode
    public let nodes: [NetworkMapNode]
    public let edges: [NetworkMapEdge]
    public let activeFabrics: [NetworkMapFabric]
    public let zones: [String]
    public let deviceCount: Int
    public let zoneCount: Int
    /// Maximum zero-based tree depth present in this snapshot (`0` = hub only, `2` = classic 3-level,
    /// `3+` = 4+ level recursive topology with downstream routers, bridges, or zone groups).
    public let maxDepth: Int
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
        maxDepth: Int? = nil,
        peerFlows: [NetworkMapResolvedPeerFlow] = []
    ) {
        self.hub = hub
        self.nodes = nodes
        self.edges = edges
        self.activeFabrics = activeFabrics
        self.zones = zones
        self.deviceCount = deviceCount
        self.zoneCount = zoneCount
        self.maxDepth = maxDepth ?? (nodes.map(\.depth).max() ?? 0)
        self.peerFlows = peerFlows
    }

    public func node(withID id: String) -> NetworkMapNode? {
        nodes.first { $0.id == id }
    }

    /// Returns the direct children of `nodeID` in this snapshot.
    public func children(of nodeID: String) -> [NetworkMapNode] {
        nodes.filter { $0.parentID == nodeID }
    }

    /// Returns all descendants of `nodeID` in breadth-first order (cycle-safe).
    public func descendants(of nodeID: String) -> [NetworkMapNode] {
        var childrenMap: [String: [NetworkMapNode]] = [:]
        for n in nodes {
            if let pid = n.parentID {
                childrenMap[pid, default: []].append(n)
            }
        }
        var result: [NetworkMapNode] = []
        var visited: Set<String> = [nodeID]
        var queue = childrenMap[nodeID] ?? []
        var head = 0
        while head < queue.count {
            let cur = queue[head]
            head += 1
            guard visited.insert(cur.id).inserted else { continue }
            result.append(cur)
            if let next = childrenMap[cur.id] {
                queue.append(contentsOf: next)
            }
        }
        return result
    }

    /// Computes the active set of collapsed node IDs from each node's `defaultCollapsed` smart default
    /// combined with explicit per-node user `overrides` (`true` = collapsed, `false` = expanded).
    public func resolvedCollapsedNodeIDs(overrides: [String: Bool] = [:]) -> Set<String> {
        var result = Set<String>()
        for n in nodes where n.isCollapsible {
            if overrides[n.id] ?? n.defaultCollapsed {
                result.insert(n.id)
            }
        }
        return result
    }

    /// All active AppleTalk LAN game lobbies discovered across every node in this snapshot.
    public var activeGameLobbies: [NetworkMapGameLobby] {
        nodes.flatMap(\.gameLobbies)
    }

    /// Returns the worst-case live AEP latency/jitter across active game lobbies hosted on
    /// or anywhere beneath a gateway/branch (`p2pPeer`, `routerGateway`, or `zoneGroup`),
    /// or `nil` when that subtree hosts no active game lobbies.
    public func activeGameLobbyLatency(forGatewayID gatewayID: String) -> NetworkMapGameLatencyMetrics? {
        guard let gw = node(withID: gatewayID) else { return nil }
        let descNodes = descendants(of: gatewayID).filter(\.hasActiveGameLobby)
        let hasGames = gw.hasActiveGameLobby || !descNodes.isEmpty
        guard hasGames else { return nil }

        var worst = gw.gameLatency
        for child in descNodes {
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

    /// Returns all active game lobbies hosted directly on or anywhere beneath a gateway/branch node.
    public func activeGameLobbies(forGatewayID gatewayID: String) -> [NetworkMapGameLobby] {
        var result: [NetworkMapGameLobby] = []
        if let gw = node(withID: gatewayID) {
            result.append(contentsOf: gw.gameLobbies)
        }
        for desc in descendants(of: gatewayID) {
            result.append(contentsOf: desc.gameLobbies)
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
    /// Optional per-zone remote transport fabric hints (e.g. `"Studio" -> .etherTalk`, `"Workshop" -> .localTalk`)
    /// used to render distinct local fabric groups when a multi-fabric P2P peer is expanded.
    public let remoteFabricByZone: [String: NetworkMapFabric]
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
        remoteFabricByZone: [String: NetworkMapFabric] = [:],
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
        self.remoteFabricByZone = remoteFabricByZone
        self.hostedServices = hostedServices
        self.hostedAppleTalkNetwork = hostedAppleTalkNetwork
        self.hostedAppleTalkNode = hostedAppleTalkNode
        self.hostedInterfaceName = hostedInterfaceName
        self.hostedAFPServerID = hostedAFPServerID
        self.hostedPrinterID = hostedPrinterID
        self.packetCounter = packetCounter
    }
}

/// Per-route RTMP / AURP breakdown passed on ``NetworkMapRouterGatewayInput`` so multi-zone
/// and multi-hop AppleTalk topologies can preserve per-zone hop counts and network ranges
/// (*Inside AppleTalk, 2nd Ed.*, Ch. 5 RTMP pp. 5-8–5-11 & Ch. 8 ZIP pp. 8-4–8-22; RFC 1504 AURP).
public struct NetworkMapRouterRouteInput: Sendable, Equatable, Codable {
    public let rangeStart: UInt16
    public let rangeEnd: UInt16
    public let hops: Int
    public let zones: [String]
    public let isExtended: Bool
    public let nextHopAddress: String?

    public init(
        rangeStart: UInt16,
        rangeEnd: UInt16,
        hops: Int = 1,
        zones: [String] = [],
        isExtended: Bool = true,
        nextHopAddress: String? = nil
    ) {
        self.rangeStart = rangeStart
        self.rangeEnd = rangeEnd
        self.hops = hops
        self.zones = zones
        self.isExtended = isExtended
        self.nextHopAddress = nextHopAddress
    }
}

public struct NetworkMapRouterGatewayInput: Sendable, Equatable {
    public let id: String
    public let label: String
    public let isAURP: Bool
    public let portID: String
    /// Local interface name on which a downstream RTMP `nextIR` router or hardware bridge
    /// was learned (e.g. `"en0"`, `"udp://127.0.0.1:15000"`). When non-AURP, the router
    /// attaches beneath that local fabric port rather than directly beneath the Level-1 Hub.
    public let parentInterfaceName: String?
    /// Explicit parent node ID (e.g., `"router:<upstreamID>"` or `"port:..."`) for chained
    /// multi-hop N-level router hierarchies.
    public let parentNodeID: String?
    /// Optional downstream fabric bridged by this router/bridge (e.g. `.localTalk` for a
    /// GatorBox, Kinetics FastPath, or LocalTalk-bridging Quadra sitting on EtherTalk).
    public let downstreamFabric: NetworkMapFabric?
    /// True when this router represents a detected hardware LocalTalk/EtherTalk bridge.
    public let isHardwareBridge: Bool
    public let nextHopAddress: String?
    public let hopCount: Int
    public let networkRanges: [(start: UInt16, end: UInt16)]
    public let zones: [String]
    public let routeEntries: [NetworkMapRouterRouteInput]
    public let packetCounter: UInt64

    public init(
        id: String,
        label: String,
        isAURP: Bool,
        portID: String,
        parentInterfaceName: String? = nil,
        parentNodeID: String? = nil,
        downstreamFabric: NetworkMapFabric? = nil,
        isHardwareBridge: Bool = false,
        nextHopAddress: String? = nil,
        hopCount: Int = 1,
        networkRanges: [(start: UInt16, end: UInt16)] = [],
        zones: [String] = [],
        routeEntries: [NetworkMapRouterRouteInput] = [],
        packetCounter: UInt64 = 0
    ) {
        self.id = id
        self.label = label
        self.isAURP = isAURP
        self.portID = portID
        self.parentInterfaceName = parentInterfaceName
        self.parentNodeID = parentNodeID
        self.downstreamFabric = downstreamFabric
        self.isHardwareBridge = isHardwareBridge
        self.nextHopAddress = nextHopAddress
        self.hopCount = hopCount
        self.networkRanges = networkRanges
        self.zones = zones
        self.routeEntries = routeEntries
        self.packetCounter = packetCounter
    }

    public static func == (lhs: NetworkMapRouterGatewayInput, rhs: NetworkMapRouterGatewayInput) -> Bool {
        lhs.id == rhs.id
            && lhs.label == rhs.label
            && lhs.isAURP == rhs.isAURP
            && lhs.portID == rhs.portID
            && lhs.parentInterfaceName == rhs.parentInterfaceName
            && lhs.parentNodeID == rhs.parentNodeID
            && lhs.downstreamFabric == rhs.downstreamFabric
            && lhs.isHardwareBridge == rhs.isHardwareBridge
            && lhs.nextHopAddress == rhs.nextHopAddress
            && lhs.hopCount == rhs.hopCount
            && lhs.zones == rhs.zones
            && lhs.routeEntries == rhs.routeEntries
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
            // Prefer the most specific router claiming `network` (e.g., a deeper child router
            // with explicit `parentNodeID` or narrower network range beats a coarse upstream summary).
            let rangeMatches = activeRouterGateways.filter { gw in
                gw.networkRanges.contains { network >= $0.start && network <= $0.end }
            }
            if !rangeMatches.isEmpty {
                let best = rangeMatches.min { a, b in
                    let aChild = a.parentNodeID != nil
                    let bChild = b.parentNodeID != nil
                    if aChild != bChild { return aChild }
                    let aSpan = a.networkRanges.reduce(0) { $0 + Int($1.end &- $1.start) + 1 }
                    let bSpan = b.networkRanges.reduce(0) { $0 + Int($1.end &- $1.start) + 1 }
                    if aSpan != bSpan { return aSpan < bSpan }
                    if a.hopCount != b.hopCount { return a.hopCount > b.hopCount }
                    return a.id < b.id
                }
                if let best { return best }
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

        // 4. Resolve downstream RTMP / hardware bridge router parent bindings BEFORE selecting
        //    populated local ports so local ports that only carry a downstream router still appear,
        //    and deduplicate any local NBP entity sitting at the exact `nextIR` address of a router.
        let allRouters = activeRouterGateways + dynamicRouterGateways.values.sorted { $0.id < $1.id }
        let routerByID = Dictionary(uniqueKeysWithValues: allRouters.map { ($0.id, $0) })

        func parseAppleTalkNetNode(_ raw: String?) -> (network: UInt16, node: UInt8)? {
            guard let raw else { return nil }
            let parts = raw.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ".")
            guard parts.count >= 2,
                  let net = UInt16(parts[0]),
                  let nd = UInt8(parts[1]) else {
                return nil
            }
            return (net, nd)
        }

        func isHardwareBridgeLabel(_ title: String, rawServices: [String]) -> Bool {
            let lowerTitle = title.lowercased()
            let keywords = [
                "gatorbox", "fastpath", "kinetics", "localtalk bridge", "apple internet router",
                "air router", "asantetalk", "daynaport", "shiva", "cayman", "tashrouter", "etherprint",
            ]
            if keywords.contains(where: { lowerTitle.contains($0) }) { return true }
            let svcKeywords = ["bridge", "router", "gatorbox", "fastpath", "kfp", "localtalk bridge"]
            return rawServices.contains { svc in
                let ls = svc.lowercased()
                return svcKeywords.contains { ls.contains($0) }
            }
        }

        func looksLikeLocalInterface(_ raw: String) -> Bool {
            let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !lower.isEmpty,
                  !lower.hasPrefix("aurp:"),
                  !lower.hasPrefix("p2p:"),
                  !lower.hasPrefix("arap:") else {
                return false
            }
            if portInputByInterface[lower] != nil { return true }
            if activeConfiguredLocalPorts.contains(where: { $0.id == raw }) { return true }
            return lower.hasPrefix("en")
                || lower.hasPrefix("eth")
                || lower.hasPrefix("vmenet")
                || lower.hasPrefix("udp://")
                || lower.hasPrefix("udp-eth://")
                || lower.hasPrefix("ltoudp:")
                || lower.hasPrefix("tashtalk:")
                || lower.hasPrefix("wasm")
                || lower.hasPrefix("lo")
        }

        // Map each router ID to its resolved parent node ID (`hub`, local `port:...`, or upstream `router:...`).
        var routerParentIDByID: [String: String] = [:]
        var routerParentFabricByID: [String: NetworkMapFabric] = [:]
        var routerIsTrunkByID: [String: Bool] = [:]

        for router in allRouters {
            if router.isAURP {
                routerParentIDByID[router.id] = Self.hubNodeID
                routerParentFabricByID[router.id] = .router
                routerIsTrunkByID[router.id] = true
                continue
            }

            // 1. Explicit parentNodeID (e.g. "router:<upstreamID>" or "port:...")
            if let explicit = router.parentNodeID, !explicit.isEmpty, explicit != "router:\(router.id)" {
                if explicit.hasPrefix("router:") {
                    let targetRouterID = String(explicit.dropFirst("router:".count))
                    if let parentRouter = routerByID[targetRouterID] {
                        routerParentIDByID[router.id] = explicit
                        routerParentFabricByID[router.id] = parentRouter.downstreamFabric ?? .router
                        routerIsTrunkByID[router.id] = false
                        continue
                    }
                } else if let port = activeConfiguredLocalPorts.first(where: { $0.id == explicit }) ?? synthesizedLocalPorts[explicit] {
                    routerParentIDByID[router.id] = port.id
                    routerParentFabricByID[router.id] = port.fabric
                    routerIsTrunkByID[router.id] = false
                    continue
                }
            }

            // 2. Infer multi-hop router chain when `nextHopAddress` sits inside another router's network range
            if let nextHop = parseAppleTalkNetNode(router.nextHopAddress) {
                if let upstream = allRouters.first(where: { candidate in
                    candidate.id != router.id
                        && !candidate.isAURP
                        && candidate.networkRanges.contains { nextHop.network >= $0.start && nextHop.network <= $0.end }
                }) {
                    routerParentIDByID[router.id] = "router:\(upstream.id)"
                    routerParentFabricByID[router.id] = upstream.downstreamFabric ?? .router
                    routerIsTrunkByID[router.id] = false
                    continue
                }
            }

            // 3. Attach RTMP `nextIR` router / hardware bridge beneath the local fabric port it was learned on
            let candidateIface = router.parentInterfaceName ?? router.portID
            if looksLikeLocalInterface(candidateIface) {
                let portID: String
                let resolvedIface: String
                let portFabric: NetworkMapFabric
                if let exactByID = activeConfiguredLocalPorts.first(where: { $0.id == candidateIface }) {
                    portID = exactByID.id
                    resolvedIface = exactByID.interfaceName
                    portFabric = exactByID.fabric
                } else {
                    portFabric = Self.fabric(forInterface: candidateIface)
                    let resolved = resolveLocalPortID(forInterface: candidateIface, fabric: portFabric)
                    portID = resolved.portID
                    resolvedIface = resolved.resolvedIface
                }
                ensureLocalPort(portID, interfaceName: resolvedIface, fabric: portFabric)
                routerParentIDByID[router.id] = portID
                routerParentFabricByID[router.id] = portFabric
                routerIsTrunkByID[router.id] = false
                continue
            }

            // 4. Fallback: top-level router directly under Hub (solid non-tunneled trunk)
            routerParentIDByID[router.id] = Self.hubNodeID
            routerParentFabricByID[router.id] = .router
            routerIsTrunkByID[router.id] = true
        }

        // Cycle guard on router-to-router parent links: break any cycle back to Hub cleanly.
        for router in allRouters {
            var visited: Set<String> = ["router:\(router.id)"]
            var curParent = routerParentIDByID[router.id]
            while let p = curParent, p.hasPrefix("router:") {
                if !visited.insert(p).inserted {
                    routerParentIDByID[router.id] = Self.hubNodeID
                    routerParentFabricByID[router.id] = .router
                    routerIsTrunkByID[router.id] = true
                    break
                }
                let pid = String(p.dropFirst("router:".count))
                curParent = routerParentIDByID[pid]
            }
        }

        // Absorb any local NBP entity that sits at the exact `nextHopAddress` of a downstream router
        // on the same local port (so e.g. a GatorBox CS or LocalTalk-bridging Quadra 800 renders as
        // one unified router/bridge card rather than duplicating a leaf card next to "Router 100.42").
        var routerAbsorbedDeviceByRouterID: [String: NetworkMapNode] = [:]
        var absorbedLocalDeviceIDs = Set<String>()
        for router in allRouters where !router.isAURP {
            guard let nextHop = parseAppleTalkNetNode(router.nextHopAddress),
                  let parentPortID = routerParentIDByID[router.id],
                  parentPortID.hasPrefix("port:") else {
                continue
            }
            if let match = localDeviceNodes.first(where: { dev in
                dev.parentID == parentPortID
                    && dev.appleTalkNetwork == nextHop.network
                    && dev.appleTalkNode == nextHop.node
            }) {
                let isGenericRouterName = router.label.lowercased().hasPrefix("router ")
                let isBridgeEntity = isHardwareBridgeLabel(match.title, rawServices: match.rawServiceNames)
                if isGenericRouterName || isBridgeEntity || router.isHardwareBridge {
                    routerAbsorbedDeviceByRouterID[router.id] = match
                    absorbedLocalDeviceIDs.insert(match.id)
                }
            }
        }
        if !absorbedLocalDeviceIDs.isEmpty {
            localDeviceNodes.removeAll { absorbedLocalDeviceIDs.contains($0.id) }
        }

        // 4b. Depth-1 Local Ports — strictly active-only & populated (by devices OR downstream routers!)
        var populatedPortIDs = Set(localDeviceNodes.compactMap(\.parentID))
        for (_, pid) in routerParentIDByID where pid.hasPrefix("port:") {
            populatedPortIDs.insert(pid)
        }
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
            let childRouterCount = routerParentIDByID.values.filter { $0 == port.id }.count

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

            let totalDirect = childDevices.count + childRouterCount
            let countWord = totalDirect == 1 ? "1 device" : "\(totalDirect) devices"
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

        // Helper to re-parent a device node cleanly under an intermediate `.zoneGroup` node.
        func reparentDevice(_ dev: NetworkMapNode, to newParentID: String, fabric overrideFabric: NetworkMapFabric? = nil) -> NetworkMapNode {
            NetworkMapNode(
                id: dev.id,
                kind: dev.kind,
                fabric: overrideFabric ?? dev.fabric,
                icon: dev.icon,
                title: dev.title,
                subtitle: dev.subtitle,
                zone: dev.zone,
                appleTalkAddress: dev.appleTalkAddress,
                appleTalkNetwork: dev.appleTalkNetwork,
                appleTalkNode: dev.appleTalkNode,
                interfaceName: dev.interfaceName,
                tcpHost: dev.tcpHost,
                tcpPort: dev.tcpPort,
                macIPAddress: dev.macIPAddress,
                hopCount: dev.hopCount,
                latencyMs: dev.latencyMs,
                isRelayed: dev.isRelayed,
                connectionStateLabel: dev.connectionStateLabel,
                osVersionBCD: dev.osVersionBCD,
                osVersion: dev.osVersion,
                machineType: dev.machineType,
                macAddress: dev.macAddress,
                bonjourDeviceModel: dev.bonjourDeviceModel,
                gestaltMachineID: dev.gestaltMachineID,
                papProduct: dev.papProduct,
                isManualIconOverride: dev.isManualIconOverride,
                afpVersions: dev.afpVersions,
                supportedUAMs: dev.supportedUAMs,
                services: dev.services,
                rawServiceNames: dev.rawServiceNames,
                gameLobbies: dev.gameLobbies,
                gameLatency: dev.gameLatency,
                parentID: newParentID,
                isOnline: dev.isOnline,
                packetCounter: dev.packetCounter,
                rxPacketCounter: dev.rxPacketCounter,
                txPacketCounter: dev.txPacketCounter,
                afpServerID: dev.afpServerID,
                afpTransportKind: dev.afpTransportKind,
                printerID: dev.printerID,
                remoteControlHostID: dev.remoteControlHostID,
                p2pPeerID: dev.p2pPeerID,
                routerPortID: dev.routerPortID,
                arapClientID: dev.arapClientID
            )
        }

        /// Deduplicates non-wildcard zone names case-insensitively while preserving original casing.
        func distinctCleanZones(_ rawZones: [String]) -> [String] {
            var seenLower = Set<String>()
            var out: [String] = []
            for z in rawZones {
                let trimmed = z.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, trimmed != "*" else { continue }
                let lower = trimmed.lowercased()
                if seenLower.insert(lower).inserted {
                    out.append(trimmed)
                }
            }
            return out.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        }

        // 5. Depth-1 Active Connected P2P WebRTC Peers
        //    - Simple single-fabric peers stay flat 3-level (zero visual regression).
        //    - Multi-fabric / multi-zone peers (`>= 2` distinct remote zones/fabrics) group their
        //      remote fabrics/zones as collapsible `.zoneGroup` children (defaulting to collapsed
        //      3-level view so users can expand distinct fabrics/zones on demand).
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

            let peerDevices = remoteDeviceNodes.filter { $0.parentID == peerNodeID }
            let peerDeviceZones = distinctCleanZones(peerDevices.map(\.zone))
            let peerFabricKeys = distinctCleanZones(Array(peer.remoteFabricByZone.keys))
            let isMultiFabricPeer = (peerDeviceZones.count >= 2) || (peerFabricKeys.count >= 2)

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
                isCollapsible: isMultiFabricPeer,
                defaultCollapsed: false,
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

            if isMultiFabricPeer {
                let allPeerGroupZones = distinctCleanZones(peerDeviceZones + peerFabricKeys)
                var assignedDeviceIDs = Set<String>()
                for z in allPeerGroupZones {
                    let groupDevices = peerDevices.filter { $0.zone.caseInsensitiveCompare(z) == .orderedSame }
                    let zoneFabric = peer.remoteFabricByZone.first(where: { $0.key.caseInsensitiveCompare(z) == .orderedSame })?.value
                    let groupIcon: NetworkMapIconKind = switch zoneFabric {
                    case .etherTalk: .etherTalkPort
                    case .localTalk: .localTalkPort
                    case .tcpIP: .tcpIPPort
                    default: .zoneGroup
                    }
                    let groupID = "zone:\(peerNodeID):\(z.lowercased())"
                    let groupSub: String = {
                        if let zf = zoneFabric {
                            return "\(zf.displayName), P2P Zone"
                        }
                        return "Remote Zone, P2P"
                    }()
                    let groupPackets = groupDevices.reduce(UInt64(0)) { $0 &+ $1.packetCounter }
                    let groupNode = NetworkMapNode(
                        id: groupID,
                        kind: .zoneGroup,
                        fabric: .p2p,
                        icon: groupIcon,
                        title: z,
                        subtitle: groupSub,
                        zone: z,
                        interfaceName: "p2p:\(peer.peerID)",
                        connectionStateLabel: groupSub,
                        parentID: peerNodeID,
                        isCollapsible: !groupDevices.isEmpty,
                        defaultCollapsed: true,
                        downstreamFabric: zoneFabric ?? .p2p,
                        isOnline: true,
                        packetCounter: groupPackets > 0 ? groupPackets : peer.packetCounter,
                        p2pPeerID: peer.peerID
                    )
                    nodes.append(groupNode)
                    edges.append(NetworkMapEdge(
                        id: "edge:\(peerNodeID)->\(groupID)",
                        fromNodeID: peerNodeID,
                        toNodeID: groupID,
                        fabric: .p2p,
                        isTrunk: false,
                        style: .solid,
                        packetCounter: groupNode.packetCounter
                    ))
                    for dev in groupDevices {
                        assignedDeviceIDs.insert(dev.id)
                        let reparented = reparentDevice(dev, to: groupID, fabric: zoneFabric ?? .p2p)
                        nodes.append(reparented)
                        edges.append(NetworkMapEdge(
                            id: "edge:\(groupID)->\(reparented.id)",
                            fromNodeID: groupID,
                            toNodeID: reparented.id,
                            fabric: zoneFabric ?? .p2p,
                            isTrunk: false,
                            style: .solid,
                            packetCounter: reparented.packetCounter &+ peer.packetCounter
                        ))
                    }
                }
                // Any remaining peer devices with wildcard `"*"` zone attach directly under the peer.
                for dev in peerDevices where !assignedDeviceIDs.contains(dev.id) {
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
            } else if !peerDevices.isEmpty {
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

        // 6. RTMP Downstream Routers, Hardware LocalTalk Bridges, Multi-Hop Chains & AURP Gateways
        //    - AURP tunnels attach to Hub with a dashed trunk stub; multi-zone AURP gateways
        //      group remote zones as collapsible `.zoneGroup` children (defaulting collapsed when large).
        //    - RTMP `nextIR` routers & hardware bridges attach beneath the local fabric port (or
        //      upstream router) they were learned on, nesting their remote zones/sub-routers/devices cleanly!
        var childRoutersByParentID: [String: [NetworkMapRouterGatewayInput]] = [:]
        for router in allRouters {
            let pid = routerParentIDByID[router.id] ?? Self.hubNodeID
            childRoutersByParentID[pid, default: []].append(router)
        }

        for router in allRouters {
            activeFabricsSet.insert(.router)
            if let df = router.downstreamFabric {
                activeFabricsSet.insert(df)
            }
            let gwNodeID = "router:\(router.id)"
            let parentID = routerParentIDByID[router.id] ?? Self.hubNodeID
            let parentFabric = routerParentFabricByID[router.id] ?? .router
            let isTrunk = routerIsTrunkByID[router.id] ?? (parentID == Self.hubNodeID)

            for rz in router.zones where !rz.isEmpty && rz != "*" {
                zonesSet.insert(rz)
            }
            for route in router.routeEntries {
                for rz in route.zones where !rz.isEmpty && rz != "*" {
                    zonesSet.insert(rz)
                }
            }

            let absorbed = routerAbsorbedDeviceByRouterID[router.id]
            let displayTitle: String = {
                if let absorbed, router.label.lowercased().hasPrefix("router ") {
                    return absorbed.title
                }
                return router.label
            }()
            let isBridge = router.isHardwareBridge
                || isHardwareBridgeLabel(displayTitle, rawServices: absorbed?.rawServiceNames ?? [])
            let inferredDownstreamFabric: NetworkMapFabric? = {
                if let explicit = router.downstreamFabric { return explicit }
                if isBridge {
                    let lower = displayTitle.lowercased()
                    if lower.contains("gatorbox") || lower.contains("fastpath") || lower.contains("kinetics")
                        || lower.contains("localtalk") || lower.contains("asantetalk") || lower.contains("tashrouter")
                        || lower.contains("etherprint") {
                        return .localTalk
                    }
                }
                return nil
            }()

            let hopText = router.hopCount == 1 ? "1 hop" : "\(router.hopCount) hops"
            let rangeText: String = {
                guard let first = router.networkRanges.first else { return "" }
                return first.start == first.end ? "Net \(first.start)" : "Net \(first.start)–\(first.end)"
            }()
            let gwSub: String
            if router.isAURP {
                gwSub = rangeText.isEmpty ? "AURP, \(hopText)" : "AURP, \(hopText), \(rangeText)"
            } else if isBridge {
                gwSub = rangeText.isEmpty ? "Hardware Bridge, \(hopText)" : "Bridge, \(rangeText)"
            } else {
                gwSub = rangeText.isEmpty ? "RTMP, \(hopText)" : "\(hopText), \(rangeText)"
            }

            let gwDevices = remoteDeviceNodes.filter { $0.parentID == gwNodeID }
            let childSubRouters = childRoutersByParentID[gwNodeID] ?? []
            let childRouterZonesLower = Set(childSubRouters.flatMap(\.zones).map { $0.lowercased() })
            let routeZones = router.routeEntries.flatMap(\.zones)
            let directZones = distinctCleanZones(
                gwDevices.map(\.zone) + router.zones + routeZones
            ).filter { !childRouterZonesLower.contains($0.lowercased()) }

            // Multi-zone grouping:
            // - Any AURP gateway or RTMP router serving 2+ distinct zones nests devices inside
            //   collapsible `.zoneGroup` branches so large external networks (GlobalTalk) stay tidy.
            // - Single-zone routers/bridges attach devices directly beneath the router card.
            let shouldGroupByZone = (directZones.count >= 2)
            let hasAnyChildren = !gwDevices.isEmpty || !childSubRouters.isEmpty || !directZones.isEmpty

            // Smart collapse defaults:
            // - Large AURP/GlobalTalk gateways (`>= 4` zones or `>= 10` hosts) start collapsed at gateway level.
            // - Local/downstream RTMP routers & bridges start expanded so 4/5-level chains are immediately visible.
            let routerDefaultCollapsed: Bool = router.isAURP
                && (directZones.count >= 4 || gwDevices.count >= 10)

            let parsedNextHop = parseAppleTalkNetNode(router.nextHopAddress)
            let effectiveDownstreamFabric = inferredDownstreamFabric ?? .router

            let gwNode = NetworkMapNode(
                id: gwNodeID,
                kind: .routerGateway,
                fabric: .router,
                icon: .routerGateway,
                title: displayTitle,
                subtitle: gwSub,
                zone: directZones.first ?? router.zones.first ?? "*",
                appleTalkAddress: router.nextHopAddress ?? absorbed?.appleTalkAddress,
                appleTalkNetwork: parsedNextHop?.network ?? absorbed?.appleTalkNetwork,
                appleTalkNode: parsedNextHop?.node ?? absorbed?.appleTalkNode,
                interfaceName: router.parentInterfaceName ?? router.portID,
                hopCount: router.hopCount,
                connectionStateLabel: gwSub,
                osVersion: absorbed?.osVersion,
                machineType: absorbed?.machineType,
                macAddress: absorbed?.macAddress,
                services: absorbed?.services ?? [],
                rawServiceNames: absorbed?.rawServiceNames ?? [],
                parentID: parentID,
                isCollapsible: hasAnyChildren,
                defaultCollapsed: routerDefaultCollapsed,
                downstreamFabric: effectiveDownstreamFabric,
                isHardwareBridge: isBridge,
                isOnline: true,
                packetCounter: router.packetCounter &+ (absorbed?.packetCounter ?? 0),
                rxPacketCounter: absorbed?.rxPacketCounter ?? 0,
                txPacketCounter: absorbed?.txPacketCounter ?? 0,
                afpServerID: absorbed?.afpServerID,
                remoteControlHostID: absorbed?.remoteControlHostID,
                routerPortID: router.portID
            )
            nodes.append(gwNode)

            // Trunk entering an AURP router from Hub is dashed; local/downstream RTMP router links are solid!
            edges.append(NetworkMapEdge(
                id: "edge:\(parentID)->\(gwNodeID)",
                fromNodeID: parentID,
                toNodeID: gwNodeID,
                fabric: isTrunk ? .router : parentFabric,
                isTrunk: isTrunk,
                style: (isTrunk && router.isAURP) ? .dashed : .solid,
                packetCounter: gwNode.packetCounter
            ))

            if shouldGroupByZone {
                let zoneDefaultCollapsed: Bool = router.isAURP || directZones.count >= 4 || gwDevices.count >= 12
                var assignedDeviceIDs = Set<String>()
                for rz in directZones {
                    let zoneDevs = gwDevices.filter { $0.zone.caseInsensitiveCompare(rz) == .orderedSame }
                    let matchingRoute = router.routeEntries.first {
                        $0.zones.contains { $0.caseInsensitiveCompare(rz) == .orderedSame }
                    }
                    let zoneHops = matchingRoute?.hops ?? router.hopCount
                    let zoneHopText = zoneHops == 1 ? "1 hop" : "\(zoneHops) hops"
                    let zoneRangeText: String = {
                        if let r = matchingRoute {
                            return r.rangeStart == r.rangeEnd ? "Net \(r.rangeStart)" : "Net \(r.rangeStart)–\(r.rangeEnd)"
                        }
                        return rangeText
                    }()
                    let zoneSub = zoneRangeText.isEmpty ? "Zone, \(zoneHopText)" : "\(zoneRangeText), \(zoneHopText)"
                    let zoneID = "zone:\(gwNodeID):\(rz.lowercased())"
                    let zonePkts = zoneDevs.reduce(UInt64(0)) { $0 &+ $1.packetCounter }

                    let zoneNode = NetworkMapNode(
                        id: zoneID,
                        kind: .zoneGroup,
                        fabric: effectiveDownstreamFabric,
                        icon: .zoneGroup,
                        title: rz,
                        subtitle: zoneSub,
                        zone: rz,
                        interfaceName: router.parentInterfaceName ?? router.portID,
                        hopCount: zoneHops,
                        connectionStateLabel: zoneSub,
                        parentID: gwNodeID,
                        isCollapsible: !zoneDevs.isEmpty,
                        defaultCollapsed: zoneDefaultCollapsed,
                        downstreamFabric: effectiveDownstreamFabric,
                        isOnline: true,
                        packetCounter: zonePkts > 0 ? zonePkts : router.packetCounter,
                        routerPortID: router.portID
                    )
                    nodes.append(zoneNode)
                    edges.append(NetworkMapEdge(
                        id: "edge:\(gwNodeID)->\(zoneID)",
                        fromNodeID: gwNodeID,
                        toNodeID: zoneID,
                        fabric: effectiveDownstreamFabric,
                        isTrunk: false,
                        style: .solid,
                        packetCounter: zoneNode.packetCounter
                    ))

                    for dev in zoneDevs {
                        assignedDeviceIDs.insert(dev.id)
                        let reparented = reparentDevice(dev, to: zoneID, fabric: effectiveDownstreamFabric)
                        nodes.append(reparented)
                        edges.append(NetworkMapEdge(
                            id: "edge:\(zoneID)->\(reparented.id)",
                            fromNodeID: zoneID,
                            toNodeID: reparented.id,
                            fabric: effectiveDownstreamFabric,
                            isTrunk: false,
                            style: .solid,
                            packetCounter: reparented.packetCounter &+ router.packetCounter
                        ))
                    }
                }
                // Any remaining wildcard-zone devices attach directly beneath the router
                for dev in gwDevices where !assignedDeviceIDs.contains(dev.id) {
                    let reparented = reparentDevice(dev, to: gwNodeID, fabric: effectiveDownstreamFabric)
                    nodes.append(reparented)
                    edges.append(NetworkMapEdge(
                        id: "edge:\(gwNodeID)->\(reparented.id)",
                        fromNodeID: gwNodeID,
                        toNodeID: reparented.id,
                        fabric: effectiveDownstreamFabric,
                        isTrunk: false,
                        style: .solid,
                        packetCounter: reparented.packetCounter &+ router.packetCounter
                    ))
                }
            } else if !gwDevices.isEmpty {
                for dev in gwDevices {
                    let adjusted = (effectiveDownstreamFabric == dev.fabric)
                        ? dev
                        : reparentDevice(dev, to: gwNodeID, fabric: effectiveDownstreamFabric)
                    nodes.append(adjusted)
                    edges.append(NetworkMapEdge(
                        id: "edge:\(gwNodeID)->\(adjusted.id)",
                        fromNodeID: gwNodeID,
                        toNodeID: adjusted.id,
                        fabric: effectiveDownstreamFabric,
                        isTrunk: false,
                        style: .solid,
                        packetCounter: adjusted.packetCounter &+ router.packetCounter
                    ))
                }
            } else if childSubRouters.isEmpty && !directZones.isEmpty {
                for rz in directZones {
                    let rzID = "remzone:\(gwNodeID):\(rz.lowercased())"
                    let rzNode = NetworkMapNode(
                        id: rzID,
                        kind: .remoteDevice,
                        fabric: effectiveDownstreamFabric,
                        icon: .macSystem7,
                        title: rz,
                        subtitle: rangeText.isEmpty ? "\(hopText), Zone" : "\(rangeText), \(hopText)",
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
                        fabric: effectiveDownstreamFabric,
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

        // 8. Annotate recursive tree depth, descendant counts, and Classic Mac comma-delimited
        //    collapsed summary strings across the entire N-level hierarchy.
        let (annotatedNodes, maxDepth) = Self.annotateTreeMetadata(nodes)
        let annotatedHub = annotatedNodes.first { $0.id == Self.hubNodeID } ?? hubNode

        let orderedFabrics = activeFabricsSet.sorted { $0.sortRank < $1.sortRank }
        let orderedZones = zonesSet.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        let discoveredDeviceCount = annotatedNodes.filter { $0.kind.isDevice }.count

        // 9. Resolve observed third-party bus and cross-fabric routed AppleTalk flows onto
        //    rendered node IDs (preferring exact `(network, node)` + interface match, with
        //    network `0` wildcard fallback for non-extended LocalTalk/LToUDP links).
        let resolvedPeerFlows = resolvePeerFlows(input.peerFlows, against: annotatedNodes)

        return NetworkMapSnapshot(
            hub: annotatedHub,
            nodes: annotatedNodes,
            edges: edges,
            activeFabrics: orderedFabrics,
            zones: orderedZones,
            deviceCount: discoveredDeviceCount,
            zoneCount: orderedZones.count,
            maxDepth: maxDepth,
            peerFlows: resolvedPeerFlows
        )
    }

    /// Computes exact recursive tree `depth`, subtree descendant counts (devices, zones, routers),
    /// and Classic Mac comma-delimited `collapsedSummary` strings for every node in `nodes`.
    private static func annotateTreeMetadata(_ nodes: [NetworkMapNode]) -> ([NetworkMapNode], Int) {
        var childrenByParent: [String: [String]] = [:]
        let nodeByID = Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, $0) })
        for n in nodes {
            if let pid = n.parentID {
                childrenByParent[pid, default: []].append(n.id)
            }
        }

        var depthByID: [String: Int] = [Self.hubNodeID: 0]
        var maxDepth = 0
        var queue: [String] = [Self.hubNodeID]
        var head = 0
        while head < queue.count {
            let cur = queue[head]
            head += 1
            let curDepth = depthByID[cur] ?? 0
            for childID in childrenByParent[cur] ?? [] where depthByID[childID] == nil {
                let d = curDepth + 1
                depthByID[childID] = d
                if d > maxDepth { maxDepth = d }
                queue.append(childID)
            }
        }

        struct SubtreeCounts {
            var devices: Int = 0
            var zones: Int = 0
            var routers: Int = 0
        }
        var countsByID: [String: SubtreeCounts] = [:]
        var visiting = Set<String>()

        func computeCounts(_ id: String) -> SubtreeCounts {
            if let cached = countsByID[id] { return cached }
            guard visiting.insert(id).inserted else { return SubtreeCounts() }
            var total = SubtreeCounts()
            for cid in childrenByParent[id] ?? [] {
                if let child = nodeByID[cid] {
                    if child.kind.isDevice { total.devices += 1 }
                    if child.kind == .zoneGroup { total.zones += 1 }
                    if child.kind == .routerGateway { total.routers += 1 }
                }
                let sub = computeCounts(cid)
                total.devices += sub.devices
                total.zones += sub.zones
                total.routers += sub.routers
            }
            visiting.remove(id)
            countsByID[id] = total
            return total
        }

        for n in nodes {
            _ = computeCounts(n.id)
        }

        func formatCollapsedSummary(node: NetworkMapNode, counts: SubtreeCounts) -> String? {
            let directChildren = childrenByParent[node.id]?.count ?? 0
            guard directChildren > 0 else { return nil }
            let hostNoun = (node.kind == .zoneGroup || node.fabric == .router || node.kind == .p2pPeer)
                ? (counts.devices == 1 ? "host" : "hosts")
                : (counts.devices == 1 ? "device" : "devices")

            var parts: [String] = []
            if counts.routers > 0 {
                parts.append("\(counts.routers) \(counts.routers == 1 ? "router" : "routers")")
            }
            if counts.zones > 0 {
                let zoneNoun = (node.kind == .p2pPeer)
                    ? (counts.zones == 1 ? "fabric" : "fabrics")
                    : (counts.zones == 1 ? "zone" : "zones")
                parts.append("\(counts.zones) \(zoneNoun)")
            }
            if counts.devices > 0 {
                parts.append("\(counts.devices) \(hostNoun)")
            }
            if parts.isEmpty {
                return "\(directChildren) \(directChildren == 1 ? "item" : "items")"
            }
            return parts.joined(separator: ", ")
        }

        let annotated: [NetworkMapNode] = nodes.map { n in
            let d = depthByID[n.id] ?? (n.parentID == Self.hubNodeID ? 1 : 2)
            let counts = countsByID[n.id] ?? SubtreeCounts()
            let hasChildren = !(childrenByParent[n.id]?.isEmpty ?? true)
            let effectiveCollapsible = n.isCollapsible && hasChildren
            let effectiveDefaultCollapsed = effectiveCollapsible && n.defaultCollapsed
            let summary = effectiveCollapsible ? formatCollapsedSummary(node: n, counts: counts) : nil

            return NetworkMapNode(
                id: n.id,
                kind: n.kind,
                fabric: n.fabric,
                icon: n.icon,
                title: n.title,
                subtitle: n.subtitle,
                zone: n.zone,
                appleTalkAddress: n.appleTalkAddress,
                appleTalkNetwork: n.appleTalkNetwork,
                appleTalkNode: n.appleTalkNode,
                interfaceName: n.interfaceName,
                tcpHost: n.tcpHost,
                tcpPort: n.tcpPort,
                macIPAddress: n.macIPAddress,
                hopCount: n.hopCount,
                latencyMs: n.latencyMs,
                isRelayed: n.isRelayed,
                connectionStateLabel: n.connectionStateLabel,
                osVersionBCD: n.osVersionBCD,
                osVersion: n.osVersion,
                machineType: n.machineType,
                macAddress: n.macAddress,
                bonjourDeviceModel: n.bonjourDeviceModel,
                gestaltMachineID: n.gestaltMachineID,
                papProduct: n.papProduct,
                isManualIconOverride: n.isManualIconOverride,
                afpVersions: n.afpVersions,
                supportedUAMs: n.supportedUAMs,
                services: n.services,
                rawServiceNames: n.rawServiceNames,
                gameLobbies: n.gameLobbies,
                gameLatency: n.gameLatency,
                parentID: n.parentID,
                depth: d,
                isCollapsible: effectiveCollapsible,
                defaultCollapsed: effectiveDefaultCollapsed,
                descendantDeviceCount: counts.devices,
                descendantZoneCount: counts.zones,
                descendantRouterCount: counts.routers,
                collapsedSummary: summary,
                downstreamFabric: n.downstreamFabric,
                isHardwareBridge: n.isHardwareBridge,
                isOnline: n.isOnline,
                packetCounter: n.packetCounter,
                rxPacketCounter: n.rxPacketCounter,
                txPacketCounter: n.txPacketCounter,
                afpServerID: n.afpServerID,
                afpTransportKind: n.afpTransportKind,
                printerID: n.printerID,
                remoteControlHostID: n.remoteControlHostID,
                p2pPeerID: n.p2pPeerID,
                routerPortID: n.routerPortID,
                arapClientID: n.arapClientID
            )
        }
        return (annotated, maxDepth)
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

/// Complete deterministic recursive N-level layout produced by `NetworkMapLayoutEngine.layout(snapshot:orientation:collapsedNodeIDs:)`.
public struct NetworkMapLayout: Equatable, Sendable, Codable {
    public let orientation: NetworkMapOrientation
    public let nodes: [NetworkMapNodeLayout]
    public let edges: [NetworkMapEdgeLayout]
    public let tapDots: [NetworkMapTapDot]
    public let pulsePathsByNodeID: [String: [NetworkMapPoint]]
    /// Active collapsed branch node IDs applied when generating this layout.
    public let collapsedNodeIDs: Set<String>
    /// Maps every hidden descendant node ID inside a collapsed subtree to its nearest visible
    /// collapsed ancestor ID so packet pulses & traffic LEDs redirect cleanly.
    public let hiddenToVisibleAncestorID: [String: String]
    public let bounds: NetworkMapRect

    public init(
        orientation: NetworkMapOrientation = .topDown,
        nodes: [NetworkMapNodeLayout],
        edges: [NetworkMapEdgeLayout],
        tapDots: [NetworkMapTapDot] = [],
        pulsePathsByNodeID: [String: [NetworkMapPoint]] = [:],
        collapsedNodeIDs: Set<String> = [],
        hiddenToVisibleAncestorID: [String: String] = [:],
        bounds: NetworkMapRect
    ) {
        self.orientation = orientation
        self.nodes = nodes
        self.edges = edges
        self.tapDots = tapDots
        self.pulsePathsByNodeID = pulsePathsByNodeID
        self.collapsedNodeIDs = collapsedNodeIDs
        self.hiddenToVisibleAncestorID = hiddenToVisibleAncestorID
        self.bounds = bounds
    }

    /// Resolves `nodeID` to itself when visible, or to its nearest visible collapsed ancestor ID
    /// when `nodeID` currently resides inside a collapsed subtree.
    public func visibleNodeID(for nodeID: String) -> String {
        hiddenToVisibleAncestorID[nodeID] ?? nodeID
    }

    /// True when `nodeID` is currently rendered in the collapsed state.
    public func isNodeCollapsed(_ nodeID: String) -> Bool {
        collapsedNodeIDs.contains(nodeID)
    }

    /// Returns the exact 90° orthogonal path from the Level-1 hub to `nodeID` (or to its
    /// nearest visible collapsed ancestor when `nodeID` is inside a collapsed subtree).
    public func wirePath(fromHubTo nodeID: String) -> [NetworkMapPoint]? {
        pulsePathsByNodeID[visibleNodeID(for: nodeID)]
    }

    /// Computes the exact shortest 90° orthogonal wire path along the drawn edges between
    /// `fromNodeID` and `toNodeID` across arbitrary N-level depth by splicing their Hub-rooted
    /// paths at their deepest shared orthogonal junction (lowest common ancestor).
    ///
    /// - If either endpoint sits inside a collapsed subtree, it automatically resolves to its
    ///   nearest visible collapsed ancestor. If both endpoints resolve to the same visible node,
    ///   returns `nil`.
    /// - Same-fabric / same-subtree siblings glide directly along their shared spine without
    ///   climbing to ancestor cards or the AfterTalk Hub.
    /// - Cross-hop / cross-fabric nodes splice cleanly through their lowest common router,
    ///   zone group, fabric spine, or Hub trunk.
    public func wirePath(fromNodeID: String, toNodeID: String) -> [NetworkMapPoint]? {
        let resolvedFrom = visibleNodeID(for: fromNodeID)
        let resolvedTo = visibleNodeID(for: toNodeID)
        guard resolvedFrom != resolvedTo else { return nil }
        if resolvedFrom == NetworkMapSnapshot.hubNodeID {
            return pulsePathsByNodeID[resolvedTo]
        }
        if resolvedTo == NetworkMapSnapshot.hubNodeID {
            return pulsePathsByNodeID[resolvedFrom].map { Array($0.reversed()) }
        }
        guard let rawA = pulsePathsByNodeID[resolvedFrom],
              let rawB = pulsePathsByNodeID[resolvedTo] else {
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

/// Deterministic recursive N-Level Orthogonal Tree layout engine supporting both `Top-Down`
/// and `Left-to-Right` orientations with Classic Mac collapsible intermediate nodes.
///
/// Preserves pixel-for-pixel identical geometry for simple 3-level topologies (`Hub -> Port/Peer -> Devices`)
/// while cleanly nesting arbitrary depth-3, 4, 5+ downstream routers, hardware bridges,
/// collapsible GlobalTalk/AURP zones, and multi-fabric P2P peers with ZERO diagonals and ZERO overlaps.
public enum NetworkMapLayoutEngine {
    // Card dimensions (logical points)
    public static let hubSize = (width: 192.0, height: 50.0)
    public static let gatewaySize = (width: 184.0, height: 46.0)
    public static let nestedBranchSize = (width: 180.0, height: 46.0)
    public static let deviceSize = (width: 166.0, height: 48.0)

    // Orthogonal tree spacing
    public static let rowGap = 14.0
    public static let nestedTopGap = 14.0
    public static let expandedSubtreeExtraGap = 4.0
    public static let leftRightExpandedSubtreeExtraGap = 6.0
    public static let colGap = 16.0
    public static let leftRightColStepX = 34.0
    public static let topDownSubtreeGap = 28.0
    public static let leftRightSubtreeGap = 26.0
    public static let topDownSnapThreshold = 28.0
    public static let leftRightSnapThreshold = 24.0
    public static let spineOffsetX = 10.0
    public static let spineDeviceIndentX = 24.0

    /// Card dimensions for a placed node in the recursive N-level tree.
    public static func cardSize(for node: NetworkMapNode) -> (width: Double, height: Double) {
        switch node.kind {
        case .hub:
            return hubSize
        case .localPort, .p2pPeer, .arapGateway:
            return gatewaySize
        case .routerGateway:
            return node.depth <= 1 ? gatewaySize : nestedBranchSize
        case .zoneGroup:
            return nestedBranchSize
        case .localDevice, .remoteDevice, .arapClient:
            return deviceSize
        }
    }

    /// Computes exact non-overlapping card placements, strictly orthogonal segmented edges,
    /// 5x5 tap/junction dots, and recursive hub-to-node orthogonal pulse paths.
    ///
    /// - Parameters:
    ///   - snapshot: Full N-level topology snapshot.
    ///   - orientation: `.topDown` or `.leftToRight`.
    ///   - collapsedNodeIDs: Optional explicit set of collapsed node IDs. When `nil`, uses
    ///     `snapshot.resolvedCollapsedNodeIDs()` (respecting each node's `defaultCollapsed`).
    public static func layout(
        snapshot: NetworkMapSnapshot,
        orientation: NetworkMapOrientation = .topDown,
        collapsedNodeIDs: Set<String>? = nil
    ) -> NetworkMapLayout {
        let effectiveCollapsed = collapsedNodeIDs ?? snapshot.resolvedCollapsedNodeIDs()
        let tree = buildVisibleTree(snapshot: snapshot, collapsedNodeIDs: effectiveCollapsed)
        switch orientation {
        case .topDown:
            return layoutTopDown(snapshot: snapshot, tree: tree)
        case .leftToRight:
            return layoutLeftToRight(snapshot: snapshot, tree: tree)
        }
    }

    // MARK: - Visible Tree Pruning & Ordering

    private struct VisibleTree {
        let topBranches: [NetworkMapNode]
        let visibleChildrenByParent: [String: [NetworkMapNode]]
        let collapsedNodeIDs: Set<String>
        let hiddenToVisibleAncestorID: [String: String]
    }

    private static func buildVisibleTree(
        snapshot: NetworkMapSnapshot,
        collapsedNodeIDs: Set<String>
    ) -> VisibleTree {
        var rawChildrenByParent: [String: [NetworkMapNode]] = [:]
        for node in snapshot.nodes where node.id != snapshot.hub.id {
            let pid = node.parentID ?? snapshot.hub.id
            rawChildrenByParent[pid, default: []].append(node)
        }

        // Canonical deterministic child sorting:
        // - Depth-1 (Hub children): fabric sortRank, title, id (exact match to legacy orderedGateways)
        // - Depth 2+ (Branch children): non-printer devices -> dedicated printers -> downstream routers -> zone groups
        for (pid, list) in rawChildrenByParent {
            if pid == snapshot.hub.id {
                rawChildrenByParent[pid] = list.sorted { a, b in
                    if a.fabric.sortRank != b.fabric.sortRank {
                        return a.fabric.sortRank < b.fabric.sortRank
                    }
                    let cmp = a.title.localizedCaseInsensitiveCompare(b.title)
                    if cmp != .orderedSame { return cmp == .orderedAscending }
                    return a.id < b.id
                }
            } else {
                rawChildrenByParent[pid] = list.sorted { lhs, rhs in
                    let r1 = childSortRank(lhs)
                    let r2 = childSortRank(rhs)
                    if r1 != r2 { return r1 < r2 }
                    let cmp = lhs.title.localizedCaseInsensitiveCompare(rhs.title)
                    if cmp != .orderedSame { return cmp == .orderedAscending }
                    return lhs.id < rhs.id
                }
            }
        }

        var visibleChildrenByParent: [String: [NetworkMapNode]] = [:]
        var activeCollapsed = Set<String>()
        var hiddenToVisibleAncestorID: [String: String] = [:]
        var visited = Set<String>([snapshot.hub.id])

        func markHiddenDescendants(of parentID: String, ancestorID: String) {
            for child in rawChildrenByParent[parentID] ?? [] {
                guard visited.insert(child.id).inserted else { continue }
                hiddenToVisibleAncestorID[child.id] = ancestorID
                markHiddenDescendants(of: child.id, ancestorID: ancestorID)
            }
        }

        func walkVisible(_ parentID: String) {
            let children = rawChildrenByParent[parentID] ?? []
            var visible: [NetworkMapNode] = []
            visible.reserveCapacity(children.count)
            for child in children {
                guard visited.insert(child.id).inserted else { continue }
                visible.append(child)
                let hasRawChildren = !(rawChildrenByParent[child.id]?.isEmpty ?? true)
                if child.isCollapsible && hasRawChildren && collapsedNodeIDs.contains(child.id) {
                    activeCollapsed.insert(child.id)
                    markHiddenDescendants(of: child.id, ancestorID: child.id)
                } else {
                    walkVisible(child.id)
                }
            }
            if !visible.isEmpty {
                visibleChildrenByParent[parentID] = visible
            }
        }

        walkVisible(snapshot.hub.id)

        return VisibleTree(
            topBranches: visibleChildrenByParent[snapshot.hub.id] ?? [],
            visibleChildrenByParent: visibleChildrenByParent,
            collapsedNodeIDs: activeCollapsed,
            hiddenToVisibleAncestorID: hiddenToVisibleAncestorID
        )
    }

    private static func childSortRank(_ node: NetworkMapNode) -> Int {
        switch node.kind {
        case .localDevice, .remoteDevice, .arapClient:
            return node.isDedicatedPrinter ? 1 : 0
        case .routerGateway:
            return 2
        case .zoneGroup:
            return 3
        case .hub, .localPort, .p2pPeer, .arapGateway:
            return 4
        }
    }

    // MARK: - Top-Down Recursive N-Level Tree

    private enum TopDownBranchMode {
        case empty
        case single
        case hrow
        case spine
    }

    private struct SubtreeMetrics {
        let width: Double
        let height: Double
    }

    private static func layoutTopDown(
        snapshot: NetworkMapSnapshot,
        tree: VisibleTree
    ) -> NetworkMapLayout {
        var placed: [NetworkMapNodeLayout] = []
        var routedEdges: [NetworkMapEdgeLayout] = []
        var tapDots: [NetworkMapTapDot] = []
        var pulsePaths: [String: [NetworkMapPoint]] = [:]

        // Depth 0: Hub centered horizontally at x = 0, top at y = 0
        let hubRect = NetworkMapRect(
            x: (-hubSize.width * 0.5).rounded(),
            y: 0,
            width: hubSize.width,
            height: hubSize.height
        )
        placed.append(NetworkMapNodeLayout(node: snapshot.hub, rect: hubRect))

        let topBranches = tree.topBranches
        if topBranches.isEmpty {
            return makeLayout(
                orientation: .topDown,
                nodes: placed,
                edges: routedEdges,
                tapDots: tapDots,
                pulsePaths: pulsePaths,
                collapsedNodeIDs: tree.collapsedNodeIDs,
                hiddenToVisibleAncestorID: tree.hiddenToVisibleAncestorID
            )
        }

        let edgeByToID = Dictionary(uniqueKeysWithValues: snapshot.edges.map { ($0.toNodeID, $0) })

        // Recursive measurement for indented left-rail spine subtrees (arbitrary depth N).
        var tdMetricsByID: [String: SubtreeMetrics] = [:]
        func measureSpineTD(_ node: NetworkMapNode, isTopGateway: Bool) -> SubtreeMetrics {
            if let cached = tdMetricsByID[node.id] { return cached }
            let sz = cardSize(for: node)
            let children = tree.visibleChildrenByParent[node.id] ?? []
            if children.isEmpty {
                let m = SubtreeMetrics(width: sz.width, height: sz.height)
                tdMetricsByID[node.id] = m
                return m
            }
            var maxChildW = 0.0
            var totalChildH = 0.0
            for (idx, child) in children.enumerated() {
                let cm = measureSpineTD(child, isTopGateway: false)
                maxChildW = max(maxChildW, cm.width)
                totalChildH += cm.height
                if idx < children.count - 1 {
                    let childExpanded = !(tree.visibleChildrenByParent[child.id]?.isEmpty ?? true)
                    totalChildH += rowGap + (childExpanded ? expandedSubtreeExtraGap : 0.0)
                }
            }
            let topGap = isTopGateway ? 30.0 : nestedTopGap
            let m = SubtreeMetrics(
                width: max(sz.width, spineDeviceIndentX + maxChildW),
                height: sz.height + topGap + totalChildH
            )
            tdMetricsByID[node.id] = m
            return m
        }

        let singleBranch = topBranches.count == 1
        // Preserve exact 3-level single-fabric `.single` and `.hrow` modes whenever the solo
        // top branch has only direct leaf devices (zero nested depth-3+ children).
        let soloHasNestedChildren: Bool = {
            guard singleBranch, let only = topBranches.first else { return false }
            let kids = tree.visibleChildrenByParent[only.id] ?? []
            return kids.contains { !(tree.visibleChildrenByParent[$0.id]?.isEmpty ?? true) }
        }()

        struct TopSubtree {
            let gateway: NetworkMapNode
            let children: [NetworkMapNode]
            let mode: TopDownBranchMode
            let width: Double
        }

        let subtrees: [TopSubtree] = topBranches.map { gw in
            let kids = tree.visibleChildrenByParent[gw.id] ?? []
            let n = kids.count
            let gwSz = cardSize(for: gw)
            let mode: TopDownBranchMode
            let width: Double
            if n == 0 {
                mode = .empty
                width = gwSz.width
            } else if singleBranch && !soloHasNestedChildren && n == 1 {
                mode = .single
                width = max(gwSz.width, cardSize(for: kids[0]).width)
            } else if singleBranch && !soloHasNestedChildren && n <= 5 {
                mode = .hrow
                let rowW = kids.reduce(0.0) { $0 + cardSize(for: $1).width } + Double(n - 1) * colGap
                width = max(gwSz.width, rowW)
            } else {
                mode = .spine
                width = measureSpineTD(gw, isTopGateway: true).width
            }
            return TopSubtree(gateway: gw, children: kids, mode: mode, width: width)
        }

        let totalW = subtrees.reduce(0.0) { $0 + $1.width } + Double(subtrees.count - 1) * topDownSubtreeGap
        let gwY = (hubSize.height + 50.0).rounded()
        let topBusY = (hubSize.height + 25.0).rounded()
        let devStartY = (gwY + gatewaySize.height + 30.0).rounded()

        // Precompute Depth-1 gateway top connection centers for center snap-align (±28pt)
        var gwTopCenters: [Double] = []
        do {
            var cxCur = (-totalW * 0.5).rounded()
            for st in subtrees {
                let gwW = cardSize(for: st.gateway).width
                let gwTopX = (st.mode == .spine ? (cxCur + gwW * 0.5) : (cxCur + st.width * 0.5)).rounded()
                gwTopCenters.append(gwTopX)
                cxCur += st.width + topDownSubtreeGap
            }
        }
        let snapped = gwTopCenters.first { abs($0) <= topDownSnapThreshold }
        let hubDropX = (snapped ?? 0.0).rounded()

        // Align Depth-0 hub card center to `hubDropX` so the trunk exits dead-center AND straight!
        placed[0] = NetworkMapNodeLayout(
            node: snapshot.hub,
            rect: NetworkMapRect(
                x: (hubDropX - hubSize.width * 0.5).rounded(),
                y: 0,
                width: hubSize.width,
                height: hubSize.height
            )
        )

        // Horizontal distribution bar across all Depth-1 branches
        let minTrunkX = min(hubDropX, gwTopCenters.min() ?? hubDropX)
        let maxTrunkX = max(hubDropX, gwTopCenters.max() ?? hubDropX)
        let isSingleDirectTrunk = (subtrees.count == 1 && abs(maxTrunkX - minTrunkX) <= 0.5)

        if !isSingleDirectTrunk {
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

        // Recursive placement helper for left-rail indented spine subtrees at any depth.
        func placeSpineChildrenTD(
            parent: NetworkMapNode,
            parentRect: NetworkMapRect,
            parentPath: [NetworkMapPoint],
            parentTopEntryX: Double?,
            isTopGateway: Bool
        ) {
            let children = tree.visibleChildrenByParent[parent.id] ?? []
            guard !children.isEmpty else { return }

            let railFabric = parent.downstreamFabric ?? parent.fabric
            let spineX = (parentRect.minX + spineOffsetX).rounded()
            let childX = (parentRect.minX + spineDeviceIndentX).rounded()
            let topGap = isTopGateway ? 30.0 : nestedTopGap
            var curY = (parentRect.maxY + topGap).rounded()
            var lastRailY = parentRect.maxY.rounded()

            // Orthogonal path continuation inside `parent` from its entry edge to its bottom spine exit
            let baseToSpine: [NetworkMapPoint]
            if let topEntryX = parentTopEntryX {
                baseToSpine = parentPath + [
                    NetworkMapPoint(x: topEntryX, y: parentRect.midY),
                    NetworkMapPoint(x: spineX, y: parentRect.midY),
                    NetworkMapPoint(x: spineX, y: parentRect.maxY),
                ]
            } else {
                baseToSpine = parentPath + [
                    NetworkMapPoint(x: spineX, y: parentRect.midY),
                    NetworkMapPoint(x: spineX, y: parentRect.maxY),
                ]
            }

            for (idx, child) in children.enumerated() {
                let cSz = cardSize(for: child)
                let cMidY = (curY + cSz.height * 0.5).rounded()
                let cRect = NetworkMapRect(x: childX, y: curY, width: cSz.width, height: cSz.height)
                placed.append(NetworkMapNodeLayout(node: child, rect: cRect))

                let railSeg = fabricEdge(
                    id: "rail:\(parent.id):\(idx)",
                    from: parent.id,
                    to: child.id,
                    fabric: railFabric,
                    style: .solid,
                    packets: child.packetCounter &+ parent.packetCounter
                )
                routedEdges.append(NetworkMapEdgeLayout(
                    id: railSeg.id,
                    edge: railSeg,
                    points: [
                        NetworkMapPoint(x: spineX, y: lastRailY),
                        NetworkMapPoint(x: spineX, y: cMidY),
                    ]
                ))

                let tapSeg = fabricEdge(
                    id: edgeByToID[child.id]?.id ?? "edge:\(parent.id)->\(child.id)",
                    from: parent.id,
                    to: child.id,
                    fabric: railFabric,
                    style: .solid,
                    packets: child.packetCounter &+ parent.packetCounter
                )
                routedEdges.append(NetworkMapEdgeLayout(
                    id: tapSeg.id,
                    edge: tapSeg,
                    points: [
                        NetworkMapPoint(x: spineX, y: cMidY),
                        NetworkMapPoint(x: childX, y: cMidY),
                    ],
                    tapStart: true
                ))

                // Crisp 5x5 tap dot at EVERY child tap point along the rail
                tapDots.append(NetworkMapTapDot(x: spineX, y: cMidY, fabric: railFabric))

                let childPath = simplifyOrthogonal(baseToSpine + [
                    NetworkMapPoint(x: spineX, y: cMidY),
                    NetworkMapPoint(x: childX, y: cMidY),
                ])
                pulsePaths[child.id] = childPath

                // Recurse for grandchildren (depth 3, 4, 5, ...)
                placeSpineChildrenTD(
                    parent: child,
                    parentRect: cRect,
                    parentPath: childPath,
                    parentTopEntryX: nil,
                    isTopGateway: false
                )

                lastRailY = cMidY
                let cm = measureSpineTD(child, isTopGateway: false)
                let childExpanded = !(tree.visibleChildrenByParent[child.id]?.isEmpty ?? true)
                curY = (curY + cm.height + rowGap + (childExpanded ? expandedSubtreeExtraGap : 0.0)).rounded()
            }
        }

        var cursorX = (-totalW * 0.5).rounded()
        for (si, st) in subtrees.enumerated() {
            let cx = (cursorX + st.width * 0.5).rounded()
            let gwTopX = gwTopCenters[si]
            let gwSz = cardSize(for: st.gateway)
            // Align gateway flush-left for `.spine` so its vertical rail drops 100% straight down!
            let gwX = (st.mode == .spine ? cursorX : (cx - gwSz.width * 0.5)).rounded()
            let gwRect = NetworkMapRect(x: gwX, y: gwY, width: gwSz.width, height: gwSz.height)
            placed.append(NetworkMapNodeLayout(node: st.gateway, rect: gwRect))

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

            let gwPath = simplifyOrthogonal([
                NetworkMapPoint(x: hubDropX, y: hubSize.height),
                NetworkMapPoint(x: hubDropX, y: topBusY),
                NetworkMapPoint(x: gwTopX, y: topBusY),
                NetworkMapPoint(x: gwTopX, y: gwY),
            ])
            pulsePaths[st.gateway.id] = gwPath

            let railFabric = st.gateway.downstreamFabric ?? st.gateway.fabric

            switch st.mode {
            case .empty:
                break

            case .single:
                let dev = st.children[0]
                let dSz = cardSize(for: dev)
                let dx = (cx - dSz.width * 0.5).rounded()
                let dy = devStartY
                let devRect = NetworkMapRect(x: dx, y: dy, width: dSz.width, height: dSz.height)
                placed.append(NetworkMapNodeLayout(node: dev, rect: devRect))

                let devEdge = fabricEdge(
                    id: edgeByToID[dev.id]?.id ?? "edge:\(st.gateway.id)->\(dev.id)",
                    from: st.gateway.id,
                    to: dev.id,
                    fabric: railFabric,
                    style: .solid,
                    packets: dev.packetCounter &+ st.gateway.packetCounter
                )
                routedEdges.append(NetworkMapEdgeLayout(
                    id: devEdge.id,
                    edge: devEdge,
                    points: [
                        NetworkMapPoint(x: cx, y: gwY + gwSz.height),
                        NetworkMapPoint(x: cx, y: dy),
                    ]
                ))
                pulsePaths[dev.id] = simplifyOrthogonal(gwPath + [
                    NetworkMapPoint(x: cx, y: gwY + gwSz.height),
                    NetworkMapPoint(x: cx, y: dy),
                ])

            case .hrow:
                let subBusY = (gwY + gwSz.height + 15.0).rounded()
                let rowW = st.children.reduce(0.0) { $0 + cardSize(for: $1).width } + Double(st.children.count - 1) * colGap
                let startX = (cx - rowW * 0.5).rounded()
                let devY = devStartY

                let stemEdge = fabricEdge(
                    id: "stem:\(st.gateway.id)",
                    from: st.gateway.id,
                    to: st.gateway.id,
                    fabric: railFabric,
                    style: .solid,
                    packets: st.gateway.packetCounter
                )
                routedEdges.append(NetworkMapEdgeLayout(
                    id: stemEdge.id,
                    edge: stemEdge,
                    points: [
                        NetworkMapPoint(x: cx, y: gwY + gwSz.height),
                        NetworkMapPoint(x: cx, y: subBusY),
                    ]
                ))

                var devCenterXs: [Double] = []
                var rowCurX = startX
                for dev in st.children {
                    let dSz = cardSize(for: dev)
                    let dx = rowCurX.rounded()
                    let dcx = (dx + dSz.width * 0.5).rounded()
                    devCenterXs.append(dcx)
                    let devRect = NetworkMapRect(x: dx, y: devY, width: dSz.width, height: dSz.height)
                    placed.append(NetworkMapNodeLayout(node: dev, rect: devRect))

                    let tapEdge = fabricEdge(
                        id: edgeByToID[dev.id]?.id ?? "edge:\(st.gateway.id)->\(dev.id)",
                        from: st.gateway.id,
                        to: dev.id,
                        fabric: railFabric,
                        style: .solid,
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
                    tapDots.append(NetworkMapTapDot(x: dcx, y: subBusY, fabric: railFabric))

                    pulsePaths[dev.id] = simplifyOrthogonal(gwPath + [
                        NetworkMapPoint(x: cx, y: gwY + gwSz.height),
                        NetworkMapPoint(x: cx, y: subBusY),
                        NetworkMapPoint(x: dcx, y: subBusY),
                        NetworkMapPoint(x: dcx, y: devY),
                    ])
                    rowCurX += dSz.width + colGap
                }

                let uniqueXs = Array(Set([cx] + devCenterXs)).sorted()
                for k in 0..<max(0, uniqueXs.count - 1) {
                    let segEdge = fabricEdge(
                        id: "bus:\(st.gateway.id):\(k)",
                        from: st.gateway.id,
                        to: st.gateway.id,
                        fabric: railFabric,
                        style: .solid,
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
                placeSpineChildrenTD(
                    parent: st.gateway,
                    parentRect: gwRect,
                    parentPath: gwPath,
                    parentTopEntryX: gwTopX,
                    isTopGateway: true
                )
            }

            cursorX += st.width + topDownSubtreeGap
        }

        return makeLayout(
            orientation: .topDown,
            nodes: placed,
            edges: routedEdges,
            tapDots: tapDots,
            pulsePaths: pulsePaths,
            collapsedNodeIDs: tree.collapsedNodeIDs,
            hiddenToVisibleAncestorID: tree.hiddenToVisibleAncestorID
        )
    }

    // MARK: - Left-to-Right Recursive N-Level Tree

    private static func layoutLeftToRight(
        snapshot: NetworkMapSnapshot,
        tree: VisibleTree
    ) -> NetworkMapLayout {
        var placed: [NetworkMapNodeLayout] = []
        var routedEdges: [NetworkMapEdgeLayout] = []
        var tapDots: [NetworkMapTapDot] = []
        var pulsePaths: [String: [NetworkMapPoint]] = [:]

        // Depth 0: Hub at x = 0, centered vertically at y = 0
        let hubRect = NetworkMapRect(
            x: 0,
            y: (-hubSize.height * 0.5).rounded(),
            width: hubSize.width,
            height: hubSize.height
        )
        placed.append(NetworkMapNodeLayout(node: snapshot.hub, rect: hubRect))

        let topBranches = tree.topBranches
        if topBranches.isEmpty {
            return makeLayout(
                orientation: .leftToRight,
                nodes: placed,
                edges: routedEdges,
                tapDots: tapDots,
                pulsePaths: pulsePaths,
                collapsedNodeIDs: tree.collapsedNodeIDs,
                hiddenToVisibleAncestorID: tree.hiddenToVisibleAncestorID
            )
        }

        let edgeByToID = Dictionary(uniqueKeysWithValues: snapshot.edges.map { ($0.toNodeID, $0) })

        // Recursive vertical band measurement for arbitrary depth N in Left-to-Right orientation.
        var lrHeightByID: [String: Double] = [:]
        func measureHeightLR(_ node: NetworkMapNode) -> Double {
            if let cached = lrHeightByID[node.id] { return cached }
            let sz = cardSize(for: node)
            let children = tree.visibleChildrenByParent[node.id] ?? []
            if children.isEmpty {
                lrHeightByID[node.id] = sz.height
                return sz.height
            }
            if children.count == 1 {
                let h = max(sz.height, measureHeightLR(children[0]))
                lrHeightByID[node.id] = h
                return h
            }
            var totalH = 0.0
            for (idx, child) in children.enumerated() {
                totalH += measureHeightLR(child)
                if idx < children.count - 1 {
                    let prevExpanded = !(tree.visibleChildrenByParent[child.id]?.isEmpty ?? true)
                    let nextExpanded = !(tree.visibleChildrenByParent[children[idx + 1].id]?.isEmpty ?? true)
                    totalH += rowGap + ((prevExpanded || nextExpanded) ? leftRightExpandedSubtreeExtraGap : 0.0)
                }
            }
            let h = max(sz.height, totalH)
            lrHeightByID[node.id] = h
            return h
        }

        let branchHeights = topBranches.map { measureHeightLR($0) }
        let totalH = branchHeights.reduce(0.0, +) + Double(topBranches.count - 1) * leftRightSubtreeGap
        let gwX = (hubSize.width + 64.0).rounded()
        let trunkX = (hubSize.width + 32.0).rounded()

        // Precompute Depth-1 gateway vertical band tops & centers for center snap-align (±24pt)
        var gwBandTops: [Double] = []
        var gwCenters: [Double] = []
        do {
            var yCur = (-totalH * 0.5).rounded()
            for bh in branchHeights {
                gwBandTops.append(yCur)
                gwCenters.append((yCur + bh * 0.5).rounded())
                yCur += bh + leftRightSubtreeGap
            }
        }
        let snapped = gwCenters.first { abs($0) <= leftRightSnapThreshold }
        let hubDropY = (snapped ?? 0.0).rounded()

        // Align Depth-0 hub card center to `hubDropY` so the trunk exits dead-center AND straight!
        placed[0] = NetworkMapNodeLayout(
            node: snapshot.hub,
            rect: NetworkMapRect(
                x: 0,
                y: (hubDropY - hubSize.height * 0.5).rounded(),
                width: hubSize.width,
                height: hubSize.height
            )
        )

        let minTrunkY = min(hubDropY, gwCenters.min() ?? hubDropY)
        let maxTrunkY = max(hubDropY, gwCenters.max() ?? hubDropY)
        let isSingleDirectTrunk = (topBranches.count == 1 && abs(maxTrunkY - minTrunkY) <= 0.5)

        if !isSingleDirectTrunk {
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

        // Recursive placement helper for arbitrary depth N in Left-to-Right orientation.
        func placeChildrenLR(
            parent: NetworkMapNode,
            parentRect: NetworkMapRect,
            bandTopY: Double,
            bandHeight: Double,
            parentPath: [NetworkMapPoint]
        ) {
            let children = tree.visibleChildrenByParent[parent.id] ?? []
            guard !children.isEmpty else { return }

            let railFabric = parent.downstreamFabric ?? parent.fabric
            let cy = parentRect.midY.rounded()
            let childX = (parentRect.maxX + leftRightColStepX).rounded()

            if children.count == 1 {
                let child = children[0]
                let cSz = cardSize(for: child)
                let cRect = NetworkMapRect(
                    x: childX,
                    y: (cy - cSz.height * 0.5).rounded(),
                    width: cSz.width,
                    height: cSz.height
                )
                placed.append(NetworkMapNodeLayout(node: child, rect: cRect))

                let devEdge = fabricEdge(
                    id: edgeByToID[child.id]?.id ?? "edge:\(parent.id)->\(child.id)",
                    from: parent.id,
                    to: child.id,
                    fabric: railFabric,
                    style: .solid,
                    packets: child.packetCounter &+ parent.packetCounter
                )
                routedEdges.append(NetworkMapEdgeLayout(
                    id: devEdge.id,
                    edge: devEdge,
                    points: [
                        NetworkMapPoint(x: parentRect.maxX, y: cy),
                        NetworkMapPoint(x: childX, y: cy),
                    ]
                ))

                let childPath = simplifyOrthogonal(parentPath + [
                    NetworkMapPoint(x: parentRect.maxX, y: cy),
                    NetworkMapPoint(x: childX, y: cy),
                ])
                pulsePaths[child.id] = childPath

                placeChildrenLR(
                    parent: child,
                    parentRect: cRect,
                    bandTopY: bandTopY,
                    bandHeight: bandHeight,
                    parentPath: childPath
                )
                return
            }

            // 2+ children: crisp vertical splitter bar at `parentRect.maxX + 17`
            let subBusX = (parentRect.maxX + leftRightColStepX * 0.5).rounded()
            var childrenTotalH = 0.0
            let childHeights = children.map { measureHeightLR($0) }
            for (idx, ch) in childHeights.enumerated() {
                childrenTotalH += ch
                if idx < children.count - 1 {
                    let prevExpanded = !(tree.visibleChildrenByParent[children[idx].id]?.isEmpty ?? true)
                    let nextExpanded = !(tree.visibleChildrenByParent[children[idx + 1].id]?.isEmpty ?? true)
                    childrenTotalH += rowGap + ((prevExpanded || nextExpanded) ? leftRightExpandedSubtreeExtraGap : 0.0)
                }
            }

            let stemEdge = fabricEdge(
                id: "stem:\(parent.id)",
                from: parent.id,
                to: parent.id,
                fabric: railFabric,
                style: .solid,
                packets: parent.packetCounter
            )
            routedEdges.append(NetworkMapEdgeLayout(
                id: stemEdge.id,
                edge: stemEdge,
                points: [
                    NetworkMapPoint(x: parentRect.maxX, y: cy),
                    NetworkMapPoint(x: subBusX, y: cy),
                ]
            ))

            var childMidYs: [Double] = []
            var yCur = (cy - childrenTotalH * 0.5).rounded()
            for (idx, child) in children.enumerated() {
                let cBandH = childHeights[idx]
                let cSz = cardSize(for: child)
                let cMidY = (yCur + cBandH * 0.5).rounded()
                childMidYs.append(cMidY)
                let cRect = NetworkMapRect(
                    x: childX,
                    y: (cMidY - cSz.height * 0.5).rounded(),
                    width: cSz.width,
                    height: cSz.height
                )
                placed.append(NetworkMapNodeLayout(node: child, rect: cRect))

                let tapEdge = fabricEdge(
                    id: edgeByToID[child.id]?.id ?? "edge:\(parent.id)->\(child.id)",
                    from: parent.id,
                    to: child.id,
                    fabric: railFabric,
                    style: .solid,
                    packets: child.packetCounter &+ parent.packetCounter
                )
                routedEdges.append(NetworkMapEdgeLayout(
                    id: tapEdge.id,
                    edge: tapEdge,
                    points: [
                        NetworkMapPoint(x: subBusX, y: cMidY),
                        NetworkMapPoint(x: childX, y: cMidY),
                    ],
                    tapStart: true
                ))

                // Crisp 5x5 tap dot at EVERY child tap point
                tapDots.append(NetworkMapTapDot(x: subBusX, y: cMidY, fabric: railFabric))

                let childPath = simplifyOrthogonal(parentPath + [
                    NetworkMapPoint(x: parentRect.maxX, y: cy),
                    NetworkMapPoint(x: subBusX, y: cy),
                    NetworkMapPoint(x: subBusX, y: cMidY),
                    NetworkMapPoint(x: childX, y: cMidY),
                ])
                pulsePaths[child.id] = childPath

                // Recurse into grandchildren (depth 3, 4, 5, ...)
                placeChildrenLR(
                    parent: child,
                    parentRect: cRect,
                    bandTopY: yCur,
                    bandHeight: cBandH,
                    parentPath: childPath
                )

                if idx < children.count - 1 {
                    let prevExpanded = !(tree.visibleChildrenByParent[child.id]?.isEmpty ?? true)
                    let nextExpanded = !(tree.visibleChildrenByParent[children[idx + 1].id]?.isEmpty ?? true)
                    yCur = (yCur + cBandH + rowGap + ((prevExpanded || nextExpanded) ? leftRightExpandedSubtreeExtraGap : 0.0)).rounded()
                }
            }

            let allYs = Array(Set([cy] + childMidYs)).sorted()
            for k in 0..<max(0, allYs.count - 1) {
                let segEdge = fabricEdge(
                    id: "bus:\(parent.id):\(k)",
                    from: parent.id,
                    to: parent.id,
                    fabric: railFabric,
                    style: .solid,
                    packets: parent.packetCounter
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

        for (si, gw) in topBranches.enumerated() {
            let cy = gwCenters[si]
            let gwSz = cardSize(for: gw)
            let gwRect = NetworkMapRect(
                x: gwX,
                y: (cy - gwSz.height * 0.5).rounded(),
                width: gwSz.width,
                height: gwSz.height
            )
            placed.append(NetworkMapNodeLayout(node: gw, rect: gwRect))

            let existingGwEdge = edgeByToID[gw.id]
            let gwStubStyle = trunkStubStyle(for: gw, logicalEdge: existingGwEdge)
            let gwLogicalEdge = existingGwEdge ?? NetworkMapEdge(
                id: "edge:\(snapshot.hub.id)->\(gw.id)",
                fromNodeID: snapshot.hub.id,
                toNodeID: gw.id,
                fabric: gw.fabric,
                isTrunk: true,
                style: gwStubStyle,
                packetCounter: gw.packetCounter
            )
            let gwStubEdge = NetworkMapEdge(
                id: gwLogicalEdge.id,
                fromNodeID: gwLogicalEdge.fromNodeID,
                toNodeID: gwLogicalEdge.toNodeID,
                fabric: gw.fabric,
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
            pulsePaths[gw.id] = gwPath

            placeChildrenLR(
                parent: gw,
                parentRect: gwRect,
                bandTopY: gwBandTops[si],
                bandHeight: branchHeights[si],
                parentPath: gwPath
            )
        }

        return makeLayout(
            orientation: .leftToRight,
            nodes: placed,
            edges: routedEdges,
            tapDots: tapDots,
            pulsePaths: pulsePaths,
            collapsedNodeIDs: tree.collapsedNodeIDs,
            hiddenToVisibleAncestorID: tree.hiddenToVisibleAncestorID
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
        pulsePaths: [String: [NetworkMapPoint]],
        collapsedNodeIDs: Set<String> = [],
        hiddenToVisibleAncestorID: [String: String] = [:]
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
            collapsedNodeIDs: collapsedNodeIDs,
            hiddenToVisibleAncestorID: hiddenToVisibleAncestorID,
            bounds: bounds
        )
    }
}
