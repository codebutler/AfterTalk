// AURPTunnelService.swift
// AppleTalkCore
//
// RFC 1504 AURP (AppleTalk Update-Based Routing Protocol, UDP port 387)
// exterior-router peer & AppleTalkDatagramIO bridge for Apple Internet Router 3.0,
// jrouter, and GlobalTalk peering.

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
import Dispatch
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
#endif
import Logging
import Utilities

private let aurpLogger = Logger(label: "com.codebutler.aftertalk.aurp")

// MARK: - Errors

/// Reasons an AURP tunnel cannot be opened or used.
public enum AURPError: Error, CustomStringConvertible, Sendable {
    case socketFailed(operation: String, errno: Int32)
    case resolutionFailed(String)
    case handshakeTimeout(String)
    case peerRejected(Int16)
    case notOpen
    case wireLinkUnavailable
    /// The local port that peers send to belongs to another program, or needs more rights.
    case listenPortUnavailable(port: UInt16, errno: Int32)

    public var description: String {
        switch self {
        case .socketFailed(let op, let code):
            #if !os(WASI)
            let msg = unsafe String(cString: strerror(code))
            return "AURP \(op) failed (errno \(code): \(msg))"
            #else
            return "AURP \(op) failed (code \(code))"
            #endif
        case .resolutionFailed(let host):
            return "Could not resolve AURP peer '\(host)'"
        case .handshakeTimeout(let peer):
            return "AURP handshake with '\(peer)' timed out"
        case .peerRejected(let code):
            return "AURP peer rejected connection (error \(code))"
        case .notOpen:
            return "AURP tunnel is not open"
        case .wireLinkUnavailable:
            return "AURP UDP wire link factory is not registered on this platform"
        case .listenPortUnavailable(let port, let code):
            #if !os(WASI)
            if code == EACCES || code == EPERM {
                return "UDP port \(port) needs administrator rights, so no AURP peer can connect"
            }
            #endif
            return "UDP port \(port) is in use by another program, so no AURP peer can connect"
        }
    }
}

#if !os(WASI)
extension AURPError: LocalizedError {
    public var errorDescription: String? { description }
}
#endif

// MARK: - Injectable Wire Link (UDP Socket or Deterministic In-Memory Loopback)

/// Low-level packet link underneath `AURPTunnelService` and `AURPRouterPort`.
/// Implemented by `AURPUDPWireLink` (native POSIX UDP 387), `WASIAURPUDPWireLink`
/// (browser virtual UDP 387), and `AURPLoopbackWireLink` (in-process tests).
public protocol AURPWireLink: Sendable {
    func open(onPacket: @escaping @Sendable (Data) -> Void) async throws -> (
        localDI: AURPDomainIdentifier,
        peerDI: AURPDomainIdentifier
    )
    func send(_ data: Data) async throws
    func close() async
    /// Forget a peer that introduced itself to a link opened without one (`listen`), because its
    /// AURP connections have ended. The link may then accept another peer's `Open-Req`.
    func releaseLearnedPeer() async
    /// Whether `open` has to look up the peer's name, which can take long.
    var looksUpPeer: Bool { get }
    /// Looks up the name of a configured peer again, after the connection to it was lost.
    /// - Returns: The peer's new identifier if it has another address now, to which packets go from then on.
    func lookUpPeerAgain() async -> AURPDomainIdentifier?
}

public extension AURPWireLink {
    /// Links with a fixed peer have nothing to forget.
    func releaseLearnedPeer() async {}
    var looksUpPeer: Bool { false }
    func lookUpPeerAgain() async -> AURPDomainIdentifier? { nil }
}

/// Pluggable default UDP wire link registry so platforms without POSIX sockets (such as browser
/// WASI using `WASIVNetUDPSocket`) can register their default UDP link factory once at startup.
public enum AURPWireLinkRegistry {
    public typealias Factory = @Sendable (_ peerHost: String, _ peerPort: UInt16, _ localPort: UInt16) -> any AURPWireLink

    private final class Storage: @unchecked Sendable {
        let lock = PlatformLock()
        var customFactory: Factory?
    }

    private static let storage = Storage()

    /// Register a platform-default ``AURPWireLink`` factory (e.g. `WASIAURPUDPWireLink` on WASI).
    public static func registerDefaultFactory(_ factory: Factory?) {
        storage.lock.withLock {
            storage.customFactory = factory
        }
    }

    /// Create the default ``AURPWireLink`` for `(peerHost, peerPort, localPort)`.
    /// - Parameter onlyListens: This side never contacts the peer, so it needs `localPort` itself.
    public static func makeDefault(
        peerHost: String,
        peerPort: UInt16 = AURPConstants.defaultPort,
        localPort: UInt16 = AURPConstants.defaultPort,
        onlyListens: Bool = false
    ) throws -> any AURPWireLink {
        if let factory = storage.lock.withLock({ storage.customFactory }) {
            return factory(peerHost, peerPort, localPort)
        }
        #if !os(WASI)
        return AURPUDPWireLink(peerHost: peerHost, peerPort: peerPort, localPort: localPort, onlyListens: onlyListens)
        #else
        throw AURPError.wireLinkUnavailable
        #endif
    }
}

/// Deterministic in-memory bidirectional link pair for two-peer RFC 1504 testing.
public final class AURPLoopbackWireLink: AURPWireLink, @unchecked Sendable {
    private let lock = PlatformLock()
    private let localDI: AURPDomainIdentifier
    private let peerDI: AURPDomainIdentifier
    private weak var peer: AURPLoopbackWireLink?
    private var handler: (@Sendable (Data) -> Void)?
    private var pendingBeforeOpen: [Data] = []
    private var isClosed = false

