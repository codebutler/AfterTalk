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

public enum AURPError: Error, CustomStringConvertible, Sendable {
    case socketFailed(operation: String, errno: Int32)
    case resolutionFailed(String)
    case handshakeTimeout(String)
    case peerRejected(Int16)
    case notOpen
    case wireLinkUnavailable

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
}

public extension AURPWireLink {
    /// Links with a fixed peer have nothing to forget.
    func releaseLearnedPeer() async {}
}

/// Pluggable default UDP wire link registry so platforms without POSIX sockets (such as browser
/// WASI using `WASIVNetUDPSocket`) can register their default UDP link factory once at startup.
public enum AURPWireLinkRegistry {
    public typealias Factory = @Sendable (_ peerHost: String, _ peerPort: UInt16, _ localPort: UInt16) -> any AURPWireLink

    private final class Storage: @unchecked Sendable {
        let lock = FrameDeviceLock()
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
    public static func makeDefault(
        peerHost: String,
        peerPort: UInt16 = AURPConstants.defaultPort,
        localPort: UInt16 = AURPConstants.defaultPort
    ) throws -> any AURPWireLink {
        if let factory = storage.lock.withLock({ storage.customFactory }) {
            return factory(peerHost, peerPort, localPort)
        }
        #if !os(WASI)
        return AURPUDPWireLink(peerHost: peerHost, peerPort: peerPort, localPort: localPort)
        #else
        throw AURPError.wireLinkUnavailable
        #endif
    }
}

/// Deterministic in-memory bidirectional link pair for two-peer RFC 1504 testing.
public final class AURPLoopbackWireLink: AURPWireLink, @unchecked Sendable {
    private let lock = FrameDeviceLock()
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
/// Real POSIX UDP IPv4 socket for RFC 1504 AURP over port 387 (macOS & Linux).
public final class AURPUDPWireLink: AURPWireLink, @unchecked Sendable {
    private let peerHost: String
    private let peerPort: UInt16
    private let localPort: UInt16

    private let lock = NSLock()
    private var fd: Int32 = -1
    private var peerAddr = sockaddr_in()
    /// `true` while no peer is configured and none has introduced itself yet.
    private var awaitsPeer = false
    private var readSource: (any DispatchSourceRead)?
    private let readQueue = DispatchQueue(label: "com.codebutler.aftertalk.aurp.rx", qos: .userInitiated)

    public init(peerHost: String, peerPort: UInt16 = AURPConstants.defaultPort, localPort: UInt16 = AURPConstants.defaultPort) {
        self.peerHost = peerHost
        self.peerPort = peerPort
        self.localPort = localPort
    }

    deinit {
        let (sockFD, source) = lock.withLock { () -> (Int32, (any DispatchSourceRead)?) in
            let f = fd
            let s = readSource
            fd = -1
            readSource = nil
            return (f, s)
        }
        if let source {
            source.cancel()
        } else if sockFD >= 0 {
            #if canImport(Darwin)
            Darwin.close(sockFD)
            #elseif canImport(Glibc)
            Glibc.close(sockFD)
            #endif
        }
    }

