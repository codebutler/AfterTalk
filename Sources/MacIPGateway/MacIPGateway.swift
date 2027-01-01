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
    case invalidDirectRange(String)
    case invalidMode(String)

    public var errorDescription: String? {
        switch self {
        case .invalidSubnet(let raw):
            return "Invalid MacIP subnet CIDR '\(raw)'. Expected e.g. '192.168.199.0/24'."
        case .invalidIPv4Address(let field, let value):
            return "Invalid IPv4 address '\(value)' for MacIP \(field)."
        case .invalidDirectRange(let range):
            return "'\(range)' is not a range of addresses. Give the first and the last one, such as 192.168.1.200-192.168.1.220."
        case .invalidMode(let mode):
            return "Invalid MacIP mode '\(mode)'. Expected 'shared' or 'direct'."
        case .invalidPoolRange(let start, let end):
            return "Invalid MacIP pool range '\(start)...\(end)'. Start must be <= end and within the configured subnet."
        }
    }
}

/// How Macs are connected directly to the local network, with addresses of that network, instead of sharing
/// this computer's address.
public struct MacIPDirectSettings: Sendable, Equatable {
    /// Addresses for the Macs that nothing else in the network gives out. `nil`: ask the network's DHCP server
    /// for one for each Mac.
    public var range: ClosedRange<IPv4Address>?
    /// The Ethernet or Wi-Fi interface. `nil`: the one that this computer's own traffic uses.
    public var interface: String?
    /// Tell Macs the DNS server of the network rather than that of the configuration.
    public var usesNetworkDNS: Bool

    public init(range: ClosedRange<IPv4Address>? = nil, interface: String? = nil, usesNetworkDNS: Bool = true) {
        self.range = range
        self.interface = interface
        self.usesNetworkDNS = usesNetworkDNS
    }

    /// The first and last address of a range as people write it: `192.168.1.200-192.168.1.220`, or
    /// `192.168.1.200-220`. `nil` if `text` is empty, which means that the DHCP server is asked.
    public static func bounds(ofRange text: String) throws -> (start: String, end: String)? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let parts = text.split(whereSeparator: { "-\u{2013}".contains($0) })
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2, let start = IPv4Address(parts[0]) else {
            throw MacIPGatewayConfigError.invalidDirectRange(text)
        }
        let end = IPv4Address(parts[1]) ?? UInt8(parts[1]).map {
            IPv4Address(rawValue: start.rawValue & 0xFFFF_FF00 | UInt32($0))
        }
        guard let end, start <= end else { throw MacIPGatewayConfigError.invalidDirectRange(text) }
        return (start.description, end.description)
    }
}

/// Name, addresses and limits of the MacIP gateway.
public struct MacIPGatewayConfiguration: Sendable, Equatable {
    /// Canonical single-source-of-truth defaults shared across `AfterTalkCLI`, `AfterTalkGUI`, and `AfterTalkMCP`.
    public enum Defaults {
        public static var gatewayName: String { ComputerName.system }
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
    /// Nobody chose a DNS server, so it is this computer's. That one changes with the network, while the Macs keep
    /// what they were told at their start. So they are given the gateway's address, which passes on their questions.
    public let usesSystemDNS: Bool
    public var secondaryDNSServer: IPv4Address?
    public var socket: UInt8
    public var mtu: Int
    public var leaseDuration: TimeInterval
    public var enableICMPProxy: Bool
    /// Services on this host that Macs may reach at the gateway address.
    public var hostServices: NATHostServices
    /// `nil`: the Macs share this computer's connection (NAT). Otherwise ``MacIPGateways`` replaces the subnet and
    /// the gateway's address by those of the local network.
    public var direct: MacIPDirectSettings?

    public init(
        gatewayName: String = Defaults.gatewayName,
        zone: String = Defaults.zone,
        subnet: IPv4Subnet = .defaultMacIP,
        gatewayIP: IPv4Address? = nil,
        poolRange: ClosedRange<IPv4Address>? = nil,
        dnsServer: IPv4Address? = nil,
        secondaryDNSServer: IPv4Address? = nil,
        socket: UInt8 = Defaults.socket,
        mtu: Int = Defaults.mtu,
        leaseDuration: TimeInterval = Defaults.leaseDuration,
        enableICMPProxy: Bool = Defaults.enableICMPProxy,
        hostServices: NATHostServices = .standard,
        direct: MacIPDirectSettings? = nil
    ) {
        self.direct = direct
        self.hostServices = hostServices
        self.gatewayName = gatewayName
        self.zone = zone
        self.subnet = subnet
        self.gatewayIP = gatewayIP ?? subnet.defaultGateway
        self.poolRange = poolRange ?? subnet.defaultDynamicPool
        self.dnsServer = dnsServer ?? SystemDNSResolver.defaultDNSServer()
        self.usesSystemDNS = dnsServer == nil
        self.secondaryDNSServer = secondaryDNSServer
        self.socket = socket
        self.mtu = max(128, min(mtu, MacIPMTU.maxDDPPayload))
        self.leaseDuration = max(30, leaseDuration)
        self.enableICMPProxy = enableICMPProxy
    }

