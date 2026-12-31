// MacIPGateway.swift
// MacIPGateway
//
// Full MacIP / KIP Gateway actor implementing:
// - Authentic NBP advertisement (`<gatewayIP>:IPGATEWAY@*` for wildcard lookups per
//   MacTCP 2.0.6 `iplp 128` `findKIP @ 0x09c8` -> `FUN_00000bc4` and Apple IP Gateway 1.0
//   `DRVR 69` `FUN_00001eb8`) and scoped NBP Proxy ARP (gateway IP + off-subnet IPs only,
//   preserving MacTCP 2.0.6 `Atlk_probe @ 0x0834` duplicate checks for manual on-subnet hosts)
// - Authentic KIP / MacIPGP ATP control plane (`1=IPGP_ASSIGN`, `2=IPGP_NAME`, `3=IPGP_SERVER`,
//   `4=IPGP_STATIC`, `5=IPGP_RELEASE`, `6=IPGP_BROADCAST`) with ALO + XO transaction handling
//   (verified against MacTCP 2.0.6 `kipGetIPAddr @ 0x0712`, `kipGetDNSAddr @ 0x0776`, and
//   Apple IP Gateway 1.0 `DRVR 69 @ 0x3a98` -> `FUN_00001706` / `FUN_00001982`)
// - DDP protocol type 22 (0x16) IPv4 data plane on static socket 72 (0x48) with checksum
//   verification, 576-byte MTU fragmentation/reassembly, TCP MSS clamping (<= 536),
//   NBP ARP fallback, Mac-to-Mac subnet forwarding, and zero-root userspace NAT.

public import Foundation
public import AppleTalkCore
import Logging

private let macipLogger = Logger(label: "com.codebutler.aftertalk.macip")

// MARK: - Configuration, Events, and Live Snapshot

/// Validation errors thrown when constructing ``MacIPGatewayConfiguration`` from CLI/GUI/MCP options.
public enum MacIPGatewayConfigError: Error, LocalizedError, Equatable, Sendable {
    case invalidSubnet(String)
    case invalidIPv4Address(field: String, value: String)
    case invalidPoolRange(start: String, end: String)

    public var errorDescription: String? {
        switch self {
        case .invalidSubnet(let raw):
            return "Invalid MacIP subnet CIDR '\(raw)'. Expected e.g. '192.168.199.0/24'."
        case .invalidIPv4Address(let field, let value):
            return "Invalid IPv4 address '\(value)' for MacIP \(field)."
        case .invalidPoolRange(let start, let end):
            return "Invalid MacIP pool range '\(start)...\(end)'. Start must be <= end and within the configured subnet."
        }
    }
}

public struct MacIPGatewayConfiguration: Sendable, Equatable {
    /// Canonical single-source-of-truth defaults shared across `AfterTalkCLI`, `AfterTalkGUI`, and `AfterTalkMCP`.
    public enum Defaults {
        public static let gatewayName = "AfterTalk MacIP"
        public static let zone = "*"
        public static let subnetCIDR = "192.168.199.0/24"
        public static let socket: UInt8 = MacIPConstants.defaultSocket
        public static let mtu: Int = MacIPMTU.defaultMTU
        public static let leaseDuration: TimeInterval = 3600
        public static let enableICMPProxy = true
    }

    public var gatewayName: String
    public var zone: String
    public var subnet: IPv4Subnet
    public var gatewayIP: IPv4Address
    public var poolRange: ClosedRange<IPv4Address>
    public var dnsServer: IPv4Address
    public var secondaryDNSServer: IPv4Address?
    public var socket: UInt8
    public var mtu: Int
    public var leaseDuration: TimeInterval
    public var enableICMPProxy: Bool
    /// Services on this host that Macs may reach at the gateway address.
    public var hostServices: NATHostServices

    public init(
        gatewayName: String = Defaults.gatewayName,
        zone: String = Defaults.zone,
        subnet: IPv4Subnet = .defaultMacIP,
        gatewayIP: IPv4Address? = nil,
        poolRange: ClosedRange<IPv4Address>? = nil,
        dnsServer: IPv4Address = SystemDNSResolver.defaultDNSServer(),
        secondaryDNSServer: IPv4Address? = nil,
        socket: UInt8 = Defaults.socket,
        mtu: Int = Defaults.mtu,
        leaseDuration: TimeInterval = Defaults.leaseDuration,
        enableICMPProxy: Bool = Defaults.enableICMPProxy,
        hostServices: NATHostServices = .standard
    ) {
        self.hostServices = hostServices
        self.gatewayName = gatewayName
        self.zone = zone
        self.subnet = subnet
        self.gatewayIP = gatewayIP ?? subnet.defaultGateway
        self.poolRange = poolRange ?? subnet.defaultDynamicPool
        self.dnsServer = dnsServer
        self.secondaryDNSServer = secondaryDNSServer
        self.socket = socket
        self.mtu = max(128, min(mtu, MacIPMTU.maxDDPPayload))
        self.leaseDuration = max(30, leaseDuration)
        self.enableICMPProxy = enableICMPProxy
    }