    private init(localDI: AURPDomainIdentifier, peerDI: AURPDomainIdentifier) {
        self.localDI = localDI
        self.peerDI = peerDI
    }

    public static func makePair(
        diA: AURPDomainIdentifier = .ipv4(10, 0, 0, 1),
        diB: AURPDomainIdentifier = .ipv4(10, 0, 0, 2)
    ) -> (AURPLoopbackWireLink, AURPLoopbackWireLink) {
        let a = AURPLoopbackWireLink(localDI: diA, peerDI: diB)
        let b = AURPLoopbackWireLink(localDI: diB, peerDI: diA)
        a.peer = b
        b.peer = a
        return (a, b)
    }

    public func open(onPacket: @escaping @Sendable (Data) -> Void) async throws -> (
        localDI: AURPDomainIdentifier,
        peerDI: AURPDomainIdentifier
    ) {
        let queued: [Data] = lock.withLock {
            self.isClosed = false
            self.handler = onPacket
            let q = self.pendingBeforeOpen
            self.pendingBeforeOpen.removeAll()
            return q
        }
        for pkt in queued {
            onPacket(pkt)
        }
        return (localDI, peerDI)
    }

    public func send(_ data: Data) async throws {
        guard let target = lock.withLock({ isClosed ? nil : peer }) else {
            throw AURPError.notOpen
        }
        target.deliver(data)
    }

    private func deliver(_ data: Data) {
        let h: (@Sendable (Data) -> Void)? = lock.withLock {
            guard !isClosed else { return nil }
            if let handler {
                return handler
            }
            pendingBeforeOpen.append(data)
            return nil
        }
        h?(data)
    }

    public func close() async {
        lock.withLock {
            isClosed = true
            handler = nil
            pendingBeforeOpen.removeAll()
        }
    }
}

#if !os(WASI)
/// AURP over UDP port 387 (RFC 1504, "AURP-Tr" over UDP) for one peer, on macOS and Linux.
///
/// All links of the process with the same local port share one ``AURPUDPSocket``, because a
/// router talks to all its peers from the one well-known port.
public final class AURPUDPWireLink: AURPWireLink, @unchecked Sendable {
    private let peerHost: String
    private let peerPort: UInt16
    private let localPort: UInt16
    private let onlyListens: Bool

    private let lock = NSLock()
    private var connection: (socket: AURPUDPSocket, endpoint: AURPUDPEndpoint)?

    /// - Parameter onlyListens: This side never contacts the peer, so it needs `localPort` itself.
    public init(
        peerHost: String, peerPort: UInt16 = AURPConstants.defaultPort,
        localPort: UInt16 = AURPConstants.defaultPort, onlyListens: Bool = false
    ) {
        self.peerHost = peerHost
        self.peerPort = peerPort
        self.localPort = localPort
        self.onlyListens = onlyListens || AURPConstants.isWildcardPeer(peerHost)
    }

    deinit {
        if let connection { connection.socket.detach(connection.endpoint) }
    }

    public func open(onPacket: @escaping @Sendable (Data) -> Void) async throws -> (
        localDI: AURPDomainIdentifier,
        peerDI: AURPDomainIdentifier
    ) {
        await close()
        let isWildcardPassive = AURPConstants.isWildcardPeer(peerHost)
        let peerIP = isWildcardPassive ? in_addr(s_addr: 0) : try await Self.resolveIPv4Async(host: peerHost)

        var peer = sockaddr_in()
        #if canImport(Darwin)
        peer.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        peer.sin_family = sa_family_t(AF_INET)
        peer.sin_port = peerPort.bigEndian
        peer.sin_addr = peerIP

        let localIP = Self.discoverOutboundIPv4(for: peer) ?? in_addr(s_addr: UInt32(0x7F00_0001).bigEndian)
        let endpoint = AURPUDPEndpoint(peer: isWildcardPassive ? nil : peer, onPacket: onPacket)
        let socket = try await AURPUDPSocket.attach(endpoint, localPort: localPort, needsPort: onlyListens)
        lock.withLock { connection = (socket, endpoint) }
        return (
            Self.domainIdentifier(from: localIP),
            isWildcardPassive ? .null : Self.domainIdentifier(from: peerIP)
        )
    }

    public func releaseLearnedPeer() async {
        lock.withLock { connection }?.endpoint.releaseLearnedPeer()
    }

    public var looksUpPeer: Bool { !AURPConstants.isWildcardPeer(peerHost) && Self.literalIPv4(peerHost) == nil }

    /// A peer with a dynamic DNS name gets a new address now and then.
    public func lookUpPeerAgain() async -> AURPDomainIdentifier? {
        guard looksUpPeer, let endpoint = lock.withLock({ connection })?.endpoint,
              let address = try? await Self.resolveIPv4Async(host: peerHost),
              endpoint.movePeer(to: address) else { return nil }
        return Self.domainIdentifier(from: address)
    }

    public func send(_ data: Data) async throws {
        guard let connection = lock.withLock({ connection }) else { throw AURPError.notOpen }
        // Without a peer there is no destination; sending to 0.0.0.0 would reach this host.
        guard let peer = connection.endpoint.currentPeer else { return }
        try connection.socket.send(data, to: peer)
    }

    /// Stops the link. When it was the last one on its local port, the port is free on return.
    public func close() async {
        let old = lock.withLock {
            let old = connection
            connection = nil
            return old
        }
        guard let old else { return }
        if old.socket.detach(old.endpoint) {
            await old.socket.waitUntilClosed()
        }
    }

