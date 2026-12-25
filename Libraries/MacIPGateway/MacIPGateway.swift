// MacIPGateway.swift
// MacIPGateway
//
// Full MacIP / KIP Gateway actor implementing:
// - NBP advertisement (`<name>:IPGATEWAY@*`, `<gatewayIP>:IPGATEWAY@*`,
//   `<subnet>:IPGATEWAY@*`, `<gatewayIP>:IPADDRESS@*`) and NBP Proxy ARP
// - KIP / MacIPGP ATP control plane (IPASSIGN, IPNAME, IPRELEASE, IPSTATIC,
//   IPSERVER, IPBROADCAST) with ALO + XO transaction handling
// - DDP protocol type 22 (0x16) IPv4 data plane with checksum verification,
//   fragmentation/reassembly, TCP MSS clamping (<= 536), NBP ARP fallback,
//   Mac-to-Mac subnet forwarding, and zero-root userspace NAT.

import Foundation
import AppleTalkCore
import Logging

private let macipLogger = Logger(label: "com.codebutler.aftertalk.macip")

// MARK: - Configuration, Events, and Live Snapshot

public struct MacIPGatewayConfiguration: Sendable, Equatable {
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

    public init(
        gatewayName: String = "AfterTalk MacIP",
        zone: String = "*",
        subnet: IPv4Subnet = .defaultMacIP,
        gatewayIP: IPv4Address? = nil,
        poolRange: ClosedRange<IPv4Address>? = nil,
        dnsServer: IPv4Address = SystemDNSResolver.defaultDNSServer(),
        secondaryDNSServer: IPv4Address? = nil,
        socket: UInt8 = MacIPConstants.defaultSocket,
        mtu: Int = MacIPMTU.defaultMTU,
        leaseDuration: TimeInterval = 3600,
        enableICMPProxy: Bool = true
    ) {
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
        case standalone(io: AppleTalkDatagramIO, interface: String, preferredAddress: AppleTalkAddress?, ownsIO: Bool)
    }

    private struct XOKey: Hashable {
        let requester: AppleTalkAddress
        let transactionID: UInt16
    }

    private struct CachedXOReply {
        let payload: Data
        let createdAt: Date
    }

    public let configuration: MacIPGatewayConfiguration
    private let mode: Mode
    private let hostnameResolver: @Sendable (String) async -> IPv4Address?
    private let onEvent: (@Sendable (MacIPGatewayEvent) async -> Void)?

    private var leases: MacIPLeaseManager
    private var reassembler = IPv4Reassembler()
    private var natEngine: UserspaceNATEngine?

    private var gatewayIO: AppleTalkDatagramIO?
    private var gatewayAddress: AppleTalkAddress?
    private var interfaceName: String = ""
    private var learnedLocalZone: String?
    private var isStandaloneMode = false
    private var isRunning = false
    private var startedAt: Date?

    private var readerTask: Task<Void, Never>?
    private var xoCache: [XOKey: CachedXOReply] = [:]
    private var pendingNBPPackets: [IPv4Address: [(data: Data, queuedAt: Date)]] = [:]
    private var lastNBPLookupSent: [IPv4Address: Date] = [:]
    private var nextNBPID: UInt8 = 1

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
        io: AppleTalkDatagramIO,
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