    /// Build a validated ``MacIPGatewayConfiguration`` from string/scalar frontend options.
    public static func build(
        gatewayName: String? = nil,
        zone: String? = nil,
        subnetCIDR: String? = nil,
        gatewayIP: String? = nil,
        poolStart: String? = nil,
        poolEnd: String? = nil,
        dnsServer: String? = nil,
        secondaryDNSServer: String? = nil,
        socket: UInt8 = Defaults.socket,
        mtu: Int = Defaults.mtu,
        leaseDuration: TimeInterval = Defaults.leaseDuration,
        enableICMPProxy: Bool = Defaults.enableICMPProxy,
        additionalHostPorts: [UInt16] = []
    ) throws -> MacIPGatewayConfiguration {
        let trimmedName = (gatewayName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveName = trimmedName.isEmpty ? Defaults.gatewayName : trimmedName
        let trimmedZone = (zone ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveZone = trimmedZone.isEmpty ? Defaults.zone : trimmedZone

        let trimmedSubnet = (subnetCIDR ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveCIDR = trimmedSubnet.isEmpty ? Defaults.subnetCIDR : trimmedSubnet
        guard let parsedSubnet = IPv4Subnet(cidr: effectiveCIDR) else {
            throw MacIPGatewayConfigError.invalidSubnet(effectiveCIDR)
        }

        let parsedGateway: IPv4Address?
        if let rawGW = gatewayIP?.trimmingCharacters(in: .whitespacesAndNewlines), !rawGW.isEmpty {
            guard let ip = IPv4Address(rawGW) else {
                throw MacIPGatewayConfigError.invalidIPv4Address(field: "gateway_ip", value: rawGW)
            }
            parsedGateway = ip
        } else {
            parsedGateway = nil
        }

        let parsedPool: ClosedRange<IPv4Address>?
        let trimmedStart = (poolStart ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedEnd = (poolEnd ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedStart.isEmpty || !trimmedEnd.isEmpty {
            guard let startIP = IPv4Address(trimmedStart),
                  let endIP = IPv4Address(trimmedEnd),
                  startIP.rawValue <= endIP.rawValue,
                  parsedSubnet.contains(startIP),
                  parsedSubnet.contains(endIP) else {
                throw MacIPGatewayConfigError.invalidPoolRange(start: trimmedStart, end: trimmedEnd)
            }
            parsedPool = startIP...endIP
        } else {
            parsedPool = nil
        }

        let parsedDNS: IPv4Address
        if let rawDNS = dnsServer?.trimmingCharacters(in: .whitespacesAndNewlines), !rawDNS.isEmpty {
            guard let ip = IPv4Address(rawDNS) else {
                throw MacIPGatewayConfigError.invalidIPv4Address(field: "dns_server", value: rawDNS)
            }
            parsedDNS = ip
        } else {
            parsedDNS = SystemDNSResolver.defaultDNSServer()
        }

        let parsedSecondaryDNS: IPv4Address?
        if let rawSec = secondaryDNSServer?.trimmingCharacters(in: .whitespacesAndNewlines), !rawSec.isEmpty {
            guard let ip = IPv4Address(rawSec) else {
                throw MacIPGatewayConfigError.invalidIPv4Address(field: "secondary_dns_server", value: rawSec)
            }
            parsedSecondaryDNS = ip
        } else {
            parsedSecondaryDNS = nil
        }

        return MacIPGatewayConfiguration(
            gatewayName: effectiveName,
            zone: effectiveZone,
            subnet: parsedSubnet,
            gatewayIP: parsedGateway,
            poolRange: parsedPool,
            dnsServer: parsedDNS,
            secondaryDNSServer: parsedSecondaryDNS,
            socket: socket,
            mtu: mtu,
            leaseDuration: leaseDuration,
            enableICMPProxy: enableICMPProxy,
            hostServices: .standard(adding: additionalHostPorts)
        )
    }
}

public enum MacIPGatewayEvent: Sendable, Equatable {
    case started(address: AppleTalkAddress, interface: String)
    case leaseAssigned(MacIPLease)
    case leaseStaticConfirmed(MacIPLease)
    case leaseReleased(ip: IPv4Address, client: AppleTalkAddress)
    case hostnameResolved(hostname: String, ip: IPv4Address?, client: AppleTalkAddress)
    case stopped
}

public struct MacIPGatewaySnapshot: Sendable, Equatable {
    public let isRunning: Bool
    public let gatewayName: String
    public let interface: String
    public let boundAddress: AppleTalkAddress?
    public let subnet: IPv4Subnet
    public let gatewayIP: IPv4Address
    public let dnsServer: IPv4Address
    public let leases: [MacIPLease]
    public let activeTCPConnections: Int
    public let activeUDPFlows: Int
    public let totalPacketsRx: UInt64
    public let totalPacketsTx: UInt64
    public let totalBytesRx: UInt64
    public let totalBytesTx: UInt64
    public let startedAt: Date?

    /// Inactive placeholder snapshot representing a stopped MacIP/KIP gateway
    /// (DDP protocol type 22 / NBP `IPGATEWAY`, IETF MacIP-1) with no bound address or active leases.
    public static let stopped = MacIPGatewaySnapshot(
        isRunning: false,
        gatewayName: "",
        interface: "",
        boundAddress: nil,
        subnet: .defaultMacIP,
        gatewayIP: IPv4Subnet.defaultMacIP.defaultGateway,
        dnsServer: IPv4Address(1, 1, 1, 1),
        leases: [],
        activeTCPConnections: 0,
        activeUDPFlows: 0,
        totalPacketsRx: 0,
        totalPacketsTx: 0,
        totalBytesRx: 0,
        totalBytesTx: 0,
        startedAt: nil
    )

    public init(
        isRunning: Bool,
        gatewayName: String,
        interface: String,
        boundAddress: AppleTalkAddress?,
        subnet: IPv4Subnet,
        gatewayIP: IPv4Address,
        dnsServer: IPv4Address,
        leases: [MacIPLease],
        activeTCPConnections: Int,
        activeUDPFlows: Int,
        totalPacketsRx: UInt64,
        totalPacketsTx: UInt64,
        totalBytesRx: UInt64,
        totalBytesTx: UInt64,
        startedAt: Date?
    ) {
        self.isRunning = isRunning
        self.gatewayName = gatewayName
        self.interface = interface
        self.boundAddress = boundAddress
        self.subnet = subnet
        self.gatewayIP = gatewayIP
        self.dnsServer = dnsServer
        self.leases = leases
        self.activeTCPConnections = activeTCPConnections
        self.activeUDPFlows = activeUDPFlows
        self.totalPacketsRx = totalPacketsRx
        self.totalPacketsTx = totalPacketsTx
        self.totalBytesRx = totalBytesRx
        self.totalBytesTx = totalBytesTx
        self.startedAt = startedAt
    }
}

#if !os(WASI)

// MARK: - MacIP Gateway Actor

/// MacIP / KIP Gateway actor supporting both `AppleTalkNode` (EtherTalk) and
/// standalone `AppleTalkDatagramIO` (`LocalAppleTalkService`, `LToUDPService`, `AURPTunnelService`, `XPCDDPDatagramIO`).
public actor MacIPGateway {
    private enum Mode {
        case node(AppleTalkNode)
        case standalone(io: any AppleTalkDatagramIO, interface: String, preferredAddress: AppleTalkAddress?, ownsIO: Bool)
    }

    private struct XOKey: Hashable {
        let requester: AppleTalkAddress
        let transactionID: UInt16
    }

    private struct CachedXOReply {
        let payload: Data
        var lastActivityAt: Date
        /// How long the client asked the reply to be kept (Ch. 9 p. 9-15, TRel timeout).
        let releaseTimeout: TimeInterval
    }

    /// Most exactly-once replies kept at a time. Clients whose TRel is lost, or never sent, would
    /// otherwise fill memory. Losing one only means that the request is answered again.
    private static let maxCachedReplies = 256

    public let configuration: MacIPGatewayConfiguration
    private let mode: Mode
    private let hostnameResolver: @Sendable (String) async -> IPv4Address?
    private let onEvent: (@Sendable (MacIPGatewayEvent) async -> Void)?

    private var leases: MacIPLeaseManager
    private var reassembler = IPv4Reassembler()
    private var natEngine: UserspaceNATEngine?

    private var gatewayIO: (any AppleTalkDatagramIO)?
    private var gatewayAddress: AppleTalkAddress?
    private var interfaceName: String = ""
    private var learnedLocalZone: String?
    private var isStandaloneMode = false
    private var isRunning = false
    private var startedAt: Date?

    private var readerTask: Task<Void, Never>?
    private var xoCache: [XOKey: CachedXOReply] = [:]
    var keptReplyCount: Int { xoCache.count }
    private var pendingNBPPackets: [IPv4Address: [(data: Data, queuedAt: Date)]] = [:]
    private var lastNBPLookupSent: [IPv4Address: Date] = [:]
    private var nextNBPID: UInt8 = 1
    /// `IPGP_NAME` requests whose hostname is being resolved.
    private var nameLookups: Set<XOKey> = []
    private static let maxNameLookups = 16

    private var totalPacketsRx: UInt64 = 0
    private var totalPacketsTx: UInt64 = 0
    private var totalBytesRx: UInt64 = 0
    private var totalBytesTx: UInt64 = 0

    /// Create a MacIP gateway running on an existing `AppleTalkNode` (e.g. EtherTalk or virtual wire).
    public init(
        node: AppleTalkNode,
        configuration: MacIPGatewayConfiguration = MacIPGatewayConfiguration(),
        hostnameResolver: (@Sendable (String) async -> IPv4Address?)? = nil,
        onEvent: (@Sendable (MacIPGatewayEvent) async -> Void)? = nil
    ) {
        self.mode = .node(node)
        self.configuration = configuration
        self.hostnameResolver = hostnameResolver ?? HostnameResolver.resolveIPv4
        self.onEvent = onEvent
        self.leases = MacIPLeaseManager(
            subnet: configuration.subnet,
            gatewayIP: configuration.gatewayIP,
            poolRange: configuration.poolRange,
            leaseDuration: configuration.leaseDuration
        )
    }

    /// Create a standalone MacIP gateway running directly over any `AppleTalkDatagramIO`
    /// (`LocalAppleTalkService`, `LToUDPService`, `AURPTunnelService`, `XPCDDPDatagramIO`).
    public init(
        io: any AppleTalkDatagramIO,
        interface: String,
        localAddress: AppleTalkAddress? = nil,
        ownsIO: Bool = true,
        configuration: MacIPGatewayConfiguration = MacIPGatewayConfiguration(),
        hostnameResolver: (@Sendable (String) async -> IPv4Address?)? = nil,
        onEvent: (@Sendable (MacIPGatewayEvent) async -> Void)? = nil
    ) {
        self.mode = .standalone(io: io, interface: interface, preferredAddress: localAddress, ownsIO: ownsIO)
        self.configuration = configuration
        self.interfaceName = interface
        self.hostnameResolver = hostnameResolver ?? HostnameResolver.resolveIPv4
        self.onEvent = onEvent
        self.leases = MacIPLeaseManager(
            subnet: configuration.subnet,
            gatewayIP: configuration.gatewayIP,
            poolRange: configuration.poolRange,
            leaseDuration: configuration.leaseDuration
        )
    }

    public var listeningAddress: AppleTalkAddress? { gatewayAddress }

    private var isStarting = false
    private var lifecycleGeneration: UInt64 = 0

    /// Start the MacIP gateway, bind DDP socket (default 72), register NBP `IPGATEWAY`,
    /// start the userspace NAT engine, and begin processing KIP ATP & DDP type 22 packets.
    @discardableResult
    public func start() async throws -> AppleTalkAddress {
        guard !isRunning else {
            return gatewayAddress ?? AppleTalkAddress(network: 0, node: 0, socket: configuration.socket)
        }
        guard !isStarting else { throw CancellationError() }
        isStarting = true
        lifecycleGeneration &+= 1
        let gen = lifecycleGeneration
        defer {
            if lifecycleGeneration == gen {
                isStarting = false
            }
        }

        switch mode {
        case .node(let node):
            isStandaloneMode = false
            let socket = try await node.openSocket(configuration.socket)
            guard lifecycleGeneration == gen else {
                await socket.close()
                throw CancellationError()
            }
            // Register `<gatewayIP>:IPGATEWAY@<zone>` exclusively for `IPGATEWAY` (matching
            // Apple IP Gateway 1.0 `DRVR 69` `FUN_00001eb8`). MacTCP 2.0.6 (`iplp 128`
            // `findKIP @ 0x09c8` -> `FUN_00000bc4`) issues `=:IPGATEWAY@<zone>` (`maxToGet = 1`)
            // and unconditionally parses the returned NBP object string as dotted-decimal IPv4
            // without bounds checks; registering non-IPv4 aliases like `"AfterTalk MacIP"` on
            // the same NBP type would corrupt MacTCP's gateway IP parsing.
            let gwIPStr = configuration.gatewayIP.description
            do {
                try socket.registerNBPName(
                    object: gwIPStr,
                    type: MacIPConstants.nbpGatewayType,
                    zone: configuration.zone
                )
            } catch {
                await socket.close()
                throw error
            }
            // Register `<gatewayIP>:IPADDRESS@<zone>` so peers resolve the gateway's own IPv4
            // address to socket 72 (IETF MacIP-1 §3.2.4.3).
            try? socket.registerNBPName(
                object: gwIPStr,
                type: MacIPConstants.nbpAddressType,
                zone: configuration.zone
            )
            self.gatewayIO = socket
            self.gatewayAddress = socket.address
            self.interfaceName = "node"

        case .standalone(let io, let interface, let preferredAddress, let ownsIO):
            isStandaloneMode = true
            self.interfaceName = interface
            if ownsIO {
                try await io.open(interface: interface, promiscuous: true)
            }
            guard lifecycleGeneration == gen else {
                if ownsIO { await io.close() }
                throw CancellationError()
            }
            let acquired: AppleTalkAddress
            do {
                if let preferred = preferredAddress {
                    try await io.setLocalAddress(network: preferred.network, node: preferred.node)
                    acquired = preferred
                } else if let selfAddressing = io as? any AppleTalkSelfAddressingIO,
                          let assigned = await selfAddressing.acquiredLocalAddress(), assigned.network != 0 {
                    // The transport already owns an address (LToUDP, TashTalk): probing for a
                    // second one would answer from an address that the link does not receive on.
                    // Without a network number it is not complete: the discovery below keeps it
                    // and asks a router.
                    acquired = assigned
                } else {
                    let (addr, discovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
                        interface: interface,
                        io: io,
                        replySocket: configuration.socket,
                        fetchZoneList: false,
                        probeTimeout: .milliseconds(350)
                    )
                    acquired = addr
                    self.learnedLocalZone = discovery.myZone
                }
            } catch {
                if ownsIO { await io.close() }
                throw error
            }
            guard lifecycleGeneration == gen else {
                if ownsIO { await io.close() }
                throw CancellationError()
            }
            self.gatewayIO = io
            self.gatewayAddress = AppleTalkAddress(
                network: acquired.network,
                node: acquired.node,
                socket: configuration.socket
            )
        }

        let nat = UserspaceNATEngine(
            gatewayIP: configuration.gatewayIP,
            dnsServer: configuration.dnsServer,
            maxTCPMSS: MacIPMTU.clampedTCPMSS,
            enableICMPProxy: configuration.enableICMPProxy,
            hostServices: configuration.hostServices,
            emitIPv4: { [weak self] ipv4Data in
                await self?.sendOutboundIPv4ToMac(ipv4Data)
            }
        )
        await nat.start()
        guard lifecycleGeneration == gen else {
            await nat.stop()
            await stop()
            throw CancellationError()
        }
        self.natEngine = nat

        isRunning = true
        startedAt = Date()

        readerTask = Task { [weak self] in
            guard let self else { return }
            await self.runReadLoop()
        }

        let bound = gatewayAddress!
        macipLogger.info(
            "MacIPGateway '\(configuration.gatewayIP):\(MacIPConstants.nbpGatewayType)@\(configuration.zone)' (\(configuration.gatewayName)) listening on \(bound.network).\(bound.node).\(bound.socket) (subnet \(configuration.subnet), gw \(configuration.gatewayIP), dns \(configuration.dnsServer))"
        )
        await onEvent?(.started(address: bound, interface: interfaceName))
        return bound
    }

    /// Stop the gateway, shut down all NAT sockets, and release the AppleTalk socket.
    public func stop() async {
        lifecycleGeneration &+= 1
        isStarting = false
        guard isRunning || gatewayIO != nil else { return }
        isRunning = false

        readerTask?.cancel()
        readerTask = nil

        if let nat = natEngine {
            natEngine = nil
            await nat.stop()
        }

        xoCache.removeAll()
        pendingNBPPackets.removeAll()
        lastNBPLookupSent.removeAll()

        switch mode {
        case .node:
            await gatewayIO?.close()
        case .standalone(_, _, _, let ownsIO):
            if ownsIO {
                await gatewayIO?.close()
            }
        }
        gatewayIO = nil
        gatewayAddress = nil
        startedAt = nil

        await onEvent?(.stopped)
    }

    /// Actor-safe live snapshot for CLI status displays and Platinum GUI tables.
    public func snapshot() async -> MacIPGatewaySnapshot {
        let natStats = await natEngine?.snapshot() ?? NATStatsSnapshot()
        let activeLeases = leases.activeLeases()
        return MacIPGatewaySnapshot(
            isRunning: isRunning,
            gatewayName: configuration.gatewayName,
            interface: interfaceName,
            boundAddress: gatewayAddress,
            subnet: configuration.subnet,
            gatewayIP: configuration.gatewayIP,
            dnsServer: configuration.dnsServer,
            leases: activeLeases,
            activeTCPConnections: natStats.activeTCPConnections,
            activeUDPFlows: natStats.activeUDPFlows,
            totalPacketsRx: totalPacketsRx,
            totalPacketsTx: totalPacketsTx,
            totalBytesRx: totalBytesRx,
            totalBytesTx: totalBytesTx,
            startedAt: startedAt
        )
    }

    // MARK: - Main Receive Loop

    private func runReadLoop() async {
        guard let io = gatewayIO else { return }
        while !Task.isCancelled && isRunning {
            do {
                if let datagram = try await io.readDDP() {
                    await handleIncomingDatagram(datagram)
                } else {
                    try await Task.sleep(for: .milliseconds(5))
                }
            } catch is CancellationError {
                break
            } catch AppleTalkIOError.deviceClosed {
                break
            } catch {
                if isRunning {
                    macipLogger.debug("MacIPGateway read error: \(error)")
                    try? await Task.sleep(for: .milliseconds(10))
                }
            }
        }
    }

    /// Takes over the address that a self-addressing transport has now. TashTalk picks its node after
    /// the port opens, and a LocalTalk node learns its network number only from a router's RTMP
    /// broadcast (*Inside AppleTalk, 2nd Ed.*, Ch. 4 and 5), which may be long after the start.
    private func refreshStandaloneAddress() async {
        guard isStandaloneMode,
              let selfAddressing = gatewayIO as? any AppleTalkSelfAddressingIO,
              let live = await selfAddressing.acquiredLocalAddress(), live.network != 0,
              let known = gatewayAddress, known.network != live.network || known.node != live.node else { return }
        gatewayAddress = AppleTalkAddress(network: live.network, node: live.node, socket: known.socket)
    }

    private func handleIncomingDatagram(_ datagram: AppleTalkDatagram) async {
        await refreshStandaloneAddress()
        guard let gwAddr = gatewayAddress else { return }

        if isStandaloneMode {
            let isNBPLookupForLocalNet = datagram.destinationNode == 0x00
                && (datagram.destinationNet == gwAddr.network || datagram.destinationNet == 0)
                && datagram.protocolType == DDPConstants.protocolNBP
                && datagram.destinationSocket == NBPConstants.nisSocket
            let isForUs = datagram.destinationNode == gwAddr.node
                || datagram.destinationNode == 0xFF
                || isNBPLookupForLocalNet
            guard isForUs else { return }

            let isOwnEcho = datagram.sourceNode == gwAddr.node
                && (datagram.sourceNet == gwAddr.network || datagram.sourceNet == 0)
            if isOwnEcho { return }

            if datagram.protocolType == DDPConstants.protocolNBP {
                if datagram.destinationSocket == NBPConstants.nisSocket {
                    await handleStandaloneNBPRequest(datagram, gatewayAddress: gwAddr)
                    return
                } else if datagram.destinationSocket == gwAddr.socket {
                    await handleNBPLookupReply(datagram)
                    return
                }
            }

            guard datagram.destinationSocket == gwAddr.socket else { return }
        } else {
            // On AppleTalkNode, NIS handles socket 2; our gateway socket still receives NBP LkUp-Replies.
            if datagram.protocolType == DDPConstants.protocolNBP {
                await handleNBPLookupReply(datagram)
                return
            }
        }

        switch datagram.protocolType {
        case DDPConstants.protocolATP:
            await handleKIPATPDatagram(datagram)
        case MacIPConstants.ddpProtocolIP:
            await handleIPv4Datagram(datagram)
        default:
            break
        }
    }

    // MARK: - NBP Advertisement, Proxy ARP & Lookup Replies

    private func handleStandaloneNBPRequest(_ datagram: AppleTalkDatagram, gatewayAddress: AppleTalkAddress) async {
        var payload = datagram.payload
        guard !payload.isEmpty else { return }
        let nbpFunc = payload[payload.startIndex] >> 4

        // Also handle LkUp-Reply if it arrived on socket 2.
        if nbpFunc == NBPConstants.lookupReply {
            await handleNBPLookupReply(datagram)
            return
        }

        let isForwarded = (nbpFunc == NBPConstants.fwdReq)
        if isForwarded {
            var normalized = Data(payload)
            normalized[0] = (NBPConstants.lookup << 4) | (normalized[0] & 0x0F)
            payload = normalized
        }
        guard let (id, req) = NBPParser.parseLookupRequest(payload) else { return }

        let zoneMatches: Bool
        if (gatewayIO?.isNonExtendedLocalTalk ?? false)
            || (isForwarded && (configuration.zone.isEmpty || configuration.zone == "*")) {
            // Inside AppleTalk, 2nd Ed., Ch. 4 p. 4-7 & Ch. 7 p. 7-11: a non-extended LocalTalk
            // link has at most one zone, and a router has already picked the zone of a FwdReq.
            zoneMatches = true
        } else {
            zoneMatches = AppleTalkNameCodec.matchesNBPZone(
                pattern: req.zone,
                entityZone: configuration.zone,
                localZone: learnedLocalZone
            )
        }
        guard zoneMatches else { return }

        var tuples: [NBPTuple] = []
        let primaryName = NBPNameMatcher.fitted(configuration.gatewayName)
        let gwIPStr = configuration.gatewayIP.description
        let subnetStr = configuration.subnet.description

        // 1. IPGATEWAY advertisement (`Apple IP Gateway 1.0` `DRVR 69` `FUN_00001eb8`;
        //    `MacTCP 2.0.6` `iplp 128` `findKIP @ 0x09c8` -> `FUN_00000bc4`):
        //    Wildcard `=:IPGATEWAY@*` (and partial `≈` wildcards matching the IP) MUST return a
        //    single tuple whose NBP Object is the dotted-decimal `<gatewayIP>` string because
        //    MacTCP 2.0.6 unconditionally parses `tuple.object` as 4 decimal octets separated by
        //    '.' without length or character validation. Exact lookups for `<gatewayIP>`,
        //    `<subnet>`, or `<gatewayName>` continue to match in that priority order.
        if AppleTalkNameCodec.matchesNBPField(pattern: req.type, value: MacIPConstants.nbpGatewayType) {
            if req.object == "=" || AppleTalkNameCodec.matchesNBPField(pattern: req.object, value: gwIPStr) {
                tuples.append(NBPTuple(
                    network: gatewayAddress.network,
                    node: gatewayAddress.node,
                    socket: gatewayAddress.socket,
                    object: gwIPStr,
                    type: MacIPConstants.nbpGatewayType,
                    zone: "*"
                ))
            } else if AppleTalkNameCodec.matchesNBPField(pattern: req.object, value: subnetStr) {
                tuples.append(NBPTuple(
                    network: gatewayAddress.network,
                    node: gatewayAddress.node,
                    socket: gatewayAddress.socket,
                    object: subnetStr,
                    type: MacIPConstants.nbpGatewayType,
                    zone: "*"
                ))
            } else if AppleTalkNameCodec.matchesNBPField(pattern: req.object, value: primaryName) {
                tuples.append(NBPTuple(
                    network: gatewayAddress.network,
                    node: gatewayAddress.node,
                    socket: gatewayAddress.socket,
                    object: primaryName,
                    type: MacIPConstants.nbpGatewayType,
                    zone: "*"
                ))
            }
        }

        // 2. IPADDRESS registration + scoped Gateway NBP Proxy ARP (IETF MacIP-1 §3.2.4.3 & §3.7;
        //    `MacTCP 2.0.6` `iplp 128` `Atlk_probe @ 0x0834..0x08d2`, `getAtlkAddr @ 0x0e88`):
        //    Respond for the gateway's own IP (wildcard or exact) AND for exact off-subnet IPs
        //    (`!configuration.subnet.contains(requestedIP)`) so Classic Macs route off-subnet
        //    destinations (e.g. `1.1.1.1`) to this gateway's DDP socket 72.
        //    NEVER answer for other on-subnet host IPs (whether leased or unassigned): MacTCP 2.0.6
        //    `Atlk_probe` (`0x0834`) probes `<myIP>:IPADDRESS@*` before registering a manual/static
        //    or dynamic IP and aborts with a duplicate-IP conflict if `numGotten != 0` (`0x08c0`).
        if AppleTalkNameCodec.matchesNBPField(pattern: req.type, value: MacIPConstants.nbpAddressType) {
            if req.object == "=" || req.object.contains("≈") {
                if AppleTalkNameCodec.matchesNBPField(pattern: req.object, value: gwIPStr) {
                    tuples.append(NBPTuple(
                        network: gatewayAddress.network,
                        node: gatewayAddress.node,
                        socket: gatewayAddress.socket,
                        object: gwIPStr,
                        type: MacIPConstants.nbpAddressType,
                        zone: "*"
                    ))
                }
            } else if let requestedIP = IPv4Address(req.object) {
                if requestedIP == configuration.gatewayIP || !configuration.subnet.contains(requestedIP) {
                    tuples.append(NBPTuple(
                        network: gatewayAddress.network,
                        node: gatewayAddress.node,
                        socket: gatewayAddress.socket,
                        object: requestedIP.description,
                        type: MacIPConstants.nbpAddressType,
                        zone: "*"
                    ))
                }
            }
        }

        guard !tuples.isEmpty else { return }

        let reply = NBPBuilder.lookupReplyPacket(id: id, tuples: tuples)
        guard let requester = NBPParser.replyAddress(for: req, in: datagram) else { return }
        let isDirectLocal = (requester.network == datagram.sourceNet || requester.network == 0)
            && requester.node == datagram.sourceNode
        if let local = gatewayIO as? LocalAppleTalkService,
           isDirectLocal,
           let mac = datagram.linkSource {
            try? await local.sendDDP(
                destination: requester,
                sourceSocket: NBPConstants.nisSocket,
                protocolType: DDPConstants.protocolNBP,
                payload: reply,
                replyingTo: mac
            )
        } else {
            try? await gatewayIO?.sendDDP(
                destination: requester,
                sourceSocket: NBPConstants.nisSocket,
                protocolType: DDPConstants.protocolNBP,
                payload: reply
            )
        }
    }

    private func handleNBPLookupReply(_ datagram: AppleTalkDatagram) async {
        let tuples = NBPParser.parseLookupReply(datagram.payload)
        guard !tuples.isEmpty else { return }
        let now = Date()
        for tuple in tuples {
            guard tuple.type.caseInsensitiveCompare(MacIPConstants.nbpAddressType) == .orderedSame,
                  let ip = IPv4Address(tuple.object) else {
                continue
            }
            let atAddr = AppleTalkAddress(network: tuple.network, node: tuple.node, socket: tuple.socket)
            leases.recordNBPAddress(ip: ip, appleTalkAddress: atAddr, linkSource: datagram.linkSource, now: now)

            // Flush any queued outbound packets waiting on this IP's NBP ARP resolution.
            if let queued = pendingNBPPackets.removeValue(forKey: ip) {
                for item in queued where now.timeIntervalSince(item.queuedAt) < 5.0 {
                    await deliverIPv4ToAppleTalk(
                        ipv4Data: item.data,
                        destinationIP: ip,
                        appleTalkAddress: atAddr,
                        linkSource: datagram.linkSource
                    )
                }
            }
        }
    }

    private func sendNBPLookupForIP(_ ip: IPv4Address) async {
        guard let gwAddr = gatewayAddress, let io = gatewayIO else { return }
        let now = Date()
        if let last = lastNBPLookupSent[ip], now.timeIntervalSince(last) < 1.0 {
            return
        }
        lastNBPLookupSent[ip] = now

        let nbpID = nextNBPID
        nextNBPID &+= 1
        if nextNBPID == 0 { nextNBPID = 1 }

        let packet = NBPBuilder.lookupPacket(
            object: ip.description,
            type: MacIPConstants.nbpAddressType,
            zone: configuration.zone,
            id: nbpID,
            address: gwAddr
        )
        let broadcast = AppleTalkAddress(network: 0, node: 0xFF, socket: NBPConstants.nisSocket)
        try? await io.sendDDP(
            destination: broadcast,
            sourceSocket: gwAddr.socket,
            protocolType: DDPConstants.protocolNBP,
            payload: packet
        )
    }

    // MARK: - KIP / MacIPGP ATP Control Plane

    private func handleKIPATPDatagram(_ datagram: AppleTalkDatagram) async {
        guard let atp = KIPATPHeader.parse(datagram.payload) else { return }
        let requester = AppleTalkAddress(
            network: datagram.sourceNet,
            node: datagram.sourceNode,
            socket: datagram.sourceSocket
        )

        // Handle ATP TRel (releases cached XO response).
        if atp.isRelease {
            xoCache.removeValue(forKey: XOKey(requester: requester, transactionID: atp.transactionID))
            return
        }

        guard atp.isRequest else { return }

        // Ch. 9 p. 9-25: a kept reply expires when its release timer runs out.
        let now = Date()
        if !xoCache.isEmpty {
            xoCache = xoCache.filter { now.timeIntervalSince($0.value.lastActivityAt) < $0.value.releaseTimeout }
        }

        // If XO duplicate TReq, re-send cached reply without re-executing!
        let xoKey = XOKey(requester: requester, transactionID: atp.transactionID)
        if atp.isXO, var cached = xoCache[xoKey] {
            // Ch. 9 pp. 9-24 to 9-25: each retransmission restarts the release timer.
            cached.lastActivityAt = now
            xoCache[xoKey] = cached
            await sendGatewayReply(
                cached.payload,
                protocolType: DDPConstants.protocolATP,
                to: requester,
                replyingTo: datagram.linkSource
            )
            return
        }

        guard let request = KIPControlMessage.parse(atp.data) else { return }
        if request.knownOpcode == .ipName {
            // A resolver may take many seconds to give up, and the receive loop carries all IP
            // traffic. Repeats of a request being answered, and ones past the limit, are dropped:
            // the client asks again.
            guard nameLookups.count < Self.maxNameLookups, nameLookups.insert(xoKey).inserted else { return }
            let generation = lifecycleGeneration
            Task { [weak self] in
                await self?.answerNameRequest(request, atp: atp, key: xoKey, linkSource: datagram.linkSource, generation: generation)
            }
            return
        }
        let responseMessage = await processKIPRequest(request, from: requester, linkSource: datagram.linkSource)
        await sendKIPReply(responseMessage, to: atp, key: xoKey, linkSource: datagram.linkSource)
    }

    private func answerNameRequest(
        _ request: KIPControlMessage,
        atp: KIPATPHeader,
        key: XOKey,
        linkSource: [UInt8]?,
        generation: UInt64
    ) async {
        let response = await processKIPRequest(request, from: key.requester, linkSource: linkSource)
        nameLookups.remove(key)
        guard isRunning, lifecycleGeneration == generation else { return }
        await sendKIPReply(response, to: atp, key: key, linkSource: linkSource)
    }

    private func sendKIPReply(
        _ responseMessage: KIPControlMessage,
        to atp: KIPATPHeader,
        key: XOKey,
        linkSource: [UInt8]?
    ) async {
        let atpReply = KIPATPHeader.buildResponse(
            transactionID: atp.transactionID,
            sequenceNumber: 0,
            eom: true,
            userBytes: (0x00, 0x01, 0x00, 0x00),
            data: responseMessage.encode()
        )

        if atp.isXO {
            if xoCache.count >= Self.maxCachedReplies,
               let oldest = xoCache.min(by: { $0.value.lastActivityAt < $1.value.lastActivityAt }) {
                xoCache.removeValue(forKey: oldest.key)
            }
            xoCache[key] = CachedXOReply(
                payload: atpReply,
                lastActivityAt: Date(),
                releaseTimeout: atp.releaseTimeoutSeconds
            )
        }

        await sendGatewayReply(
            atpReply,
            protocolType: DDPConstants.protocolATP,
            to: key.requester,
            replyingTo: linkSource
        )
    }

    private func baseReply(opcode: KIPOpcode, ipAddress: IPv4Address = .zero, text: String = "") -> KIPControlMessage {
        KIPControlMessage(
            opcode: opcode.rawValue,
            ipAddress: ipAddress,
            nameServer: configuration.dnsServer,
            broadcast: configuration.subnet.broadcast,
            gatewayIP: configuration.gatewayIP,
            subnetMask: configuration.subnet.mask,
            secondaryNameServer: configuration.secondaryDNSServer ?? .zero,
            leaseDurationSeconds: UInt32(min(configuration.leaseDuration, Double(UInt32.max))),
            reserved: 0,
            text: text
        )
    }

    /// Dispatch a parsed KIP / MacIPGP ATP control request per `MacTCP 2.0.6` (`iplp 128`
    /// `Atlk_configure @ 0x07da`, `kipGetIPAddr @ 0x0712`, `kipGetDNSAddr @ 0x0776`),
    /// `Apple IP Gateway 1.0` (`DRVR 69 @ 0x3a98`, `FUN_00001706`, `FUN_00001982`), and
    /// IETF `draft-ietf-appleip-MacIP-02` / Netatalk `macipgw`.
    private func processKIPRequest(
        _ request: KIPControlMessage,
        from client: AppleTalkAddress,
        linkSource: [UInt8]?
    ) async -> KIPControlMessage {
        guard let op = request.knownOpcode else {
            return baseReply(opcode: .ipError, text: "Unknown Operation.")
        }

        switch op {
        case .ipAssign:
            // Opcode 1 (`IPGP_ASSIGN`): allocate or renew dynamic IPv4 lease (`MacTCP 2.0.6`
            // `kipGetIPAddr @ 0x0712`, `Apple IP Gateway 1.0` `FUN_00001820` -> `FUN_00001706`).
            guard let lease = leases.assignDynamic(for: client, linkSource: linkSource) else {
                return baseReply(opcode: .ipError, text: "No Address Available.")
            }
            macipLogger.info("MacIP IPASSIGN -> \(lease.ipAddress) for \(lease.appleTalkAddressString)")
            await onEvent?(.leaseAssigned(lease))
            return baseReply(opcode: .ipAssign, ipAddress: lease.ipAddress)

        case .ipName:
            // Opcode 2 (`IPGP_NAME`): resolve hostname to IPv4 via configured resolver.
            let hostname = request.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !hostname.isEmpty else {
                return baseReply(opcode: .ipError, text: "Empty Hostname.")
            }
            let resolved = await hostnameResolver(hostname)
            await onEvent?(.hostnameResolved(hostname: hostname, ip: resolved, client: client))
            guard let ip = resolved else {
                return baseReply(opcode: .ipError, text: "Host Not Found.")
            }
            return baseReply(opcode: .ipName, ipAddress: ip, text: hostname)

        case .ipServer:
            // Opcode 3 (`IPGP_SERVER`): return DNS and gateway info without modifying any leases.
            // `MacTCP 2.0.6` (`iplp 128` `Atlk_configure @ 0x07da` -> `kipGetDNSAddr @ 0x0776`)
            // sends opcode 3 immediately after `IPGP_ASSIGN`, validates `reply[0..3] == 3`, and
            // reads primary DNS from `reply[8..11]` (matching `Apple IP Gateway 1.0` `DRVR 69
            // @ 0x3a98` -> `FUN_00001982`).
            return baseReply(opcode: .ipServer, ipAddress: configuration.gatewayIP)

        case .ipStatic:
            // Opcode 4 (`IPGP_STATIC`): confirm a statically configured client IPv4 address.
            guard !request.ipAddress.isZero else {
                return baseReply(opcode: .ipError, text: "Invalid Static Address.")
            }
            switch leases.registerStatic(ip: request.ipAddress, for: client, linkSource: linkSource) {
            case .success(let lease):
                macipLogger.info("MacIP IPSTATIC \(lease.ipAddress) confirmed for \(lease.appleTalkAddressString)")
                await onEvent?(.leaseStaticConfirmed(lease))
                return baseReply(opcode: .ipStatic, ipAddress: lease.ipAddress)
            case .failure(let err):
                return baseReply(opcode: .ipError, text: err.message)
            }

        case .ipRelease:
            // Opcode 5 (`IPGP_RELEASE`): explicitly release the client's active lease
            // (`draft-ietf-appleip-MacIP-02` & Netatalk `macipgw`).
            let requestedIP: IPv4Address? = request.ipAddress.isZero ? nil : request.ipAddress
            if let released = leases.release(ip: requestedIP, for: client) {
                macipLogger.info("MacIP IPRELEASE \(released.ipAddress) from \(client.network).\(client.node).\(client.socket)")
                await onEvent?(.leaseReleased(ip: released.ipAddress, client: client))
                return baseReply(opcode: .ipRelease, ipAddress: released.ipAddress)
            }
            return baseReply(opcode: .ipError, text: "Lease Not Found.")

        case .ipBroadcast:
            // Opcode 6 (`IPGP_BROADCAST`): return subnet broadcast IPv4 address.
            return baseReply(opcode: .ipBroadcast, ipAddress: configuration.subnet.broadcast)

        case .ipError:
            return baseReply(opcode: .ipError, text: "Invalid Request.")
        }
    }

    // MARK: - DDP Type 22 Data Plane

    private func handleIPv4Datagram(_ datagram: AppleTalkDatagram) async {
        let rawPayload = datagram.payload
        guard rawPayload.count <= MacIPMTU.maxDDPPayload else { return }

        guard let parsed = IPv4Packet.parse(rawPayload, validateChecksum: true) else {
            return
        }

        let sourceAT = AppleTalkAddress(
            network: datagram.sourceNet,
            node: datagram.sourceNode,
            socket: datagram.sourceSocket
        )

        totalPacketsRx &+= 1
        totalBytesRx &+= UInt64(rawPayload.count)
        leases.gleanPacket(
            sourceIP: parsed.source,
            from: sourceAT,
            linkSource: datagram.linkSource,
            byteCount: rawPayload.count
        )

        guard let completePacket = reassembler.process(parsed) else {
            return
        }

        // Clamp TCP MSS <= 536 on inbound SYN packets.
        let packet = clampTCPMSSIfNeeded(completePacket, maxMSS: MacIPMTU.clampedTCPMSS)

        // If destination is another active Classic Mac on our MacIP subnet, forward Mac-to-Mac directly!
        if packet.destination != configuration.gatewayIP,
           configuration.subnet.isUsableHost(packet.destination),
           let peer = leases.resolve(ip: packet.destination) {
            // A packet put together from fragments has to be split again to fit DDP.
            for fragment in packet.fragment(mtu: MacIPMTU.maxDDPPayload) {
                await deliverIPv4ToAppleTalk(
                    ipv4Data: fragment,
                    destinationIP: packet.destination,
                    appleTalkAddress: peer.address,
                    linkSource: peer.linkSource
                )
            }
            return
        }

        await natEngine?.handleInboundPacket(packet)
    }

    /// Outbound path from `UserspaceNATEngine` back to a Classic Mac over DDP type 22.
    private func sendOutboundIPv4ToMac(_ ipv4Data: Data) async {
        guard isRunning else { return }
        guard let parsed = IPv4Packet.parse(ipv4Data, validateChecksum: false) else { return }

        // Clamp TCP MSS <= 536 on outbound SYN-ACK packets as well.
        let clamped = clampTCPMSSIfNeeded(parsed, maxMSS: MacIPMTU.clampedTCPMSS)
        let fragments = clamped.fragment(mtu: configuration.mtu)
        guard !fragments.isEmpty else { return }

        let dstIP = clamped.destination
        if let target = leases.resolve(ip: dstIP) {
            for frag in fragments {
                await deliverIPv4ToAppleTalk(
                    ipv4Data: frag,
                    destinationIP: dstIP,
                    appleTalkAddress: target.address,
                    linkSource: target.linkSource
                )
            }
            return
        }

        // Fallback: resolve Classic Mac via NBP `<ip>:IPADDRESS@<zone>` and queue briefly.
        if configuration.subnet.isUsableHost(dstIP) {
            let now = Date()
            var queue = pendingNBPPackets[dstIP] ?? []
            if queue.count < 8 {
                for frag in fragments where queue.count < 8 {
                    queue.append((frag, now))
                }
                pendingNBPPackets[dstIP] = queue
            }
            await sendNBPLookupForIP(dstIP)
        }
    }

    private func deliverIPv4ToAppleTalk(
        ipv4Data: Data,
        destinationIP: IPv4Address,
        appleTalkAddress: AppleTalkAddress,
        linkSource: [UInt8]?
    ) async {
        guard ipv4Data.count <= MacIPMTU.maxDDPPayload else { return }
        await sendGatewayReply(
            ipv4Data,
            protocolType: MacIPConstants.ddpProtocolIP,
            to: appleTalkAddress,
            replyingTo: linkSource
        )
        totalPacketsTx &+= 1
        totalBytesTx &+= UInt64(ipv4Data.count)
        leases.recordOutbound(to: destinationIP, byteCount: ipv4Data.count)
    }

    private func sendGatewayReply(
        _ payload: Data,
        protocolType: UInt8,
        to destination: AppleTalkAddress,
        replyingTo linkSource: [UInt8]?
    ) async {
        guard let io = gatewayIO, let gwAddr = gatewayAddress else { return }
        if let local = io as? LocalAppleTalkService, let mac = linkSource {
            try? await local.sendDDP(
                destination: destination,
                sourceSocket: gwAddr.socket,
                protocolType: protocolType,
                payload: payload,
                replyingTo: mac
            )
        } else if let direct = io as? any AppleTalkDirectReplying, linkSource != nil {
            try? await direct.sendDDPReplies(
                destination: destination,
                protocolType: protocolType,
                payloads: [payload],
                replyingTo: linkSource
            )
        } else {
            try? await io.sendDDP(
                destination: destination,
                sourceSocket: gwAddr.socket,
                protocolType: protocolType,
                payload: payload
            )
        }
    }
}

#endif