    /// Resolves `host` to an IPv4 address without blocking Swift's cooperative thread pool:
    /// IPv4 dotted-quad literals parse inline via `inet_pton`, while hostnames dispatch
    /// blocking `getaddrinfo(3)` onto a non-cooperative GCD queue.
    private static func resolveIPv4Async(host: String) async throws -> in_addr {
        if let direct = literalIPv4(host) { return direct }
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    continuation.resume(returning: try Self.resolveIPv4(host: host))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func literalIPv4(_ host: String) -> in_addr? {
        var direct = in_addr()
        return unsafe inet_pton(AF_INET, host, &direct) == 1 ? direct : nil
    }

    private static func resolveIPv4(host: String) throws -> in_addr {
        var hints = unsafe addrinfo()
        unsafe hints.ai_family = AF_INET
        #if canImport(Darwin)
        unsafe hints.ai_socktype = SOCK_DGRAM
        #elseif canImport(Glibc)
        unsafe hints.ai_socktype = Int32(SOCK_DGRAM.rawValue)
        #endif
        var result: UnsafeMutablePointer<addrinfo>?
        let status = unsafe getaddrinfo(host, nil, &hints, &result)
        guard status == 0, let first = unsafe result else {
            throw AURPError.resolutionFailed(host)
        }
        defer { unsafe freeaddrinfo(result) }
        guard let sa = unsafe first.pointee.ai_addr else {
            throw AURPError.resolutionFailed(host)
        }
        let sin = unsafe sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { unsafe $0.pointee }
        return sin.sin_addr
    }

    private static func discoverOutboundIPv4(for peer: sockaddr_in) -> in_addr? {
        #if canImport(Darwin)
        let probe = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        #elseif canImport(Glibc)
        let probe = Glibc.socket(AF_INET, Int32(SOCK_DGRAM.rawValue), Int32(IPPROTO_UDP))
        #endif
        guard probe >= 0 else { return nil }
        defer {
            #if canImport(Darwin)
            Darwin.close(probe)
            #elseif canImport(Glibc)
            Glibc.close(probe)
            #endif
        }
        var target = peer
        let connected = unsafe withSockAddr(&target) { sa -> Int32 in
            #if canImport(Darwin)
            return unsafe Darwin.connect(probe, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            #elseif canImport(Glibc)
            return unsafe Glibc.connect(probe, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            #endif
        }
        guard connected == 0 else { return nil }
        var local = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = unsafe withMutableSockAddr(&local) { sa -> Int32 in
            unsafe getsockname(probe, sa, &len)
        }
        return ok == 0 ? local.sin_addr : nil
    }

    private static func domainIdentifier(from addr: in_addr) -> AURPDomainIdentifier {
        let v = UInt32(bigEndian: addr.s_addr)
        return .ipv4(
            UInt8((v >> 24) & 0xFF),
            UInt8((v >> 16) & 0xFF),
            UInt8((v >> 8) & 0xFF),
            UInt8(v & 0xFF)
        )
    }
}
#endif // !os(WASI)

// MARK: - AURPTunnelService (RFC 1504 Peer + AppleTalkDatagramIO)

/// RFC 1504 AURP exterior-router peer over UDP port 387 exposing a seamless
/// `AppleTalkDatagramIO` + `AppleTalkSelfAddressingIO` interface.
///
/// - Establishes an AURP peering session (`Open-Req`/`Open-Rsp`, `RI-Req`/`RI-Rsp`/`RI-Ack`,
///   `ZI-Req`/`ZI-Rsp`, `GDZL-Req`/`GDZL-Rsp`, periodic `Tickle`/`Tickle-Ack`, `RI-Upd`, `RD`).
/// - Answers reciprocal peering queries from the remote peer (for AIR 3.0 / jrouter compatibility).
/// - Synthesizes local ZIP (`GetNetInfo`, `GetMyZone`, `GetZoneList`, `GetLocalZones`) and RTMP
///   responses from the learned AURP zone table.
/// - Translates NBP `BrRq` to AURP-tunneled NBP `FwdReq` (function 4) for every remote network
///   in the requested zone.
/// - Encapsulates and decapsulates AppleTalk Long DDP (`packetType = 0x0002`) transparently so
///   `AFPClient`, `AppleTalkTransport`, and `NBPBrowseService` work directly over UDP 387.
public actor AURPTunnelService: AppleTalkDatagramIO, AppleTalkSelfAddressingIO {
    public let peerHost: String
    public let peerPort: UInt16
    public let localPort: UInt16

    private let customLink: (any AURPWireLink)?
    private var link: (any AURPWireLink)?
    private let handshakeTimeout: Duration
    private let tickleInterval: Duration
    private let lastHeardTimeout: Duration
    private let riReqMaxRetries: Int
    private let riReqRetryInterval: Duration
    private let maxPacketSize: Int
    private var autoRespondToAEP: Bool

    private var localDI: AURPDomainIdentifier = .null
    private var peerDI: AURPDomainIdentifier = .null

    private var localAddress: AppleTalkAddress
    /// Whether this end chose its network number itself. See ``chooseFreeNetwork()``.
    private let choosesNetwork: Bool
    /// What the initializer got in place of ``localAddress``'s own network.
    private let configuredRoutes: [AURPRouteTuple]?
    private var configuredZones: [UInt16: [String]]?
    private var exportedRoutes: [AURPRouteTuple] {
        configuredRoutes ?? [
            AURPRouteTuple(rangeStart: localAddress.network, rangeEnd: localAddress.network, isExtended: true, distance: 1)
        ]
    }
    private var exportedZones: [UInt16: [String]] { configuredZones ?? [localAddress.network: ["AfterTalk"]] }

    /// Both RFC 1504 connections with the peer, their timers, and the routes and zones it sent.
    private var session: AURPPeerSession?
    /// Error code from a refused `Open-Req`, for a caller still waiting to be connected.
    private var openRejection: Int16?
    private var tickleAckCount: Int = 0

    // Lifecycle & async coordination
    private var isOpen = false
    private var rxTask: Task<Void, Never>?
    private var timer = AURPSessionTimer()
    private let peerLookupInterval: Duration
    private var peerLookup: Task<Void, Never>?
    private var rxContinuation: AsyncStream<Data>.Continuation?

    private var openWaiter: CheckedContinuation<Void, any Error>?
    private var routesWaiter: CheckedContinuation<Void, Never>?
    private var zonesWaiter: CheckedContinuation<Void, Never>?

    // Incoming DDP datagrams queued for `readDDP()`
    // Newest dropped when full, like a full receive ring.
    private let received = DatagramQueue(capacity: DatagramQueue.serviceCapacity, whenFull: .dropNewest)

    /// Initialize an RFC 1504 / `AIR 3.0.1` AURP tunnel service.
    ///
    /// Default timers and buffer limits match `Apple Internet Router 3.0.1` `'UCns':0`
    /// (`InitTunnel` `CODE:3:0x3666`): `tickleInterval = 30 s`, `lastHeardTimeout = 90 s`,
    /// `riReqMaxRetries = 3`, `riReqRetryInterval = 2 s`, `maxPacketSize = 1024 B`.
    ///
    /// - Parameter localNetwork: The network number of this end. `nil`: a random one that the peer doesn't know yet,
    ///   because the numbers of all networks behind a router must differ.
    public init(
        peerHost: String,
        peerPort: UInt16 = AURPConstants.defaultPort,
        localPort: UInt16 = AURPConstants.defaultPort,
        localNetwork: UInt16? = nil,
        localNode: UInt8 = AURPConstants.defaultLocalNode,
        exportedRoutes: [AURPRouteTuple]? = nil,
        exportedZones: [UInt16: [String]]? = nil,
        handshakeTimeout: Duration = .seconds(3),
        tickleInterval: Duration = .seconds(30),
        lastHeardTimeout: Duration = .seconds(AURPConstants.defaultLastHeardTimeoutSeconds),
        riReqMaxRetries: Int = AURPConstants.defaultMaxRetries,
        riReqRetryInterval: Duration = .seconds(AURPConstants.defaultRetryIntervalSeconds),
        maxPacketSize: Int = AURPConstants.maxPacketSize,
        autoRespondToAEP: Bool = true,
        peerLookupInterval: Duration = .seconds(15),
        link: (any AURPWireLink)? = nil
    ) {
        self.peerHost = peerHost
        self.peerPort = peerPort
        self.localPort = localPort
        self.localAddress = AppleTalkAddress(
            network: localNetwork ?? .random(in: AURPConstants.localNetworks), node: localNode, socket: 0
        )
        self.choosesNetwork = localNetwork == nil
        self.configuredRoutes = exportedRoutes
        self.configuredZones = exportedZones
        self.peerLookupInterval = peerLookupInterval
        self.handshakeTimeout = handshakeTimeout
        self.tickleInterval = tickleInterval
        self.lastHeardTimeout = lastHeardTimeout
        self.riReqMaxRetries = max(1, riReqMaxRetries)
        self.riReqRetryInterval = riReqRetryInterval
        self.maxPacketSize = max(48, maxPacketSize)
        self.autoRespondToAEP = autoRespondToAEP
        self.customLink = link
    }

    /// Update exported zones dynamically (e.g., before pushing a `ZC` zone-change `RI-Upd`).
    public func setExportedZones(_ zones: [UInt16: [String]]) {
        self.configuredZones = zones
    }

    /// Enable or disable the built-in AEP Echoer responder on DDP socket 4.
    public func setAutoRespondToAEP(_ enabled: Bool) {
        self.autoRespondToAEP = enabled
    }

    // MARK: - Inspection Helpers

    public var isPeerConnected: Bool { session?.isReceiverOpen ?? false }
    public var receivedTickleAcks: Int { tickleAckCount }

    public func learnedRoutes() -> [AURPRouteTuple] {
        (session?.routes.values.sorted { $0.rangeStart < $1.rangeStart }) ?? []
    }

    public func learnedZones() -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for list in (session?.zones ?? [:]).values {
            for z in list where !z.isEmpty {
                let key = z.lowercased()
                if seen.insert(key).inserted { result.append(z) }
            }
        }
        for z in session?.domainZones ?? [] where !z.isEmpty {
            let key = z.lowercased()
            if seen.insert(key).inserted { result.append(z) }
        }
        return result.sorted { $0.lowercased() < $1.lowercased() }
    }

    public func networks(inZone zone: String) -> [AURPRouteTuple] {
        if zone.isEmpty || zone == "*" {
            return learnedRoutes()
        }
        var matched: [AURPRouteTuple] = []
        for (net, zones) in session?.zones ?? [:] {
            if zones.contains(where: { AppleTalkNameCodec.equalsCaseInsensitive($0, zone) }) {
                if let route = session?.routes[net] {
                    matched.append(route)
                } else {
                    matched.append(AURPRouteTuple(rangeStart: net, rangeEnd: net, isExtended: true, distance: 1))
                }
            }
        }
        return matched.sorted { $0.rangeStart < $1.rangeStart }
    }

    // MARK: - AppleTalkSelfAddressingIO

    public func acquiredLocalAddress() async -> AppleTalkAddress? {
        isOpen ? localAddress : nil
    }

    /// The zone that this end announces for its own network in its `ZI-Rsp` (RFC 1504), so that a server
    /// here answers a `FwdReq` for that zone (*Inside AppleTalk, 2nd Ed.*, Ch. 7 p. 7-10 & Ch. 8 p. 8-20).
    public func localZoneName() async -> String? { exportedZones[localAddress.network]?.first }

    // MARK: - AppleTalkDatagramIO

    private var isOpening = false
    private var openGeneration: UInt64 = 0

    public func open(interface: String, promiscuous: Bool) async throws {
        guard !isOpen, !isOpening else { return }
        isOpening = true
        openGeneration &+= 1
        let gen = openGeneration
        defer {
            if openGeneration == gen {
                isOpening = false
            }
        }

        let activeLink: any AURPWireLink
        if let customLink {
            activeLink = customLink
        } else {
            let spec = AURPConstants.parseSpec(interface)
            let host = spec?.peerHost ?? peerHost
            let pPort = spec?.peerPort ?? peerPort
            let lPort = spec?.localPort ?? localPort
            activeLink = try AURPWireLinkRegistry.makeDefault(peerHost: host, peerPort: pPort, localPort: lPort)
        }

        let (stream, continuation) = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .bufferingOldest(1024))
        self.rxContinuation = continuation

        let ids: (localDI: AURPDomainIdentifier, peerDI: AURPDomainIdentifier)
        do {
            ids = try await activeLink.open { data in
                continuation.yield(data)
            }
        } catch {
            continuation.finish()
            if openGeneration == gen {
                self.rxContinuation = nil
            }
            throw error
        }

        guard openGeneration == gen else {
            continuation.finish()
            await activeLink.close()
            throw AURPError.notOpen
        }

        self.link = activeLink
        self.localDI = ids.localDI
        self.peerDI = ids.peerDI
        self.isOpen = true
        self.trackedInterface = interface.isEmpty
            ? AURPConstants.interfaceString(peerHost: peerHost, peerPort: peerPort, localPort: localPort)
            : interface
        beginSession(initiates: true, peerHost: customLink == nil ? AURPConstants.parseSpec(interface)?.peerHost ?? peerHost : peerHost)
        startReceiving(stream)
        startFollowingPeer()

        do {
            try await performHandshake()
            guard isOpen, openGeneration == gen else {
                throw AURPError.notOpen
            }
            aurpLogger.info("AURP connected to \(peerHost):\(peerPort) — learned \(learnedRoutes().count) route(s), \(learnedZones().count) zone(s)")
        } catch {
            if openGeneration == gen {
                await close()
            }
            throw error
        }
    }

    /// Open the underlying link and serve as a passive/bidirectional peer without
    /// blocking on initiating an outbound `Open-Req` first (useful in two-peer tests).
    public func startListenerOnly() async throws {
        guard !isOpen, !isOpening else { return }
        isOpening = true
        openGeneration &+= 1
        let gen = openGeneration
        defer {
            if openGeneration == gen {
                isOpening = false
            }
        }
        let activeLink: any AURPWireLink
        if let customLink {
            activeLink = customLink
        } else {
            activeLink = try AURPWireLinkRegistry.makeDefault(peerHost: peerHost, peerPort: peerPort, localPort: localPort)
        }
        let (stream, continuation) = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .bufferingOldest(1024))
        self.rxContinuation = continuation
        let ids: (localDI: AURPDomainIdentifier, peerDI: AURPDomainIdentifier)
        do {
            ids = try await activeLink.open { data in
                continuation.yield(data)
            }
        } catch {
            continuation.finish()
            if openGeneration == gen {
                self.rxContinuation = nil
            }
            throw error
        }
        guard openGeneration == gen else {
            continuation.finish()
            await activeLink.close()
            throw AURPError.notOpen
        }
        self.link = activeLink
        self.localDI = ids.localDI
        self.peerDI = ids.peerDI
        self.isOpen = true
        beginSession(initiates: false, peerHost: peerHost)
        startReceiving(stream)
    }