    /// Build a validated ``MacIPGatewayConfiguration`` from string/scalar frontend options.
    /// For `additionalHostPorts` and `serviceTCPPorts` see ``NATHostServices/standard(adding:serviceTCPPorts:)``.
    ///
    /// - Parameter direct: Connect Macs directly to the local network. The pool is then the range of
    ///   ``MacIPDirectSettings``, and the subnet and the gateway's address are not used.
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
        additionalHostPorts: [UInt16] = [],
        serviceTCPPorts: [UInt16] = [],
        direct: Bool = false,
        lanInterface: String? = nil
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
                  direct || parsedSubnet.contains(startIP),
                  direct || parsedSubnet.contains(endIP) else {
                if direct { throw MacIPGatewayConfigError.invalidDirectRange("\(trimmedStart)-\(trimmedEnd)") }
                throw MacIPGatewayConfigError.invalidPoolRange(start: trimmedStart, end: trimmedEnd)
            }
            parsedPool = startIP...endIP
        } else {
            parsedPool = nil
        }

        let interface = (lanInterface ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        let parsedDNS: IPv4Address?
        if let rawDNS = dnsServer?.trimmingCharacters(in: .whitespacesAndNewlines), !rawDNS.isEmpty {
            guard let ip = IPv4Address(rawDNS) else {
                throw MacIPGatewayConfigError.invalidIPv4Address(field: "dns_server", value: rawDNS)
            }
            parsedDNS = ip
        } else {
            parsedDNS = nil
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
            poolRange: direct ? nil : parsedPool,
            dnsServer: parsedDNS,
            secondaryDNSServer: parsedSecondaryDNS,
            socket: socket,
            mtu: mtu,
            leaseDuration: leaseDuration,
            enableICMPProxy: enableICMPProxy,
            hostServices: .standard(adding: additionalHostPorts, serviceTCPPorts: serviceTCPPorts),
            direct: direct
                ? MacIPDirectSettings(
                    range: parsedPool, interface: interface.isEmpty ? nil : interface,
                    usesNetworkDNS: (dnsServer ?? "").allSatisfy(\.isWhitespace)
                )
                : nil
        )
    }
}

/// Something the gateway did, for logs and activity windows.
public enum MacIPGatewayEvent: Sendable, Equatable {
    case started(address: AppleTalkAddress, interface: String)
    case leaseAssigned(MacIPLease)
    case leaseStaticConfirmed(MacIPLease)
    case leaseReleased(ip: IPv4Address, client: AppleTalkAddress)
    case hostnameResolved(hostname: String, ip: IPv4Address?, client: AppleTalkAddress)
    case stopped
}

/// State of the gateway and its leases at one moment.
public struct MacIPGatewaySnapshot: Sendable, Equatable {
    public let isRunning: Bool
    public let gatewayName: String
    /// The networks that the gateway runs on, with its address on each.
    public let networks: [AppleTalkServedNetwork]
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
    /// The interface through which Macs are connected directly to the local network. `nil` when they share this
    /// computer's connection.
    public let directInterface: String?
    /// Why Macs have no connection to the local network right now.
    public let problem: String?

