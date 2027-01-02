// NetworkMapInput.swift
// AfterTalkClient
//
// Plain inputs that the app collects from its live services and hands to
// `NetworkMapSnapshot.build(from:)`.

import Foundation

// MARK: - Pure Builder Inputs

/// A network that this computer is on, for the Network Map.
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

/// A name that was found with AppleTalk, for the Network Map.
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

/// A file server that was found over TCP/IP, for the Network Map.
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

/// A computer that can be controlled from here, for the Network Map.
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

/// A Mac that uses the MacIP gateway, for the Network Map.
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

/// A peer, for the Network Map.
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

/// Another router, for the Network Map.
public struct NetworkMapRouterGatewayInput: Sendable, Equatable {
    public let id: String
    public let label: String
    public let isAURP: Bool
    public let portID: String
    /// The interface of that port, when it is not the same as `portID`.
    public let interfaceName: String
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
        interfaceName: String? = nil,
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
        self.interfaceName = interfaceName ?? portID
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
            && lhs.interfaceName == rhs.interfaceName
            && lhs.nextHopAddress == rhs.nextHopAddress
            && lhs.hopCount == rhs.hopCount
            && lhs.zones == rhs.zones
            && lhs.packetCounter == rhs.packetCounter
            && lhs.networkRanges.count == rhs.networkRanges.count
            && zip(lhs.networkRanges, rhs.networkRanges).allSatisfy { $0.start == $1.start && $0.end == $1.end }
    }
}

/// A computer that has dialed in, for the Network Map.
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

/// Packets that two other computers exchange, for the Network Map.
///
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
    /// Which nodes the user opened or closed, by node ID. The others are as they are at first: routers open,
    /// zones and the tunnels' item closed.
    public var openNodes: [String: Bool]
    /// The zones (``NetworkMapSnapshot/zoneKey(_:)``) of which it is known what is there. Without that, an empty zone shows no count.
    public var searchedZones: Set<String>
    /// The user's name for the item that holds all AURP tunnels.
    public var tunnelGroupName: String?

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
        peerFlows: [NetworkMapPeerFlowInput] = [],
        openNodes: [String: Bool] = [:],
        searchedZones: Set<String> = [],
        tunnelGroupName: String? = nil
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
        self.openNodes = openNodes
        self.searchedZones = searchedZones
        self.tunnelGroupName = tunnelGroupName
    }
}