    /// Start with a fresh connection state machine for the peer behind the open link.
    private func beginSession(initiates: Bool, peerHost: String) {
        openRejection = nil
        session = AURPPeerSession(
            configuration: AURPPeerSession.Configuration(
                initiates: initiates,
                awaitsPeer: AURPConstants.isWildcardPeer(peerHost),
                requestsDomainZones: true,
                handshakeTimeout: handshakeTimeout,
                tickleInterval: tickleInterval,
                lastHeardTimeout: lastHeardTimeout,
                maxRetries: riReqMaxRetries,
                retryInterval: riReqRetryInterval,
                maxPacketSize: maxPacketSize
            ),
            localDI: localDI,
            peerDI: peerDI,
            now: .now
        )
    }

    private func startReceiving(_ stream: AsyncStream<Data>) {
        rxTask = Task { [weak self] in
            for await raw in stream {
                guard let self else { break }
                await self.handleIncomingPacket(raw)
            }
        }
    }

    /// Looks up the peer's name from time to time while there is no connection to it.
    private func startFollowingPeer() {
        peerLookup = Task { [weak self, peerLookupInterval] in
            while (try? await Task.sleep(for: peerLookupInterval)) != nil { await self?.lookUpPeerIfLost() }
        }
    }

    private func lookUpPeerIfLost() async {
        guard isOpen, !isPeerConnected, let moved = await link?.lookUpPeerAgain(),
              let output = session?.movePeer(to: moved, now: .now) else { return }
        aurpLogger.info("AURP peer \(peerHost) has another address now")
        await apply(output)
    }