    /// Inactive placeholder snapshot representing a stopped MacIP/KIP gateway
    /// (DDP protocol type 22 / NBP `IPGATEWAY`, IETF MacIP-1) with no bound address or active leases.
    public static let stopped = MacIPGatewaySnapshot(
        isRunning: false,
        gatewayName: "",
        networks: [],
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
        networks: [AppleTalkServedNetwork],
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
        startedAt: Date?,
        directInterface: String? = nil,
        problem: String? = nil
    ) {
        self.directInterface = directInterface
        self.problem = problem
        self.isRunning = isRunning
        self.gatewayName = gatewayName
        self.networks = networks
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

// MARK: - Uplink

/// Carries the IP packets of the gateway's Macs to other networks, and sends the answers back through
/// the function that ``MacIPUplinkFactory`` gets. The gateway itself does everything on the AppleTalk
/// side, and passes packets from one Mac to another without the uplink.
public protocol MacIPUplink: Sendable {
    func start() async
    func stop() async
    /// Take a whole packet (never a fragment) that a Mac sent.
    func handleInboundPacket(_ packet: IPv4Packet) async
    func snapshot() async -> NATStatsSnapshot
    /// Where the Macs' addresses come from. `nil`: the gateway gives them out itself.
    var addresses: (any MacIPAddressSource)? { get }
}

extension MacIPUplink {
    public var addresses: (any MacIPAddressSource)? { nil }
}

/// Gives Macs addresses of a network that the gateway does not rule: other computers have some of them too.
public protocol MacIPAddressSource: Sendable {
    /// The gateway is there. `isInUse` tells whether one of its Macs has an address.
    func begin(isInUse: @escaping MacIPAddressCheck) async
    /// The DNS server that came with the addresses.
    var dnsServer: IPv4Address? { get async }
    /// An address for a Mac that asks for one. May take several seconds.
    func assign(to client: AppleTalkAddress) async -> IPv4Address?
    /// Holds an address that a Mac says it has, unless somebody else has it. May take several seconds.
    func claim(_ address: IPv4Address, for client: AppleTalkAddress) async -> Bool
    /// The Mac with `address` has another AppleTalk address now.
    func move(_ address: IPv4Address, to client: AppleTalkAddress) async
    func release(_ address: IPv4Address, from client: AppleTalkAddress) async
    /// Whether `address` is held for a Mac of this gateway.
    func isHeld(_ address: IPv4Address) -> Bool
    func isHeld(_ address: IPv4Address, by client: AppleTalkAddress) -> Bool
    /// Whether the gateway speaks for `address`, which is in the same network, when `client` looks for it.
    func answersLookup(for address: IPv4Address, from client: AppleTalkAddress) -> Bool
    /// Called every half minute, to renew addresses and to give back those that are no longer used.
    func maintain() async
}

/// Whether a Mac has `address`. With `mustAnswer`, only its answer to a lookup counts, not that it sent something
/// lately.
public typealias MacIPAddressCheck = @Sendable (_ address: IPv4Address, _ mustAnswer: Bool) async -> Bool

/// Makes the uplink of a gateway that starts. `send` takes an IPv4 packet for a Mac.
public typealias MacIPUplinkFactory =
    @Sendable (_ send: @escaping @Sendable (_ packet: Data) async -> Void) -> any MacIPUplink

// MARK: - MacIP Gateway Actor

/// MacIP / KIP gateway. It listens on one socket, of a node that it shares or of a transport of its own
/// (`AppleTalkServerLink`), which also asks it for the names that answer a lookup.
public actor MacIPGateway {
    public let configuration: MacIPGatewayConfiguration
    private let link: AppleTalkServerLink
    private let interfaceName: String
    private let hostnameResolver: @Sendable (String) async -> IPv4Address?
    private let onEvent: (@Sendable (MacIPGatewayEvent) async -> Void)?

    private var leases: MacIPLeaseManager
    private var reassembler = IPv4Reassembler()
    private let firewall = PacketFirewall()
    private var firewallLog = PacketFirewallLog.shared
    private let makeUplink: MacIPUplinkFactory
    private var uplink: (any MacIPUplink)?
    /// The uplink's own addresses. See ``MacIPUplink/addresses``.
    private var addresses: (any MacIPAddressSource)?
    private var dnsServer: IPv4Address
    private var maintenanceTask: Task<Void, Never>?
    /// Who answered for an address that no Mac here is known to have, and when.
    /// Addresses whose holders have answered a lookup, for ``checkMove(of:to:linkSource:in:)``.
    private var holderAnswers: Set<IPv4Address> = []
    private var lookupAnswers: [IPv4Address: (client: AppleTalkAddress, at: Date)] = [:]
    /// Ceiling on ``lookupAnswers`` so a burst of NBP replies carrying many distinct addresses
    /// within the 5-second retention window cannot grow it without bound. Far above any real cable.
    private static let maxLookupAnswers = 4096
    /// Addresses with an NBP lookup in flight from ``isUsedByMac``. Their replies must always be
    /// recorded even when ``lookupAnswers`` is at its ceiling, or a live holder's answer could be
    /// crowded out by unrelated replies and its address wrongly reclaimed. Bounded by concurrent probes.
    private var probingIPs: Set<IPv4Address> = []
    private var claims: Set<IPv4Address> = []

    private var socket: (any AppleTalkServerSocket)?
    /// Tells Macs here from those behind a tunnel or with a peer, which are not served.
    private var members: CableMembers?
    private var isRunning = false
    private var startedAt: Date?

    private var readerTask: Task<Void, Never>?
    private var responder = ATPResponder()
    var keptReplyCount: Int { responder.keptReplyCount }
    private var pendingNBPPackets: [IPv4Address: [(data: Data, queuedAt: Date)]] = [:]
    private var lastNBPLookupSent: [IPv4Address: Date] = [:]
    private var nextNBPID: UInt8 = 1
    /// Requests that wait for something: a hostname to be resolved (`IPGP_NAME`), or an answer to
    /// whether an address is in use (`IPGP_ASSIGN`).
    private var slowRequests: Set<ATPRequest.ID> = []
    private static let maxSlowRequests = 16
    /// Addresses tried for one `IPGP_ASSIGN` request, each about a second. A Mac asks again later.
    private static let maxAddressChecks = 4

    private var totalPacketsRx: UInt64 = 0
    private var totalPacketsTx: UInt64 = 0
    private var totalBytesRx: UInt64 = 0
    private var totalBytesTx: UInt64 = 0

    private init(
        link: AppleTalkServerLink,
        interfaceName: String,
        configuration: MacIPGatewayConfiguration,
        hostnameResolver: (@Sendable (String) async -> IPv4Address?)?,
        onEvent: (@Sendable (MacIPGatewayEvent) async -> Void)?,
        uplink: @escaping MacIPUplinkFactory
    ) {
        self.link = link
        self.interfaceName = interfaceName
        self.configuration = configuration
        self.hostnameResolver = hostnameResolver ?? HostnameResolver.resolveIPv4
        self.onEvent = onEvent
        self.makeUplink = uplink
        self.dnsServer = configuration.dnsServer
        self.leases = MacIPLeaseManager(
            subnet: configuration.subnet,
            gatewayIP: configuration.gatewayIP,
            poolRange: configuration.poolRange,
            leaseDuration: configuration.leaseDuration
        )
    }

    /// Create a MacIP gateway on a node that is running already, with an uplink of the caller's.
    public init(
        node: any AppleTalkSocketSource,
        interfaceName: String = "node",
        configuration: MacIPGatewayConfiguration,
        hostnameResolver: (@Sendable (String) async -> IPv4Address?)? = nil,
        onEvent: (@Sendable (MacIPGatewayEvent) async -> Void)? = nil,
        uplink: @escaping MacIPUplinkFactory
    ) {
        self.init(
            link: .shared(node), interfaceName: interfaceName, configuration: configuration,
            hostnameResolver: hostnameResolver, onEvent: onEvent, uplink: uplink
        )
    }

    #if !os(WASI)
    /// Create a MacIP gateway on a node that is running already. Its uplink is ``UserspaceNATEngine``.
    public init(
        node: any AppleTalkSocketSource,
        interfaceName: String = "node",
        configuration: MacIPGatewayConfiguration = MacIPGatewayConfiguration(),
        hostnameResolver: (@Sendable (String) async -> IPv4Address?)? = nil,
        onEvent: (@Sendable (MacIPGatewayEvent) async -> Void)? = nil
    ) {
        self.init(
            link: .shared(node), interfaceName: interfaceName, configuration: configuration,
            hostnameResolver: hostnameResolver, onEvent: onEvent, uplink: Self.userspaceNAT(configuration)
        )
    }

    /// Create a MacIP gateway on a transport that nothing else reads from. Its uplink is
    /// ``UserspaceNATEngine``.
    public init(
        io: any AppleTalkDatagramIO,
        interface: String,
        localAddress: AppleTalkAddress? = nil,
        ownsIO: Bool = true,
        configuration: MacIPGatewayConfiguration = MacIPGatewayConfiguration(),
        hostnameResolver: (@Sendable (String) async -> IPv4Address?)? = nil,
        onEvent: (@Sendable (MacIPGatewayEvent) async -> Void)? = nil
    ) {
        self.init(
            link: AppleTalkServerLink(io: io, interface: interface, address: localAddress, ownsIO: ownsIO),
            interfaceName: interface, configuration: configuration,
            hostnameResolver: hostnameResolver, onEvent: onEvent, uplink: Self.userspaceNAT(configuration)
        )
    }

    private static func userspaceNAT(_ configuration: MacIPGatewayConfiguration) -> MacIPUplinkFactory {
        { send in
            UserspaceNATEngine(
                gatewayIP: configuration.gatewayIP,
                dnsServer: configuration.usesSystemDNS ? nil : configuration.dnsServer,
                maxTCPMSS: MacIPMTU.clampedTCPMSS,
                enableICMPProxy: configuration.enableICMPProxy,
                hostServices: configuration.hostServices,
                emitIPv4: send
            )
        }
    }
    #endif

    /// The gateway's address while it runs. It changes when the transport learns its network number
    /// from a router.
    public var listeningAddress: AppleTalkAddress? { socket?.boundAddress }

    private var isStarting = false
    private var lifecycleGeneration: UInt64 = 0

    /// Start the MacIP gateway, bind DDP socket (default 72), register NBP `IPGATEWAY`,
    /// start the uplink, and begin processing KIP ATP & DDP type 22 packets.
    @discardableResult
    public func start() async throws -> AppleTalkAddress {
        if isRunning, let socket { return socket.boundAddress }
        guard !isStarting else { throw CancellationError() }
        isStarting = true
        lifecycleGeneration &+= 1
        let gen = lifecycleGeneration
        defer {
            if lifecycleGeneration == gen {
                isStarting = false
            }
        }

        let socket = try await link.open(socket: configuration.socket)
        guard lifecycleGeneration == gen else {
            // `stop()` came meanwhile and has closed what this gateway owns.
            await socket.close()
            throw CancellationError()
        }
        let members = CableMembers(of: socket, link: link)
        let uplink = makeUplink { [weak self] packet in await self?.sendOutboundIPv4ToMac(packet) }
        do {
            try socket.answerNBPLookups { [configuration, addresses = uplink.addresses, number = socket.boundAddress.socket] request in
                guard members.containsOrIsNext(to: request.network) else { return [] }
                return Self.names(answering: request, configuration: configuration, socket: number, addresses: addresses)
            }
        } catch {
            await link.close(socket)
            throw error
        }
        self.socket = socket
        self.members = members

        await uplink.start()
        addresses = uplink.addresses
        await addresses?.begin { [weak self] in await self?.isUsedByMac($0, mustAnswer: $1) ?? false }
        guard lifecycleGeneration == gen else {
            await uplink.stop()
            throw CancellationError()
        }
        self.uplink = uplink

        isRunning = true
        startedAt = Date()

        readerTask = Task { [weak self] in
            // Ends when the socket closes.
            while !Task.isCancelled, let datagram = try? await socket.readDDP() {
                await self?.handleIncomingDatagram(datagram)
            }
        }

        if addresses != nil {
            maintenanceTask = Task { [weak self] in
                while (try? await Task.sleep(for: .seconds(30))) != nil { await self?.maintainAddresses() }
            }
        }

        let bound = socket.boundAddress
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
        isRunning = false
        startedAt = nil
        let (open, oldUplink) = (socket, uplink)
        (socket, uplink, addresses, members) = (nil, nil, nil, nil)
        maintenanceTask?.cancel()
        maintenanceTask = nil
        readerTask?.cancel()
        readerTask = nil
        responder.removeAll()
        pendingNBPPackets.removeAll()
        lastNBPLookupSent.removeAll()

        await oldUplink?.stop()
        await link.close(open)
        guard open != nil else { return }
        await onEvent?(.stopped)
    }

    /// Actor-safe live snapshot for CLI status displays and Platinum GUI tables.
    public func snapshot() async -> MacIPGatewaySnapshot {
        let natStats = await uplink?.snapshot() ?? NATStatsSnapshot()
        let activeLeases = leases.activeLeases().map { lease in
            var lease = lease
            lease.interface = interfaceName
            return lease
        }
        return MacIPGatewaySnapshot(
            isRunning: isRunning,
            gatewayName: configuration.gatewayName,
            networks: [AppleTalkServedNetwork(interface: interfaceName, address: socket?.boundAddress)],
            subnet: configuration.subnet,
            gatewayIP: configuration.gatewayIP,
            dnsServer: followsSystemDNS ? SystemDNSResolver.defaultDNSServer() : dnsServer,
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

    private func handleIncomingDatagram(_ datagram: AppleTalkDatagram) async {
        // Only Macs here: a tunnel or a peer can lead to strangers, who would use this computer's connection and
        // reach the computers of the local network.
        guard socket != nil, members?.containsOrIsNext(to: datagram.sourceNet) == true else { return }
        switch datagram.protocolType {
        case DDPConstants.protocolATP:
            await handleKIPATPDatagram(datagram)
        case DDPConstants.protocolNBP:
            await handleNBPLookupReply(datagram)
        case MacIPConstants.ddpProtocolIP:
            await handleIPv4Datagram(datagram)
        default:
            break
        }
    }

    // MARK: - NBP Advertisement, Proxy ARP & Lookup Replies

    /// The names that answer a lookup. They are not a fixed table, because one entity goes by several
    /// names here and which one is returned matters to the client.
    static func names(
        answering request: NBPTuple,
        configuration: MacIPGatewayConfiguration,
        socket: UInt8,
        addresses: (any MacIPAddressSource)? = nil
    ) -> [NBPRegisteredName] {
        func name(_ object: String, _ type: String) -> NBPRegisteredName {
            NBPRegisteredName(object: object, type: type, zone: configuration.zone, socket: socket)
        }
        var names: [NBPRegisteredName] = []
        let gatewayIP = configuration.gatewayIP.description

        // 1. IPGATEWAY advertisement (`Apple IP Gateway 1.0` `DRVR 69` `FUN_00001eb8`;
        //    `MacTCP 2.0.6` `iplp 128` `findKIP @ 0x09c8` -> `FUN_00000bc4`):
        //    Wildcard `=:IPGATEWAY@*` (and partial `≈` wildcards matching the IP) MUST return a
        //    single tuple whose NBP Object is the dotted-decimal `<gatewayIP>` string because
        //    MacTCP 2.0.6 unconditionally parses `tuple.object` as 4 decimal octets separated by
        //    '.' without length or character validation. Exact lookups for `<gatewayIP>`,
        //    `<subnet>`, or `<gatewayName>` continue to match in that priority order.
        let aliases = [gatewayIP, configuration.subnet.description, NBPNameMatcher.fitted(configuration.gatewayName)]
        if let match = aliases.lazy.map({ name($0, MacIPConstants.nbpGatewayType) })
            .first(where: { $0.matches(object: request.object, type: request.type) }) {
            names.append(match)
        }

        // 2. IPADDRESS registration + scoped Gateway NBP Proxy ARP (IETF MacIP-1 §3.2.4.3 & §3.7;
        //    `MacTCP 2.0.6` `iplp 128` `Atlk_probe @ 0x0834..0x08d2`, `getAtlkAddr @ 0x0e88`):
        //    Respond for the gateway's own IP (wildcard or exact) AND for exact off-subnet IPs
        //    (`!configuration.subnet.contains(requestedIP)`) so Classic Macs route off-subnet
        //    destinations (e.g. `1.1.1.1`) to this gateway's DDP socket 72.
        //    NEVER answer for other on-subnet host IPs (whether leased or unassigned): MacTCP 2.0.6
        //    `Atlk_probe` (`0x0834`) probes `<myIP>:IPADDRESS@*` before registering a manual/static
        //    or dynamic IP and aborts with a duplicate-IP conflict if `numGotten != 0` (`0x08c0`).
        //    When Macs share a network with other computers, those are on-subnet too. A Mac reaches them only
        //    through this gateway, so it speaks for the ones that are known to be there.
        let ownAddress = name(gatewayIP, MacIPConstants.nbpAddressType)
        let requester = AppleTalkAddress(network: request.network, node: request.node, socket: request.socket)
        if ownAddress.matches(object: request.object, type: request.type) {
            names.append(ownAddress)
        } else if let requestedIP = IPv4Address(request.object),
                  requestedIP == configuration.gatewayIP || !configuration.subnet.contains(requestedIP)
                    || (addresses != nil && configuration.subnet.isUsableHost(requestedIP)) {
            let proxied = name(requestedIP.description, MacIPConstants.nbpAddressType)
            if AppleTalkNameCodec.matchesNBPField(pattern: request.type, value: proxied.type),
               requestedIP == configuration.gatewayIP || !configuration.subnet.contains(requestedIP)
                || addresses?.answersLookup(for: requestedIP, from: requester) == true {
                names.append(proxied)
            }
        }
        return names
    }

    private func handleNBPLookupReply(_ datagram: AppleTalkDatagram) async {
        let tuples = NBPParser.parseLookupReply(datagram.payload)
        guard !tuples.isEmpty else { return }
        let now = Date()
        // Age out stale answers once per reply, not once per tuple: a reply with many tuples must
        // not re-sweep the whole table for each (previously O(tuples × answers) per packet).
        lookupAnswers = lookupAnswers.filter { now.timeIntervalSince($0.value.at) < 5 }
        for tuple in tuples {
            guard tuple.type.caseInsensitiveCompare(MacIPConstants.nbpAddressType) == .orderedSame,
                  let ip = IPv4Address(tuple.object) else {
                continue
            }
            let atAddr = AppleTalkAddress(network: tuple.network, node: tuple.node, socket: tuple.socket)
            if let addresses {
                // Record the answer, but only within the size ceiling so a flood of distinct
                // addresses cannot grow the table without bound; a known address, or one with a
                // probe in flight, always updates so a live holder's reply is never crowded out.
                if lookupAnswers[ip] != nil || probingIPs.contains(ip) || lookupAnswers.count < Self.maxLookupAnswers {
                    lookupAnswers[ip] = (atAddr, now)
                }
                guard addresses.isHeld(ip) else { continue }
                guard addresses.isHeld(ip, by: atAddr) else {
                    checkMove(of: ip, to: atAddr, linkSource: datagram.linkSource, in: addresses)
                    continue
                }
                holderAnswers.insert(ip)
            }
            await noteAddress(of: ip, at: atAddr, linkSource: datagram.linkSource)
        }
    }

    /// Records where the Mac with `ip` is, and sends it the packets that waited for that.
    private func noteAddress(of ip: IPv4Address, at address: AppleTalkAddress, linkSource: [UInt8]?) async {
        let now = Date()
        leases.recordNBPAddress(ip: ip, appleTalkAddress: address, linkSource: linkSource, now: now)
        for item in pendingNBPPackets.removeValue(forKey: ip) ?? [] where now.timeIntervalSince(item.queuedAt) < 5.0 {
            await deliverIPv4ToAppleTalk(
                ipv4Data: item.data, destinationIP: ip, appleTalkAddress: address, linkSource: linkSource
            )
        }
    }

    private func sendNBPLookupForIP(_ ip: IPv4Address) async {
        guard socket != nil else { return }
        let now = Date()
        if let last = lastNBPLookupSent[ip], now.timeIntervalSince(last) < 1.0 {
            return
        }
        lastNBPLookupSent[ip] = now
        await sendNBPLookup(for: ip, to: AppleTalkAddress(network: 0, node: 0xFF, socket: 0), zone: configuration.zone)
    }

    /// Asks the station at `target`, or all on this cable, whether it has the address `ip`.
    private func sendNBPLookup(for ip: IPv4Address, to target: AppleTalkAddress, zone: String) async {
        guard let socket else { return }
        let nbpID = nextNBPID
        nextNBPID &+= 1
        if nextNBPID == 0 { nextNBPID = 1 }

        let packet = NBPBuilder.lookupPacket(
            object: ip.description,
            type: MacIPConstants.nbpAddressType,
            zone: zone,
            id: nbpID,
            address: socket.boundAddress
        )
        try? await socket.sendDDP(
            destination: AppleTalkAddress(network: target.network, node: target.node, socket: NBPConstants.nisSocket),
            sourceSocket: socket.boundAddress.socket,
            protocolType: DDPConstants.protocolNBP,
            payload: packet
        )
    }

    /// Ends the leases that will have run out by `date`. For tests only.
    func expireLeases(asOf date: Date) { leases.purgeExpired(now: date) }

    /// Makes sure that the address `client` gets next is not in use. Returns `false` if every one
    /// tried is.
    ///
    /// A lease that ran out does not mean that its Mac is off: only IP traffic renews it. So the
    /// network is asked with the lookup that MacIP uses to find a client (`<ip>:IPADDRESS`,
    /// IETF MacIP-1 section 3.7), which a Mac answers for the address it uses.
    private func findUnusedAddress(for client: AppleTalkAddress) async -> Bool {
        let generation = lifecycleGeneration
        for _ in 0..<Self.maxAddressChecks {
            guard let ip = leases.addressToVerify(for: client) else { return true }
            if await isAnswered(ip) { continue } // The answer renewed the lease of its Mac.
            guard isRunning, lifecycleGeneration == generation else { return false }
            leases.confirmUnused(ip)
        }
        return leases.addressToVerify(for: client) == nil
    }

    private func isAnswered(_ ip: IPv4Address) async -> Bool {
        for _ in 0..<3 {
            lastNBPLookupSent[ip] = nil
            await sendNBPLookupForIP(ip)
            // The broadcast stays on this cable, and the Mac may be behind a router. A lookup can
            // go straight to a node's names information socket (Inside AppleTalk, 2nd Ed., Ch. 7,
            // p. 7-9); "*" stands for whatever zone it is in.
            if let holder = leases.formerHolder(of: ip) { await sendNBPLookup(for: ip, to: holder, zone: "*") }
            for _ in 0..<8 {
                try? await Task.sleep(for: .milliseconds(50))
                if leases.isActiveClientIP(ip) { return true }
            }
        }
        return false
    }

    // MARK: - Addresses from the Uplink's Network

    /// Whether a Mac on this network has `ip`: it sent something lately (unless it `mustAnswer`), or it answers a
    /// lookup.
    private func isUsedByMac(_ ip: IPv4Address, mustAnswer: Bool) async -> Bool {
        leases.purgeExpired()
        if !mustAnswer, leases.isActiveClientIP(ip) { return true }
        // A lease that ran out also tells where the Mac was, for one behind a router.
        let holder = leases.resolve(ip: ip)?.address ?? leases.formerHolder(of: ip)
        lookupAnswers[ip] = nil
        // Reserve a slot for this probe's reply so a full answer table cannot discard it.
        probingIPs.insert(ip)
        defer { probingIPs.remove(ip) }
        for _ in 0..<2 {
            lastNBPLookupSent[ip] = nil
            await sendNBPLookupForIP(ip)
            if let holder { await sendNBPLookup(for: ip, to: holder, zone: "*") }
            for _ in 0..<8 {
                try? await Task.sleep(for: .milliseconds(50))
                if lookupAnswers[ip] != nil { return true }
            }
        }
        return false
    }

    /// A Mac says that it has the address of another one, which may be the same Mac with another node number
    /// after a restart. Believe it only if the holder doesn't answer anymore.
    private func checkMove(
        of ip: IPv4Address, to new: AppleTalkAddress, linkSource: [UInt8]?, in addresses: any MacIPAddressSource
    ) {
        guard claims.count < Self.maxSlowRequests, claims.insert(ip).inserted else { return }
        Task {
            defer { claims.remove(ip) }
            leases.purgeExpired()
            let holder = leases.resolve(ip: ip)?.address ?? leases.formerHolder(of: ip)
            holderAnswers.remove(ip)
            for _ in 0..<3 {
                if let holder { await sendNBPLookup(for: ip, to: holder, zone: "*") }
                try? await Task.sleep(for: .milliseconds(300))
                if holderAnswers.contains(ip) { return }
            }
            guard isRunning, addresses.isHeld(ip) else { return }
            await addresses.move(ip, to: new)
            await noteAddress(of: ip, at: new, linkSource: linkSource)
        }
    }

    private func maintainAddresses() async {
        guard let addresses else { return }
        await addresses.maintain()
        leases.remove { !addresses.isHeld($0) }
    }

    /// Gives `client` an address of the uplink's network, or `ip`, if that is not `nil` and nobody else has it.
    private func obtainAddress(
        _ ip: IPv4Address? = nil, from addresses: any MacIPAddressSource, for client: AppleTalkAddress,
        kind: MacIPLeaseKind, linkSource: [UInt8]?
    ) async -> MacIPLease? {
        let generation = lifecycleGeneration
        let address: IPv4Address? = if let ip {
            await addresses.claim(ip, for: client) ? ip : nil
        } else {
            await addresses.assign(to: client)
        }
        guard let address, isRunning, lifecycleGeneration == generation else { return nil }
        if configuration.direct?.usesNetworkDNS == true { dnsServer = await addresses.dnsServer ?? dnsServer }
        return leases.record(address, for: client, kind: kind, linkSource: linkSource)
    }

    /// Whether `client` may send from `ip`. If nobody has the address, this starts to get it for the Mac, which had
    /// it before this gateway started or was set to it by hand, and the Mac's next packets pass.
    private func maySend(
        from ip: IPv4Address, _ client: AppleTalkAddress, linkSource: [UInt8]?, through addresses: any MacIPAddressSource
    ) async -> Bool {
        if addresses.isHeld(ip, by: client) { return true }
        guard configuration.subnet.isUsableHost(ip) else { return false }
        if addresses.isHeld(ip) {
            // The Mac may have started again with another node number. Its name tells.
            await sendNBPLookupForIP(ip)
            return false
        }
        guard claims.count < Self.maxSlowRequests, claims.insert(ip).inserted else { return false }
        Task {
            if let lease = await obtainAddress(ip, from: addresses, for: client, kind: .gleaned, linkSource: linkSource) {
                await onEvent?(.leaseAssigned(lease))
            }
            claims.remove(ip)
        }
        return false
    }

    // MARK: - KIP / MacIPGP ATP Control Plane

    private func handleKIPATPDatagram(_ datagram: AppleTalkDatagram) async {
        let transaction: ATPRequest
        switch responder.receive(datagram) {
        case .request(let new):
            transaction = new
        case .repeated(let old, packets: let packets):
            // Ch. 9 p. 9-24: answered from the kept reply, without doing the work again.
            await sendKIPReply(packets, to: old)
            return
        case nil:
            return
        }

        guard let request = KIPControlMessage.parse(transaction.packet.payload) else {
            responder.abandon(transaction)
            return
        }
        let mustVerifyAddress = addresses == nil
            ? request.knownOpcode == .ipAssign && leases.addressToVerify(for: transaction.requester) != nil
            : [.ipAssign, .ipStatic].contains(request.knownOpcode)
        if request.knownOpcode == .ipName || mustVerifyAddress {
            // A resolver may take many seconds to give up, and the receive loop carries all IP
            // traffic, including the answer of a Mac that is asked whether it uses an address.
            // Repeats of a request being answered, and ones past the limit, are dropped: the
            // client asks again.
            guard slowRequests.count < Self.maxSlowRequests, slowRequests.insert(transaction.id).inserted else {
                responder.abandon(transaction)
                return
            }
            let generation = lifecycleGeneration
            Task { [weak self] in
                await self?.answerSlowRequest(request, transaction: transaction, generation: generation)
            }
            return
        }
        let response = await processKIPRequest(
            request, from: transaction.requester, linkSource: transaction.linkSource
        )
        await finish(transaction, with: response)
    }

    private func answerSlowRequest(
        _ request: KIPControlMessage, transaction: ATPRequest, generation: UInt64
    ) async {
        let response = await processKIPRequest(request, from: transaction.requester, linkSource: transaction.linkSource)
        slowRequests.remove(transaction.id)
        guard isRunning, lifecycleGeneration == generation else {
            responder.abandon(transaction)
            return
        }
        await finish(transaction, with: response)
    }

    /// Answer a request in one packet, and keep the answer if the request is exactly-once.
    private func finish(_ transaction: ATPRequest, with response: KIPControlMessage) async {
        let packets = responder.reply(
            to: transaction, userBytes: MacIPConstants.atpUserBytes, payload: response.encode()
        )
        await sendKIPReply(packets, to: transaction)
    }

    private func sendKIPReply(_ packets: [Data], to transaction: ATPRequest) async {
        await sendGatewayReply(
            packets,
            protocolType: DDPConstants.protocolATP,
            to: transaction.requester,
            replyingTo: transaction.linkSource
        )
    }

    private var followsSystemDNS: Bool { configuration.usesSystemDNS && configuration.direct == nil }
    var dnsServerForMacs: IPv4Address { followsSystemDNS ? configuration.gatewayIP : dnsServer }

    private func baseReply(opcode: KIPOpcode, ipAddress: IPv4Address = .zero, text: String = "") -> KIPControlMessage {
        KIPControlMessage(
            opcode: opcode.rawValue,
            ipAddress: ipAddress,
            nameServer: dnsServerForMacs,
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
            let assigned = if let addresses {
                await obtainAddress(from: addresses, for: client, kind: .dynamic, linkSource: linkSource)
            } else {
                await findUnusedAddress(for: client) ? leases.assignDynamic(for: client, linkSource: linkSource) : nil
            }
            guard let lease = assigned else {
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
            let registered: Result<MacIPLease, MacIPStaticError> = if let addresses {
                await obtainAddress(
                    request.ipAddress, from: addresses, for: client, kind: .static, linkSource: linkSource
                ).map { .success($0) } ?? .failure(
                    configuration.subnet.contains(request.ipAddress) ? .alreadyInUse : .outsideSubnet
                )
            } else {
                leases.registerStatic(ip: request.ipAddress, for: client, linkSource: linkSource)
            }
            switch registered {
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
                await addresses?.release(released.ipAddress, from: client)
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

        // Before the sender's address is learned, which an attack would forge.
        if let rule = PacketFirewall.violation(inIPv4: rawPayload) {
            recordBlocked(parsed, by: rule)
            return
        }

        let sourceAT = AppleTalkAddress(
            network: datagram.sourceNet,
            node: datagram.sourceNode,
            socket: datagram.sourceSocket
        )

        if let addresses,
           await !maySend(from: parsed.source, sourceAT, linkSource: datagram.linkSource, through: addresses) { return }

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
            // Only here: many connections to the gateway or the internet do no harm to a Mac.
            if let rule = firewall.violation(inIPv4: parsed.isFragmented ? packet.serialize() : rawPayload) {
                recordBlocked(packet, by: rule)
                return
            }
            // A packet put together from fragments has to be split again. One that came whole is
            // passed on whole: it fits DDP, also when it is longer than the MTU for our own packets.
            for fragment in packet.fragment(mtu: parsed.isFragmented ? configuration.mtu : MacIPMTU.maxDDPPayload) {
                await deliverIPv4ToAppleTalk(
                    ipv4Data: fragment,
                    destinationIP: packet.destination,
                    appleTalkAddress: peer.address,
                    linkSource: peer.linkSource
                )
            }
            return
        }

        await uplink?.handleInboundPacket(packet)
    }

    /// Keeps what a test blocks out of the log that every other test shares.
    func setFirewallLog(_ log: PacketFirewallLog) { firewallLog = log }

    private func recordBlocked(_ packet: IPv4Packet, by rule: PacketFirewallRule) {
        firewallLog.record(
            rule, origin: "MacIP", source: packet.source.description, destination: packet.destination.description
        )
    }

    /// Outbound path from the uplink back to a Classic Mac over DDP type 22.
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
            [ipv4Data],
            protocolType: MacIPConstants.ddpProtocolIP,
            to: appleTalkAddress,
            replyingTo: linkSource
        )
        totalPacketsTx &+= 1
        totalBytesTx &+= UInt64(ipv4Data.count)
        leases.recordOutbound(to: destinationIP, byteCount: ipv4Data.count)
    }

    private func sendGatewayReply(
        _ payloads: [Data],
        protocolType: UInt8,
        to destination: AppleTalkAddress,
        replyingTo linkSource: [UInt8]?
    ) async {
        guard let socket else { return }
        try? await socket.sendReply(
            payloads, to: destination, from: socket.boundAddress.socket, protocolType: protocolType,
            replyingTo: linkSource
        )
    }
}