    /// Start the MacIP gateway, bind DDP socket (default 72), register NBP `IPGATEWAY`,
    /// start the userspace NAT engine, and begin processing KIP ATP & DDP type 22 packets.
    @discardableResult
    public func start() async throws -> AppleTalkAddress {
        guard !isRunning else {
            return gatewayAddress ?? AppleTalkAddress(network: 0, node: 0, socket: configuration.socket)
        }

        switch mode {
        case .node(let node):
            isStandaloneMode = false
            let socket = try await node.openSocket(configuration.socket)
            let primaryName = NBPNameMatcher.fitted(configuration.gatewayName)
            try socket.registerNBPName(
                object: primaryName,
                type: MacIPConstants.nbpGatewayType,
                zone: configuration.zone
            )
            let gwIPStr = configuration.gatewayIP.description
            if gwIPStr != primaryName {
                try? socket.registerNBPName(
                    object: gwIPStr,
                    type: MacIPConstants.nbpGatewayType,
                    zone: configuration.zone
                )
            }
            let subnetStr = configuration.subnet.description
            if subnetStr != primaryName && subnetStr != gwIPStr {
                try? socket.registerNBPName(
                    object: subnetStr,
                    type: MacIPConstants.nbpGatewayType,
                    zone: configuration.zone
                )
            }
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
            let acquired: AppleTalkAddress
            if let preferred = preferredAddress {
                try await io.setLocalAddress(network: preferred.network, node: preferred.node)
                acquired = preferred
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
            emitIPv4: { [weak self] ipv4Data in
                await self?.sendOutboundIPv4ToMac(ipv4Data)
            }
        )
        await nat.start()
        self.natEngine = nat

        isRunning = true
        startedAt = Date()

        readerTask = Task { [weak self] in
            guard let self else { return }
            await self.runReadLoop()
        }

        let bound = gatewayAddress!
        macipLogger.info(
            "MacIPGateway '\(configuration.gatewayName):\(MacIPConstants.nbpGatewayType)@\(configuration.zone)' listening on \(bound.network).\(bound.node).\(bound.socket) (subnet \(configuration.subnet), gw \(configuration.gatewayIP), dns \(configuration.dnsServer))"
        )
        await onEvent?(.started(address: bound, interface: interfaceName))
        return bound
    }

    /// Stop the gateway, shut down all NAT sockets, and release the AppleTalk socket.
    public func stop() async {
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

    private func handleIncomingDatagram(_ datagram: AppleTalkDatagram) async {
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
        if isForwarded && (configuration.zone.isEmpty || configuration.zone == "*") {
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

        // 1. IPGATEWAY advertisement:
        // For wildcard `=:IPGATEWAY@*`, return a single tuple (MacIP-1 §3.2.2.1);
        // for exact lookups, match gateway name, gateway IP, or subnet CIDR.
        if AppleTalkNameCodec.matchesNBPField(pattern: req.type, value: MacIPConstants.nbpGatewayType) {
            if req.object == "=" {
                tuples.append(NBPTuple(
                    network: gatewayAddress.network,
                    node: gatewayAddress.node,
                    socket: gatewayAddress.socket,
                    object: primaryName,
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
            } else if AppleTalkNameCodec.matchesNBPField(pattern: req.object, value: gwIPStr) {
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
            }
        }

        // 2. IPADDRESS registration + Gateway NBP Proxy ARP (IETF MacIP-1 §3.2.4.3 & §3.7):
        // Respond for gateway's own IP (including wildcard) AND for any exact non-client IP
        // (so Classic Macs resolve off-subnet destinations like 1.1.1.1 to our gateway socket).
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
                if requestedIP == configuration.gatewayIP || !leases.isActiveClientIP(requestedIP) {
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
        let requester: AppleTalkAddress
        if req.node != 0 || req.socket != 0 {
            requester = AppleTalkAddress(network: req.network, node: req.node, socket: req.socket)
        } else {
            requester = AppleTalkAddress(network: datagram.sourceNet, node: datagram.sourceNode, socket: datagram.sourceSocket)
        }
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

        // Expire stale XO entries (> 30s).
        let now = Date()
        if !xoCache.isEmpty {
            xoCache = xoCache.filter { now.timeIntervalSince($0.value.createdAt) < 30.0 }
        }

        // If XO duplicate TReq, re-send cached reply without re-executing!
        let xoKey = XOKey(requester: requester, transactionID: atp.transactionID)
        if atp.isXO, let cached = xoCache[xoKey] {
            await sendGatewayReply(
                cached.payload,
                protocolType: DDPConstants.protocolATP,
                to: requester,
                replyingTo: datagram.linkSource
            )
            return
        }

        guard let request = KIPControlMessage.parse(atp.data) else { return }
        let responseMessage = await processKIPRequest(request, from: requester, linkSource: datagram.linkSource)

        let atpReply = KIPATPHeader.buildResponse(
            transactionID: atp.transactionID,
            sequenceNumber: 0,
            eom: true,
            userBytes: (0x00, 0x01, 0x00, 0x00),
            data: responseMessage.encode()
        )

        if atp.isXO {
            xoCache[xoKey] = CachedXOReply(payload: atpReply, createdAt: now)
        }

        await sendGatewayReply(
            atpReply,
            protocolType: DDPConstants.protocolATP,
            to: requester,
            replyingTo: datagram.linkSource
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
            guard let lease = leases.assignDynamic(for: client, linkSource: linkSource) else {
                return baseReply(opcode: .ipError, text: "No Address Available.")
            }
            macipLogger.info("MacIP IPASSIGN -> \(lease.ipAddress) for \(lease.appleTalkAddressString)")
            await onEvent?(.leaseAssigned(lease))
            return baseReply(opcode: .ipAssign, ipAddress: lease.ipAddress)

        case .ipName:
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

        case .ipRelease:
            // Classic MacIP-1 clients sometimes send op 3 (MACIP_SERVER) with zero IP before IPASSIGN;
            // if the client has an active lease or specified an IP, release it; otherwise return server info cleanly.
            if !request.ipAddress.isZero || leases.hasActiveLease(for: client) {
                let requestedIP: IPv4Address? = request.ipAddress.isZero ? nil : request.ipAddress
                if let released = leases.release(ip: requestedIP, for: client) {
                    macipLogger.info("MacIP IPRELEASE \(released.ipAddress) from \(client.network).\(client.node).\(client.socket)")
                    await onEvent?(.leaseReleased(ip: released.ipAddress, client: client))
                    return baseReply(opcode: .ipRelease, ipAddress: released.ipAddress)
                }
                return baseReply(opcode: .ipError, text: "Lease Not Found.")
            }
            // Compatibility with MacIP-1 SERVER (op 3) during MacTCP / Open Transport boot.
            return baseReply(opcode: .ipRelease, ipAddress: .zero)

        case .ipStatic:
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

        case .ipServer:
            return baseReply(opcode: .ipServer, ipAddress: configuration.gatewayIP)

        case .ipBroadcast:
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
            await deliverIPv4ToAppleTalk(
                ipv4Data: packet.serialize(),
                destinationIP: packet.destination,
                appleTalkAddress: peer.address,
                linkSource: peer.linkSource
            )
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