    public func close() async {
        openGeneration &+= 1
        isOpening = false
        let wasOpen = isOpen
        let activeLink = link
        // AIR 3.0.1 CODE:3 (0x3b74): Router-Down (errorCode = -1 normalClose) on every open connection.
        let farewells = session?.shutdown() ?? []

        // Transition actor state synchronously BEFORE awaiting best-effort Router-Down sends so
        // concurrent `close()` calls never double-send Router-Down or double-close `activeLink`.
        isOpen = false
        session = nil
        link = nil

        if let ow = openWaiter {
            openWaiter = nil
            ow.resume(throwing: AURPError.notOpen)
        }
        if let rw = routesWaiter {
            routesWaiter = nil
            rw.resume()
        }
        if let zw = zonesWaiter {
            zonesWaiter = nil
            zw.resume()
        }
        received.reset()

        timer.cancel()
        peerLookup?.cancel()
        peerLookup = nil
        rxTask?.cancel()
        rxTask = nil
        rxContinuation?.finish()
        rxContinuation = nil

        if wasOpen, let activeLink {
            for packet in farewells {
                try? await activeLink.send(packet.encode())
            }
        }

        if let activeLink {
            await activeLink.close()
        }
    }

    public func setLocalAddress(network: UInt16, node: UInt8) async throws {
        guard isOpen else { throw AURPError.notOpen }
        localAddress = AppleTalkAddress(network: network, node: node, socket: 0)
    }