    public func open(onPacket: @escaping @Sendable (Data) -> Void) async throws -> (
        localDI: AURPDomainIdentifier,
        peerDI: AURPDomainIdentifier
    ) {
        let isWildcardPassive = AURPConstants.isWildcardPeer(peerHost)
        let resolvedPeerIP: in_addr
        let peerDI: AURPDomainIdentifier
        if isWildcardPassive {
            resolvedPeerIP = in_addr(s_addr: 0)
            peerDI = .null
        } else {
            resolvedPeerIP = try await Self.resolveIPv4Async(host: peerHost)
            peerDI = Self.domainIdentifier(from: resolvedPeerIP)
        }

        #if canImport(Darwin)
        let sockFD = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        #elseif canImport(Glibc)
        let sockFD = Glibc.socket(AF_INET, Int32(SOCK_DGRAM.rawValue), Int32(IPPROTO_UDP))
        #endif
        guard sockFD >= 0 else {
            throw AURPError.socketFailed(operation: "socket", errno: errno)
        }

        do {
            // Only enable SO_REUSEADDR when binding an explicit static port (e.g. AURP
            // well-known UDP 387 per AppleTalk Update-Based Routing Protocol Spec); keep it
            // disabled for ephemeral `port == 0` so Linux `udp_lib_get_port()` guarantees
            // exclusive port ownership across concurrent UDP sockets.
            // Do NOT set SO_REUSEPORT on unicast UDP 387: setting it prevents EADDRINUSE
            // fallback to an ephemeral port and causes the kernel to hash peer replies across
            // competing sockets (which drop each other's packets on IP mismatch).
            if localPort != 0 {
                var reuse: Int32 = 1
                _ = unsafe setsockopt(sockFD, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
            }

            // Bind requested local port (default 387); if unprivileged bind on 387 fails with
            // EACCES/EPERM/EADDRINUSE, clear reuse options and fall back to an exclusively owned
            // ephemeral port so userspace peering works without risking Linux port collisions.
            if !Self.bindSocket(sockFD, port: localPort) {
                let firstErr = errno
                if localPort == AURPConstants.defaultPort && (firstErr == EACCES || firstErr == EPERM || firstErr == EADDRINUSE) {
                    aurpLogger.info("AURP bind on UDP \(localPort) unavailable (errno \(firstErr)); falling back to ephemeral port")
                    var zero: Int32 = 0
                    _ = unsafe setsockopt(sockFD, SOL_SOCKET, SO_REUSEADDR, &zero, socklen_t(MemoryLayout<Int32>.size))
                    _ = unsafe setsockopt(sockFD, SOL_SOCKET, SO_REUSEPORT, &zero, socklen_t(MemoryLayout<Int32>.size))
                    guard Self.bindSocket(sockFD, port: 0) else {
                        throw AURPError.socketFailed(operation: "bind", errno: errno)
                    }
                } else {
                    throw AURPError.socketFailed(operation: "bind(\(localPort))", errno: firstErr)
                }
            }

            let flags = fcntl(sockFD, F_GETFL, 0)
            guard flags >= 0, fcntl(sockFD, F_SETFL, flags | O_NONBLOCK) == 0 else {
                throw AURPError.socketFailed(operation: "fcntl(O_NONBLOCK)", errno: errno)
            }

            var dest = sockaddr_in()
            #if canImport(Darwin)
            dest.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            #endif
            dest.sin_family = sa_family_t(AF_INET)
            dest.sin_port = peerPort.bigEndian
            dest.sin_addr = resolvedPeerIP

            let localIP = Self.discoverOutboundIPv4(for: dest) ?? in_addr(s_addr: UInt32(0x7F00_0001).bigEndian)
            let localDI = Self.domainIdentifier(from: localIP)

            let expectedPeerAddr = resolvedPeerIP.s_addr
            let source = DispatchSource.makeReadSource(fileDescriptor: sockFD, queue: readQueue)
            source.setEventHandler { [weak self] in
                var buf = [UInt8](repeating: 0, count: 4096)
                while true {
                    var sender = sockaddr_in()
                    var senderLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                    let received = unsafe withMutableByteBuffer(&buf) { raw -> Int in
                        guard let base = raw.baseAddress else { return -1 }
                        return unsafe withMutableSockAddr(&sender) { sa in
                            #if canImport(Darwin)
                            return unsafe Darwin.recvfrom(sockFD, base, raw.count, 0, sa, &senderLen)
                            #elseif canImport(Glibc)
                            return unsafe Glibc.recvfrom(sockFD, base, raw.count, 0, sa, &senderLen)
                            #endif
                        }
                    }
                    if received > 0 {
                        // Accept packets from our configured peer IP, or from the one peer that
                        // introduced itself when none is configured.
                        if expectedPeerAddr == 0 {
                            let data = Data(buf.prefix(received))
                            if self?.acceptsWildcardPacket(data, from: sender) == true {
                                onPacket(data)
                            }
                        } else if sender.sin_addr.s_addr == expectedPeerAddr {
                            onPacket(Data(buf.prefix(received)))
                        }
                    } else if received == 0 {
                        // Zero-byte UDP datagram: discard and keep draining.
                        continue
                    } else {
                        let err = errno
                        if err == EINTR { continue }
                        break
                    }
                }
            }
            source.setCancelHandler {
                #if canImport(Darwin)
                Darwin.close(sockFD)
                #elseif canImport(Glibc)
                Glibc.close(sockFD)
                #endif
            }

            lock.withLock {
                self.fd = sockFD
                self.peerAddr = dest
                self.awaitsPeer = isWildcardPassive
                self.readSource = source
            }
            source.resume()
            return (localDI, peerDI)
        } catch {
            #if canImport(Darwin)
            Darwin.close(sockFD)
            #elseif canImport(Glibc)
            Glibc.close(sockFD)
            #endif
            throw error
        }
    }

    /// Decides whether to accept a packet when no peer is configured.
    ///
    /// AURP has no authentication, so a sender must not be able to redirect the tunnel with an
    /// arbitrary datagram. Only a valid `Open-Req` (AIR 3.0.1 `CODE:3` `0x4ed0`) introduces a
    /// peer; from then on only its address and port are accepted until ``releaseLearnedPeer()``.
    private func acceptsWildcardPacket(_ data: Data, from sender: sockaddr_in) -> Bool {
        lock.withLock {
            if !awaitsPeer {
                return sender.sin_addr.s_addr == peerAddr.sin_addr.s_addr && sender.sin_port == peerAddr.sin_port
            }
            guard let packet = AURPPacket.decode(data), AURPPeerSession.isValidOpenRequest(packet) else {
                return false
            }
            peerAddr = sender
            awaitsPeer = false
            return true
        }
    }

    public func releaseLearnedPeer() async {
        guard AURPConstants.isWildcardPeer(peerHost) else { return }
        lock.withLock {
            awaitsPeer = true
        }
    }

    public func send(_ data: Data) async throws {
        let (sockFD, dest, hasPeer) = lock.withLock { (fd, peerAddr, !awaitsPeer) }
        guard sockFD >= 0 else { throw AURPError.notOpen }
        // Without a peer there is no destination; sending to 0.0.0.0 would reach this host.
        guard hasPeer else { return }
        var target = dest
        while true {
            let sent = unsafe data.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                return unsafe withSockAddr(&target) { sa in
                    #if canImport(Darwin)
                    return unsafe Darwin.sendto(sockFD, base, raw.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                    #elseif canImport(Glibc)
                    return unsafe Glibc.sendto(sockFD, base, raw.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                    #endif
                }
            }
            if sent >= 0 { return }
            let err = errno
            if err == EINTR { continue }
            // Transient UDP send buffer exhaustion on non-blocking socket: drop gracefully like Ethernet/UDP.
            if err == EAGAIN || err == EWOULDBLOCK || err == ENOBUFS { return }
            throw AURPError.socketFailed(operation: "sendto", errno: err)
        }
    }

    public func close() async {
        let src = lock.withLock { () -> (any DispatchSourceRead)? in
            let s = readSource
            readSource = nil
            fd = -1
            return s
        }
        src?.cancel()
    }

    private static func bindSocket(_ sockFD: Int32, port: UInt16) -> Bool {
        var addr = sockaddr_in()
        #if canImport(Darwin)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: in_addr_t(INADDR_ANY).bigEndian)
        return unsafe withSockAddr(&addr) { sa -> Bool in
            #if canImport(Darwin)
            return unsafe Darwin.bind(sockFD, sa, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            #elseif canImport(Glibc)
            return unsafe Glibc.bind(sockFD, sa, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            #endif
        }
    }

    /// Resolves `host` to an IPv4 address without blocking Swift's cooperative thread pool:
    /// IPv4 dotted-quad literals parse inline via `inet_pton`, while hostnames dispatch
    /// blocking `getaddrinfo(3)` onto a non-cooperative GCD queue.
    private static func resolveIPv4Async(host: String) async throws -> in_addr {
        var direct = in_addr()
        if unsafe inet_pton(AF_INET, host, &direct) == 1 {
            return direct
        }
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

    private static func resolveIPv4(host: String) throws -> in_addr {
        var direct = in_addr()
        if unsafe inet_pton(AF_INET, host, &direct) == 1 {
            return direct
        }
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
    private var exportedRoutes: [AURPRouteTuple]
    private var exportedZones: [UInt16: [String]]

    /// Both RFC 1504 connections with the peer, their timers, and the routes and zones it sent.
    private var session: AURPPeerSession?
    /// Error code from a refused `Open-Req`, for a caller still waiting to be connected.
    private var openRejection: Int16?
    private var tickleAckCount: Int = 0

    // Lifecycle & async coordination
    private var isOpen = false
    private var rxTask: Task<Void, Never>?
    private var timerTask: Task<Void, Never>?
    private var timerDeadline: ContinuousClock.Instant?
    private var rxContinuation: AsyncStream<Data>.Continuation?

    private var openWaiter: CheckedContinuation<Void, any Error>?
    private var routesWaiter: CheckedContinuation<Void, Never>?
    private var zonesWaiter: CheckedContinuation<Void, Never>?

    // Incoming DDP datagrams queued for `readDDP()`
    private var pendingDatagrams: [AppleTalkDatagram] = []
    private var readWaiter: CheckedContinuation<AppleTalkDatagram?, Never>?
    private var readWaiterGen: UInt64 = 0

    /// Initialize an RFC 1504 / `AIR 3.0.1` AURP tunnel service.
    ///
    /// Default timers and buffer limits match `Apple Internet Router 3.0.1` `'UCns':0`
    /// (`InitTunnel` `CODE:3:0x3666`): `tickleInterval = 30 s`, `lastHeardTimeout = 90 s`,
    /// `riReqMaxRetries = 3`, `riReqRetryInterval = 2 s`, `maxPacketSize = 1024 B`.
    public init(
        peerHost: String,
        peerPort: UInt16 = AURPConstants.defaultPort,
        localPort: UInt16 = AURPConstants.defaultPort,
        localNetwork: UInt16 = AURPConstants.defaultLocalNetwork,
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
        link: (any AURPWireLink)? = nil
    ) {
        self.peerHost = peerHost
        self.peerPort = peerPort
        self.localPort = localPort
        self.localAddress = AppleTalkAddress(network: localNetwork, node: localNode, socket: 0)
        self.exportedRoutes = exportedRoutes ?? [
            AURPRouteTuple(rangeStart: localNetwork, rangeEnd: localNetwork, isExtended: true, distance: 1)
        ]
        self.exportedZones = exportedZones ?? [localNetwork: ["AfterTalk"]]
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
        self.exportedZones = zones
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
        let normalized = AURPConstants.trimWhitespace(zone)
        if normalized.isEmpty || normalized == "*" {
            return learnedRoutes()
        }
        var matched: [AURPRouteTuple] = []
        for (net, zones) in session?.zones ?? [:] {
            if zones.contains(where: { AppleTalkNameCodec.equalsCaseInsensitive($0, normalized) }) {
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
        if let dw = readWaiter {
            readWaiter = nil
            dw.resume(returning: nil)
        }

        timerTask?.cancel()
        timerTask = nil
        timerDeadline = nil
        rxTask?.cancel()
        rxTask = nil
        rxContinuation?.finish()
        rxContinuation = nil
        pendingDatagrams.removeAll()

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
            sourceDI: localDI,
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

    public func sendDDPBatch(
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payloads: [Data]
    ) async throws {
        for payload in payloads {
            try await sendDDP(
                destination: destination,
                sourceSocket: sourceSocket,
                protocolType: protocolType,
                payload: payload
            )
        }
    }

    public func readDDP() async throws -> AppleTalkDatagram? {
        guard isOpen else { throw AURPError.notOpen }
        if !pendingDatagrams.isEmpty {
            let d = pendingDatagrams.removeFirst()
            recordTrafficRx(d)
            return d
        }

        readWaiterGen &+= 1
        let gen = readWaiterGen
        let received = await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<AppleTalkDatagram?, Never>) in
                if !self.isOpen {
                    cont.resume(returning: nil)
                    return
                }
                if !self.pendingDatagrams.isEmpty {
                    cont.resume(returning: self.pendingDatagrams.removeFirst())
                    return
                }
                // Only one reader can wait; a second one ends the first's wait early.
                self.readWaiter?.resume(returning: nil)
                self.readWaiter = cont
                Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(20))
                    await self?.expireReadWaiter(generation: gen)
                }
            }
        } onCancel: {
            Task { await self.expireReadWaiter(generation: gen) }
        }
        if let received {
            recordTrafficRx(received)
        }
        return received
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

    /// Arrange for the session's next deadline (retransmission, `Tickle`, `LastHeard`, reopen).
    private func armTimer() {
        guard isOpen, let deadline = session?.nextDeadline else {
            timerTask?.cancel()
            timerTask = nil
            timerDeadline = nil
            return
        }
        // An earlier wake-up is harmless: it finds nothing due and re-arms.
        if let timerDeadline, timerDeadline <= deadline { return }
        timerTask?.cancel()
        timerDeadline = deadline
        timerTask = Task { [weak self] in
            try? await Task.sleep(for: max(.zero, deadline - .now))
            guard !Task.isCancelled else { return }
            await self?.timerFired()
        }
    }

    private func timerFired() async {
        timerDeadline = nil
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
                sourceDI: localDI,
                ddpBytes: ddp
            )
            try await sendWire(packet.encode())
        }
    }

    // MARK: - Helpers

    private func enqueueDatagram(_ datagram: AppleTalkDatagram) {
        if let rw = readWaiter {
            readWaiter = nil
            rw.resume(returning: datagram)
        } else if pendingDatagrams.count < 1024 {
            pendingDatagrams.append(datagram)
        }
    }

    private func expireReadWaiter(generation: UInt64) {
        guard generation == readWaiterGen else { return }
        if let rw = readWaiter {
            readWaiter = nil
            rw.resume(returning: nil)
        }
    }

    private func sendWire(_ data: Data) async throws {
        guard let link else { throw AURPError.notOpen }
        try await link.send(data)
    }
}