    public func sendDDP(
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payload: Data
    ) async throws {
        guard isOpen else { throw AURPError.notOpen }

        // 1. Local virtual router interception for ZIP GetNetInfo (DDP type 6, socket 6)
        if protocolType == ZIPConstants.ddpProtocolType,
           destination.socket == ZIPConstants.socket,
           !payload.isEmpty,
           payload[payload.startIndex] == ZIPConstants.getNetInfoRequest {
            synthesizeGetNetInfoReply(toSocket: sourceSocket, request: payload)
            return
        }

        // 2. Local virtual router interception for RTMP Request (DDP type 5, socket 1)
        if protocolType == RTMPConstants.requestProtocolType,
           destination.socket == RTMPConstants.socket {
            synthesizeRTMPResponse(toSocket: sourceSocket)
            return
        }

        // 3. Local virtual router interception for ZIP ATP queries (GetMyZone / GetZoneList / GetLocalZones)
        if protocolType == DDPConstants.protocolATP,
           destination.socket == ZIPConstants.socket,
           destination.network == localAddress.network,
           destination.node == AURPConstants.virtualRouterNode,
           payload.count >= 8 {
            synthesizeZIPATPReply(toSocket: sourceSocket, request: payload)
            return
        }

        // 4. NBP BrRq -> AURP-tunneled NBP FwdReq (function 4) to remote networks in the target zone
        if protocolType == DDPConstants.protocolNBP,
           destination.socket == NBPConstants.nisSocket,
           payload.count >= 2,
           (payload[payload.startIndex] >> 4) == NBPConstants.brRq {
            try await forwardNBPBroadcastRequest(payload: payload, sourceSocket: sourceSocket)
            return
        }

        // 5. All other DDP packets -> encapsulate in Long DDP (hopCount = 1) + AURP packetType 2
        let src = AppleTalkAddress(network: localAddress.network, node: localAddress.node, socket: sourceSocket)
        let ddpBytes = DDPHelper.buildLongHeader(
            destination: destination,
            source: src,
            protocolType: protocolType,
            payload: payload,
            hopCount: 1
        )
        let packet = AURPPacket.appleTalkDDP(
            destinationDI: session?.peerDI ?? peerDI,
            sourceDI: session?.localDI ?? localDI,
            ddpBytes: ddpBytes
        )
        try await sendWire(packet.encode())
        if let trackedInterface {
            AppleTalkInterfaceTrafficRegistry.shared.recordTx(
                interface: trackedInterface,
                destinationNetwork: destination.network,
                destinationNode: destination.node
            )
        }
    }

    /// Read the next incoming DDP datagram, waiting up to ~20ms if none is queued.
    public func readDDP() async throws -> AppleTalkDatagram? {
        guard isOpen else { throw AURPError.notOpen }
        guard let datagram = await received.popForService() else { return nil }
        recordTrafficRx(datagram)
        return datagram
    }

    private var trackedInterface: String?

    private func recordTrafficRx(_ datagram: AppleTalkDatagram) {
        if let trackedInterface {
            AppleTalkInterfaceTrafficRegistry.shared.recordRx(
                interface: trackedInterface,
                sourceNetwork: datagram.sourceNet,
                sourceNode: datagram.sourceNode
            )
        }
    }

    // MARK: - Sender-Side Push Helpers (RI-Upd / Tickle)

    /// Send an `RI-Upd` packet on the active sender connection (for dynamic topology updates & tests).
    /// It is repeated until the peer acknowledges it.
    public func pushRouteUpdate(_ events: [AURPEventTuple]) async throws {
        guard isOpen, let output = session?.push(events, now: .now) else { return }
        await apply(output)
    }

    /// Send a `Tickle` keepalive immediately on the receiver connection.
    public func sendTickleNow() async throws {
        guard isOpen, let output = session?.tickle() else { return }
        await apply(output)
    }

    // MARK: - RFC 1504 Handshake

    /// Open the receiver connection and wait for the peer's initial routes and zones.
    /// ``AURPPeerSession`` sends and repeats the requests; this only bounds the waiting.
    private func performHandshake() async throws {
        guard let output = session?.start(now: .now) else { throw AURPError.notOpen }
        await apply(output)

        // Step 1: Open-Req -> Open-Rsp
        if let openRejection {
            throw AURPError.peerRejected(openRejection)
        }
        if !isPeerConnected {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                self.openWaiter = cont
                Task { [weak self, handshakeTimeout] in
                    try? await Task.sleep(for: handshakeTimeout)
                    await self?.failOpenIfPending()
                }
            }
        }

        // Step 2: RI-Req -> RI-Rsp*
        if session?.initialRoutesComplete == false {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                self.routesWaiter = cont
                Task { [weak self, handshakeTimeout] in
                    try? await Task.sleep(for: handshakeTimeout)
                    await self?.finishRoutesWait()
                }
            }
        }

        await chooseFreeNetwork()

        // Step 3: a short window for the ZI-Rsp and GDZL-Rsp replies. It is well within the last-heard
        // timeout, so a peer that answers neither still counts as connected when this returns.
        if session?.isZoneDiscoveryComplete == false {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                self.zonesWaiter = cont
                Task { [weak self, lastHeardTimeout] in
                    try? await Task.sleep(for: min(.milliseconds(350), lastHeardTimeout / 4))
                    await self?.finishZonesWait()
                }
            }
        }
    }

    /// Takes another network number if a network behind the peer has this one. The networks of other tunnels are
    /// not always in the peer's table, as a router need not connect its tunnels with each other. Two of them rarely
    /// choose the same number.
    private func chooseFreeNetwork() async {
        func isTaken(_ network: UInt16) -> Bool {
            session?.routes.values.contains { $0.rangeStart <= network && network <= $0.rangeEnd } == true
        }
        let old = localAddress.network
        guard choosesNetwork, isTaken(old) else { return }
        // A table that leaves no number free is broken, and no number would work then.
        guard let free = (0..<1000).lazy.map({ _ in UInt16.random(in: AURPConstants.localNetworks) })
            .first(where: { !isTaken($0) }) else { return }
        let oldRoutes = exportedRoutes
        localAddress = AppleTalkAddress(network: free, node: localAddress.node, socket: 0)
        let events = oldRoutes.map { AURPEventTuple(eventCode: .netDeleted, route: $0) }
            + exportedRoutes.map { AURPEventTuple(eventCode: .netAdded, route: $0) }
        // Does nothing when the peer has not asked for our table yet.
        if configuredRoutes == nil, let output = session?.push(events, now: .now) { await apply(output) }
    }

    private func failOpenIfPending() {
        if let ow = openWaiter {
            openWaiter = nil
            ow.resume(throwing: AURPError.handshakeTimeout("\(peerHost):\(peerPort)"))
        }
    }

    private func finishRoutesWait() {
        if let rw = routesWaiter {
            routesWaiter = nil
            rw.resume()
        }
    }

    private func finishZonesWait() {
        if let zw = zonesWaiter {
            zonesWaiter = nil
            zw.resume()
        }
    }

    // MARK: - Session Driving

    /// Transmit what the session produced, act on its events and re-arm its timer.
    private func apply(_ output: AURPPeerSession.Output) async {
        for packet in output.packets {
            try? await sendWire(packet.encode())
        }
        for event in output.events {
            switch event {
            case .receiverOpened:
                if let ow = openWaiter {
                    openWaiter = nil
                    ow.resume()
                }
            case .receiverRejected(let code):
                openRejection = code
                if let ow = openWaiter {
                    openWaiter = nil
                    ow.resume(throwing: AURPError.peerRejected(code))
                }
            case .routesSynced:
                finishRoutesWait()
            case .routesChanged, .zonesChanged:
                break
            case .tickleAcked:
                tickleAckCount += 1
            case .receiverLost:
                aurpLogger.warning("AURP connection to \(peerHost):\(peerPort) lost; its routes were removed")
            case .peerReleased:
                await link?.releaseLearnedPeer()
            }
        }
        if session?.isZoneDiscoveryComplete == true {
            finishZonesWait()
        }
        armTimer()
    }

    /// Arrange for the session's next deadline.
    private func armTimer() {
        timer.arm(for: isOpen ? session?.nextDeadline : nil) { [weak self] in
            await self?.timerFired()
        }
    }

    private func timerFired() async {
        timer.fired()
        guard isOpen, let output = session?.tick(now: .now) else { return }
        await apply(output)
    }

    // MARK: - Incoming Packet Dispatch

    private func handleIncomingPacket(_ raw: Data) async {
        guard isOpen, let packet = AURPPacket.decode(raw) else { return }
        session?.adoptPeerIdentifier(from: packet)

        switch packet.body {
        case .appleTalkDDP:
            guard let datagram = AURPPeerSession.decodeTunneledDDP(packet) else { return }
            await handleIncomingDDP(datagram)

        case .routing(let header, let command):
            let exports = AURPPeerSession.Exports(routes: exportedRoutes, zones: exportedZones)
            if let output = session?.receive(header: header, command: command, exports: exports, now: .now) {
                await apply(output)
            }
        }
    }

    private func handleIncomingDDP(_ parsed: DDPDatagram) async {
        let datagram = AppleTalkDatagram(
            sourceNet: parsed.source.network,
            sourceNode: parsed.source.node,
            sourceSocket: parsed.source.socket,
            destinationNet: parsed.destination.network,
            destinationNode: parsed.destination.node,
            destinationSocket: parsed.destination.socket,
            protocolType: parsed.protocolType,
            payload: parsed.payload
        )
        if autoRespondToAEP,
           let reply = AEPResponder.makeReply(for: datagram, localAddress: localAddress) {
            try? await sendDDP(
                destination: reply.destination,
                sourceSocket: reply.sourceSocket,
                protocolType: reply.protocolType,
                payload: reply.payload
            )
            return
        }
        enqueueDatagram(datagram)
    }

    // MARK: - Local Virtual Router Synthesis (ZIP / RTMP / NBP BrRq -> FwdReq)

    private func synthesizeGetNetInfoReply(toSocket dstSocket: UInt8, request: Data) {
        var requestedZone = ""
        if request.count >= 7 {
            let base = request.startIndex
            let len = Int(request[base + 6])
            if 7 + len <= request.count {
                requestedZone = AppleTalkNameCodec.decode(request[(base + 7)..<(base + 7 + len)])
            }
        }
        let zones = learnedZones()
        let defaultZone = zones.first ?? "*"
        let validRequested = !requestedZone.isEmpty && zones.contains {
            AppleTalkNameCodec.equalsCaseInsensitive($0, requestedZone)
        }
        var flags: UInt8 = ZIPConstants.flagUseBroadcast
        if !validRequested {
            flags |= ZIPConstants.flagZoneInvalid
        }
        if zones.count <= 1 {
            flags |= ZIPConstants.flagOnlyOneZone
        }
        let reply = ZIPBuilder.getNetInfoReply(
            flags: flags,
            networkRange: AppleTalkNetworkRange(start: localAddress.network, end: localAddress.network),
            requestedZoneName: requestedZone,
            multicastAddress: [],
            defaultZoneName: validRequested ? nil : defaultZone
        )
        enqueueDatagram(AppleTalkDatagram(
            sourceNet: localAddress.network,
            sourceNode: AURPConstants.virtualRouterNode,
            sourceSocket: ZIPConstants.socket,
            destinationNet: localAddress.network,
            destinationNode: localAddress.node,
            destinationSocket: dstSocket,
            protocolType: ZIPConstants.ddpProtocolType,
            payload: reply
        ))
    }

    private func synthesizeRTMPResponse(toSocket dstSocket: UInt8) {
        let reply = RTMPBuilder.extendedResponsePacket(
            routerNet: localAddress.network,
            routerNode: AURPConstants.virtualRouterNode,
            rangeStart: localAddress.network,
            rangeEnd: localAddress.network
        )
        enqueueDatagram(AppleTalkDatagram(
            sourceNet: localAddress.network,
            sourceNode: AURPConstants.virtualRouterNode,
            sourceSocket: RTMPConstants.socket,
            destinationNet: localAddress.network,
            destinationNode: localAddress.node,
            destinationSocket: dstSocket,
            protocolType: RTMPConstants.dataProtocolType,
            payload: reply
        ))
    }

    private func synthesizeZIPATPReply(toSocket dstSocket: UInt8, request: Data) {
        let base = request.startIndex
        let tid = (UInt16(request[base + 2]) << 8) | UInt16(request[base + 3])
        let function = request[base + 4]
        let startIndex = Int((UInt16(request[base + 6]) << 8) | UInt16(request[base + 7]))

        let allZones = learnedZones()
        let replyZones: [String]
        let isLast: Bool

        switch function {
        case ZIPConstants.atpGetMyZone:
            replyZones = allZones.first.map { [$0] } ?? []
            isLast = true
        case ZIPConstants.atpGetZoneList, ZIPConstants.atpGetLocalZones:
            let zeroBased = max(0, startIndex - 1)
            if zeroBased >= allZones.count {
                replyZones = []
                isLast = true
            } else {
                // Fit safely inside a single 578-byte ATP packet
                var batch: [String] = []
                var byteTotal = 0
                for z in allZones[zeroBased...] {
                    let encodedLen = 1 + AppleTalkNameCodec.encode(z).count
                    if byteTotal + encodedLen > 520 && !batch.isEmpty { break }
                    batch.append(z)
                    byteTotal += encodedLen
                }
                replyZones = batch
                isLast = (zeroBased + batch.count) >= allZones.count
            }
        default:
            return
        }

        let payload = ZIPBuilder.atpQueryReplyPacket(
            transactionID: tid,
            isLastPacket: isLast,
            zones: replyZones
        )
        enqueueDatagram(AppleTalkDatagram(
            sourceNet: localAddress.network,
            sourceNode: AURPConstants.virtualRouterNode,
            sourceSocket: ZIPConstants.socket,
            destinationNet: localAddress.network,
            destinationNode: localAddress.node,
            destinationSocket: dstSocket,
            protocolType: DDPConstants.protocolATP,
            payload: payload
        ))
    }

    /// Translate an NBP `BrRq` (function 1) into AURP-tunneled NBP `FwdReq` (function 4)
    /// packets addressed to `(remoteNet, 0x00, socket 2)` for every learned network in that zone.
    private func forwardNBPBroadcastRequest(payload: Data, sourceSocket: UInt8) async throws {
        guard payload.count >= 8 else { return }
        let base = payload.startIndex
        let tupleCount = payload[base] & 0x0F
        guard tupleCount >= 1 else { return }

        // Parse zone string from the single-tuple BrRq payload
        var offset = 2 + 5 // 2B header + 5B tuple address/enum
        guard offset < payload.count else { return }
        let objLen = Int(payload[base + offset])
        offset += 1 + objLen
        guard offset < payload.count else { return }
        let typeLen = Int(payload[base + offset])
        offset += 1 + typeLen
        guard offset < payload.count else { return }
        let zoneLen = Int(payload[base + offset])
        offset += 1
        guard offset + zoneLen <= payload.count else { return }
        let zone = AppleTalkNameCodec.decode(payload[(base + offset)..<(base + offset + zoneLen)])

        // Convert function nibble from BrRq (1) to FwdReq (4)
        var fwdPayload = payload
        fwdPayload[fwdPayload.startIndex] = (NBPConstants.fwdReq << 4) | tupleCount

        let targets = networks(inZone: zone)
        let src = AppleTalkAddress(network: localAddress.network, node: localAddress.node, socket: sourceSocket)

        for route in targets {
            let dest = AppleTalkAddress(network: route.rangeStart, node: 0x00, socket: NBPConstants.nisSocket)
            let ddp = DDPHelper.buildLongHeader(
                destination: dest,
                source: src,
                protocolType: DDPConstants.protocolNBP,
                payload: fwdPayload,
                hopCount: 1
            )
            let packet = AURPPacket.appleTalkDDP(
                destinationDI: session?.peerDI ?? peerDI,
                sourceDI: session?.localDI ?? localDI,
                ddpBytes: ddp
            )
            try await sendWire(packet.encode())
        }
    }

    // MARK: - Helpers

    private func enqueueDatagram(_ datagram: AppleTalkDatagram) {
        received.push(datagram)
    }

    private func sendWire(_ data: Data) async throws {
        guard let link else { throw AURPError.notOpen }
        try await link.send(data)
    }
}
