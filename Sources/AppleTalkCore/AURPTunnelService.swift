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
        let trimmedHost = peerHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isWildcardPassive = trimmedHost.isEmpty || trimmedHost == "*" || trimmedHost == "0.0.0.0" || trimmedHost == "listen"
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
                        // Accept packets from our configured peer IP (or learn LAN sender in passive wildcard mode)
                        if expectedPeerAddr == 0 {
                            self?.lock.withLock {
                                self?.peerAddr = sender
                            }
                            onPacket(Data(buf.prefix(received)))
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

    public func send(_ data: Data) async throws {
        let (sockFD, dest) = lock.withLock { (fd, peerAddr) }
        guard sockFD >= 0 else { throw AURPError.notOpen }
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

    // Receiver connection state (us <- peer)
    private var receiverConnID: UInt16 = 0
    private var expectedRecvSeq: UInt16 = 1
    private var receiverOpen = false
    private var initialRoutesComplete = false
    private var peerUpdateRateSeconds: Int = 30
    private var lastHeardFromPeer: ContinuousClock.Instant = .now
    private var tickleAckCount: Int = 0

    // Sender connection state (us -> peer)
    private var senderConnID: UInt16?
    private var nextSendSeq: UInt16 = 1
    /// Networks included in the most recent `RI-Rsp` / `RI-Upd` sent on `senderConnID`
    /// so `RI-Ack (SZI)` pushes zones for the acknowledged routes (`AIR 3.0.1` `CODE:3` `0x48aa`).
    private var lastSentRouteNetworks: [UInt16] = []

    // Learned remote routing & zone tables
    private var remoteRoutes: [UInt16: AURPRouteTuple] = [:] // keyed by rangeStart
    private var zonesByNetwork: [UInt16: [String]] = [:]
    /// Total expected zone count per network when receiving multi-packet `ZI-Rsp` subcode 2
    /// (`AIR 3.0.1` `CODE:1` `RTMPOSTEXTZONEFUNC` `0x6f72`).
    private var expectedExtendedZoneCount: [UInt16: Int] = [:]
    private var extraDomainZones: [String] = [] // learned via GDZL-Rsp

    // Lifecycle & async coordination
    private var isOpen = false
    private var rxTask: Task<Void, Never>?
    private var tickleTask: Task<Void, Never>?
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

    public var isPeerConnected: Bool { receiverOpen }
    public var receivedTickleAcks: Int { tickleAckCount }

    public func learnedRoutes() -> [AURPRouteTuple] {
        remoteRoutes.values.sorted { $0.rangeStart < $1.rangeStart }
    }

    public func learnedZones() -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for list in zonesByNetwork.values {
            for z in list where !z.isEmpty {
                let key = z.lowercased()
                if seen.insert(key).inserted { result.append(z) }
            }
        }
        for z in extraDomainZones where !z.isEmpty {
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
        for (net, zones) in zonesByNetwork {
            if zones.contains(where: { AppleTalkNameCodec.equalsCaseInsensitive($0, normalized) }) {
                if let route = remoteRoutes[net] {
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

        let (stream, continuation) = AsyncStream.makeStream(of: Data.self)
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
        self.receiverConnID = UInt16.random(in: 1...UInt16.max)
        self.expectedRecvSeq = 1
        self.receiverOpen = false
        self.initialRoutesComplete = false
        self.lastHeardFromPeer = .now
        self.expectedExtendedZoneCount.removeAll()

        self.rxTask = Task { [weak self] in
            for await raw in stream {
                guard let self else { break }
                await self.handleIncomingPacket(raw)
            }
        }

        do {
            try await performHandshake()
            guard isOpen, openGeneration == gen else {
                throw AURPError.notOpen
            }
            startTickleLoop()
            aurpLogger.info("AURP connected to \(peerHost):\(peerPort) — learned \(remoteRoutes.count) route(s), \(learnedZones().count) zone(s)")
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
        let (stream, continuation) = AsyncStream.makeStream(of: Data.self)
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
        self.rxTask = Task { [weak self] in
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
        let wasReceiverOpen = receiverOpen
        let recvConn = receiverConnID
        let sendConn = senderConnID
        let sendSeq = nextSendSeq
        let activeLink = link

        // Transition actor state synchronously BEFORE awaiting best-effort Router-Down sends so
        // concurrent `close()` calls never double-send Router-Down or double-close `activeLink`.
        isOpen = false
        receiverOpen = false
        senderConnID = nil
        link = nil
        lastSentRouteNetworks.removeAll()
        expectedExtendedZoneCount.removeAll()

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

        tickleTask?.cancel()
        tickleTask = nil
        rxTask?.cancel()
        rxTask = nil
        rxContinuation?.finish()
        rxContinuation = nil
        pendingDatagrams.removeAll()

        // AIR 3.0.1 CODE:3 (0x3b74): send Router-Down (errorCode = -1 normalClose) on active
        // sender connection (with nextSendSeq) AND on active receiver connection (with seq = 0).
        if wasOpen, let activeLink {
            if let sendConn {
                nextSendSeq = AURPHeader.nextSequence(nextSendSeq)
                let senderRD = AURPPacket.routing(
                    destinationDI: peerDI,
                    sourceDI: localDI,
                    connectionID: sendConn,
                    sequenceNumber: sendSeq,
                    flags: [],
                    command: .routerDown(errorCode: AURPErrorCode.normalClose.rawValue)
                ).encode()
                try? await activeLink.send(senderRD)
            }
            if wasReceiverOpen {
                let receiverRD = AURPPacket.routing(
                    destinationDI: peerDI,
                    sourceDI: localDI,
                    connectionID: recvConn,
                    sequenceNumber: 0,
                    flags: [],
                    command: .routerDown(errorCode: AURPErrorCode.normalClose.rawValue)
                ).encode()
                try? await activeLink.send(receiverRD)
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
            destinationDI: peerDI,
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
    public func pushRouteUpdate(_ events: [AURPEventTuple]) async throws {
        guard isOpen, let connID = senderConnID else { return }
        let seq = nextSendSeq
        nextSendSeq = AURPHeader.nextSequence(nextSendSeq)
        let affectedNets = events.compactMap { ev -> UInt16? in
            switch ev.eventCode {
            case .netAdded, .netDistChange, .netZoneChange:
                return ev.route?.rangeStart
            case .null, .netDeleted, .netRouteChange:
                return nil
            }
        }
        if !affectedNets.isEmpty {
            lastSentRouteNetworks = affectedNets
        }
        let upd = AURPPacket.routing(
            destinationDI: peerDI,
            sourceDI: localDI,
            connectionID: connID,
            sequenceNumber: seq,
            flags: [],
            command: .riUpd(events: events)
        )
        try await sendWire(upd.encode())
    }

    /// Send a `Tickle` keepalive immediately on the receiver connection.
    public func sendTickleNow() async throws {
        guard isOpen, receiverOpen else { return }
        let tickle = AURPPacket.routing(
            destinationDI: peerDI,
            sourceDI: localDI,
            connectionID: receiverConnID,
            sequenceNumber: 0,
            flags: [],
            command: .tickle
        )
        try await sendWire(tickle.encode())
    }

    // MARK: - RFC 1504 Handshake & Keepalive

    private func performHandshake() async throws {
        // Step 1: Open-Req -> Open-Rsp
        let openReq = AURPPacket.routing(
            destinationDI: peerDI,
            sourceDI: localDI,
            connectionID: receiverConnID,
            sequenceNumber: 0,
            flags: .allSUI,
            command: .openReq(version: AURPConstants.aurpVersion, options: [])
        ).encode()

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            self.openWaiter = cont
            Task { [weak self] in
                guard let self else { return }
                let deadline = ContinuousClock.now + self.handshakeTimeout
                while !Task.isCancelled && ContinuousClock.now < deadline {
                    let alreadyOpen = await self.receiverOpen
                    let stillOpen = await self.isOpen
                    if alreadyOpen || !stillOpen { break }
                    try? await self.sendWire(openReq)
                    try? await Task.sleep(for: .milliseconds(350))
                }
                await self.failOpenIfPending()
            }
        }

        // Step 2: RI-Req -> RI-Rsp* (+ RI-Ack with SZI) with AIR 3.0.1 UCns:0 retries
        // (default 3 attempts spaced by 2 s, bounded by handshakeTimeout).
        let riReq = AURPPacket.routing(
            destinationDI: peerDI,
            sourceDI: localDI,
            connectionID: receiverConnID,
            sequenceNumber: 0,
            flags: .allSUI,
            command: .riReq
        ).encode()

        let riDeadline = ContinuousClock.now + handshakeTimeout
        for _ in 0..<max(1, riReqMaxRetries) {
            if initialRoutesComplete || !isOpen { break }
            let remaining = riDeadline - ContinuousClock.now
            guard remaining > .zero else { break }
            try await sendWire(riReq)
            let stepWait = minDuration(riReqRetryInterval, remaining)
            await waitForInitialRoutes(timeout: stepWait)
        }

        // Step 3: Request any missing or incomplete zone info via ZI-Req AND query GDZL-Req
        let missingZoneNets = remoteRoutes.keys.filter { !isZoneInfoComplete(for: $0) }.sorted()
        if !missingZoneNets.isEmpty {
            let ziReq = AURPPacket.routing(
                destinationDI: peerDI,
                sourceDI: localDI,
                connectionID: receiverConnID,
                sequenceNumber: 0,
                flags: [],
                command: .ziReq(networks: missingZoneNets)
            ).encode()
            try? await sendWire(ziReq)
        }
        let gdzlReq = AURPPacket.routing(
            destinationDI: peerDI,
            sourceDI: localDI,
            connectionID: receiverConnID,
            sequenceNumber: 0,
            flags: [],
            command: .gdzlReq(startIndex: 1)
        ).encode()
        try? await sendWire(gdzlReq)

        // Allow a short window for ZI-Rsp & GDZL-Rsp replies to arrive
        await waitForZones(timeout: .milliseconds(350))
    }

    private func failOpenIfPending() {
        if let ow = openWaiter {
            openWaiter = nil
            ow.resume(throwing: AURPError.handshakeTimeout("\(peerHost):\(peerPort)"))
        }
    }

    private func waitForInitialRoutes(timeout: Duration) async {
        if initialRoutesComplete { return }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            if self.initialRoutesComplete || !self.isOpen {
                cont.resume()
                return
            }
            self.routesWaiter = cont
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                await self?.finishRoutesWait()
            }
        }
    }

    private func finishRoutesWait() {
        if let rw = routesWaiter {
            routesWaiter = nil
            rw.resume()
        }
    }

    /// Check whether zone information for `network` is complete, accounting for multi-packet
    /// `ZI-Rsp` subcode 2 (`expectedExtendedZoneCount`; `AIR 3.0.1` `CODE:1` `RTMPOSTEXTZONEFUNC` `0x6f72`).
    private func isZoneInfoComplete(for network: UInt16) -> Bool {
        let count = zonesByNetwork[network]?.count ?? 0
        guard count > 0 else { return false }
        if let expected = expectedExtendedZoneCount[network] {
            return count >= expected
        }
        return true
    }

    private func allLearnedRouteZonesComplete() -> Bool {
        !remoteRoutes.isEmpty && remoteRoutes.keys.allSatisfy { isZoneInfoComplete(for: $0) }
    }

    private func waitForZones(timeout: Duration) async {
        if allLearnedRouteZonesComplete() && !extraDomainZones.isEmpty { return }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            self.zonesWaiter = cont
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                await self?.finishZonesWait()
            }
        }
    }

    private func finishZonesWait() {
        if let zw = zonesWaiter {
            zonesWaiter = nil
            zw.resume()
        }
    }

    /// Periodic `Tickle` keepalive & `LastHeard` dead-peer detector per `AIR 3.0.1` `'UCns':0`
    /// (`+0x06 = 90 s` `LastHeard` timeout, `+0x0a = 30 s` `Tickle` interval).
    private func startTickleLoop() {
        tickleTask?.cancel()
        let interval = tickleInterval
        let deadTimeout = lastHeardTimeout
        let sleepStep = minDuration(interval, deadTimeout)
        tickleTask = Task { [weak self] in
            var lastTickleSent = ContinuousClock.now
            while !Task.isCancelled {
                try? await Task.sleep(for: sleepStep)
                guard !Task.isCancelled, let self else { break }
                let (active, connected, timedOut) = await self.checkPeerLiveness(timeout: deadTimeout)
                guard active && connected && !timedOut else { break }
                if ContinuousClock.now - lastTickleSent >= interval {
                    lastTickleSent = ContinuousClock.now
                    try? await self.sendTickleNow()
                }
            }
        }
    }

    /// Verify `lastHeardFromPeer` against `LastHeard` timeout (`AIR 3.0.1` `'UCns':0` `+0x06 = 90 s`);
    /// tears down the receiver connection and clears stale routes/zones if the peer fell silent.
    private func checkPeerLiveness(timeout: Duration) -> (active: Bool, connected: Bool, timedOut: Bool) {
        guard isOpen && receiverOpen else {
            return (isOpen, receiverOpen, false)
        }
        let silent = ContinuousClock.now - lastHeardFromPeer
        if silent >= timeout {
            aurpLogger.warning("AURP peer \(peerHost):\(peerPort) timed out after \(silent) (LastHeard >= \(timeout)); closing receiver state")
            receiverOpen = false
            remoteRoutes.removeAll()
            zonesByNetwork.removeAll()
            expectedExtendedZoneCount.removeAll()
            extraDomainZones.removeAll()
            return (isOpen, false, true)
        }
        return (true, true, false)
    }

    // MARK: - Incoming Packet Dispatch

    private func handleIncomingPacket(_ raw: Data) async {
        guard isOpen, let packet = AURPPacket.decode(raw) else { return }

        // In passive wildcard mode (`peerDI == .null`), adopt the peer's non-null source Domain
        // Identifier so all subsequent replies (`Open-Rsp`, `RI-Rsp`, `ZI-Rsp`, `Tickle-Ack`,
        // tunneled DDP) emit a valid 22-byte IPv4 Domain Header accepted by AIR 3.0.1
        // (`IPTunnel` `atlk:4` @ `0x47a`, `docs/reverse-engineering/09-appletalk-core-aurp.md` §3.1).
        if peerDI == .null && packet.domainHeader.sourceDI != .null {
            peerDI = packet.domainHeader.sourceDI
        }

        switch packet.body {
        case .appleTalkDDP(let ddpBytes):
            await handleIncomingDDP(ddpBytes)

        case .routing(let header, let command):
            await handleIncomingRouting(header: header, command: command)
        }
    }

    private func handleIncomingDDP(_ ddpBytes: Data) async {
        // RFC 1504 p. 66: discard incoming tunneled DDP if hop count is already 15
        guard ddpBytes.count >= DDPConstants.longHeaderSize else { return }
        let base = ddpBytes.startIndex
        let hopCount = (ddpBytes[base] >> 2) & 0x0F
        guard hopCount < 15 else { return }

        // Inside AppleTalk Ch. 4 p. 4-17 & OTLib$ddp (CD20:20, FUN_10003f24): enforce Long DDP
        // (lapType: 2) and drop any datagram whose non-zero ROL16 checksum fails verification.
        guard let parsed = DDPHelper.parse(ddpBytes, lapType: 2),
              DDPHelper.verifyChecksum(parsed) else { return }
        lastHeardFromPeer = .now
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

    private func handleIncomingRouting(header: AURPHeader, command: AURPCommand) async {
        switch command {
        // --- Receiver-side responses from peer ---
        case .openRsp(let rateOrErr, _):
            // AIR 3.0.1 CODE:3 (0x5052): Open-Rsp requires connID == receiverConnID and seq == 0.
            guard header.connectionID == receiverConnID, header.sequenceNumber == 0 else { return }
            lastHeardFromPeer = .now
            if rateOrErr >= 0 {
                receiverOpen = true
                peerUpdateRateSeconds = max(10, Int(rateOrErr) * 10)
                if let ow = openWaiter {
                    openWaiter = nil
                    ow.resume()
                }
            } else {
                if let ow = openWaiter {
                    openWaiter = nil
                    ow.resume(throwing: AURPError.peerRejected(rateOrErr))
                }
            }

        case .riRsp(let routes):
            guard header.connectionID == receiverConnID else { return }
            lastHeardFromPeer = .now
            if header.sequenceNumber == expectedRecvSeq {
                for r in routes {
                    // AIR 3.0.1 CODE:1 RTMPOSTNETFUNC (0x6004..0x60ba): filter unreachable hop >= 15.
                    guard r.distance <= AURPConstants.maxValidHopCount else { continue }
                    remoteRoutes[r.rangeStart] = r
                }
                expectedRecvSeq = AURPHeader.nextSequence(expectedRecvSeq)
                // Acknowledge with SZI flag so peer immediately pushes zone info (CODE:3 0x4b6a).
                let ack = AURPPacket.routing(
                    destinationDI: peerDI,
                    sourceDI: localDI,
                    connectionID: receiverConnID,
                    sequenceNumber: header.sequenceNumber,
                    flags: .sendZoneInfo,
                    command: .riAck
                )
                try? await sendWire(ack.encode())
                if header.flags.contains(.last) {
                    initialRoutesComplete = true
                    finishRoutesWait()
                }
            } else if header.sequenceNumber == AURPHeader.prevSequence(expectedRecvSeq) {
                // Duplicate due to lost RI-Ack: re-ack without reprocessing
                let ack = AURPPacket.routing(
                    destinationDI: peerDI,
                    sourceDI: localDI,
                    connectionID: receiverConnID,
                    sequenceNumber: header.sequenceNumber,
                    flags: .sendZoneInfo,
                    command: .riAck
                )
                try? await sendWire(ack.encode())
            }

        case .riUpd(let events):
            guard header.connectionID == receiverConnID else { return }
            lastHeardFromPeer = .now
            if header.sequenceNumber == expectedRecvSeq {
                var zoneChangedNets: [UInt16] = []
                for ev in events {
                    switch ev.eventCode {
                    case .null:
                        break
                    case .netAdded:
                        if let r = ev.route {
                            // AIR 3.0.1 CODE:1 RTMPOSTUPDATEFUNC (0x6270): reject hop >= 15.
                            if r.distance <= AURPConstants.maxValidHopCount {
                                remoteRoutes[r.rangeStart] = r
                            } else {
                                remoteRoutes.removeValue(forKey: r.rangeStart)
                                zonesByNetwork.removeValue(forKey: r.rangeStart)
                                expectedExtendedZoneCount.removeValue(forKey: r.rangeStart)
                            }
                        }
                    case .netDeleted, .netRouteChange:
                        // AIR 3.0.1 CODE:1 (0x628c): ND and NRC share identical route-delete handler.
                        if let r = ev.route {
                            remoteRoutes.removeValue(forKey: r.rangeStart)
                            zonesByNetwork.removeValue(forKey: r.rangeStart)
                            expectedExtendedZoneCount.removeValue(forKey: r.rangeStart)
                        }
                    case .netDistChange:
                        if let r = ev.route {
                            if r.distance > AURPConstants.maxValidHopCount {
                                remoteRoutes.removeValue(forKey: r.rangeStart)
                                zonesByNetwork.removeValue(forKey: r.rangeStart)
                                expectedExtendedZoneCount.removeValue(forKey: r.rangeStart)
                            } else {
                                remoteRoutes[r.rangeStart] = r
                            }
                        }
                    case .netZoneChange:
                        // AIR 3.0.1 CODE:1 (0x6252) & CODE:3 (0x46c6): ZC does not mutate RTMP;
                        // purge stale cached zones for this network so SZI / ZI-Rsp refreshes them.
                        if let r = ev.route {
                            zonesByNetwork.removeValue(forKey: r.rangeStart)
                            expectedExtendedZoneCount.removeValue(forKey: r.rangeStart)
                            zoneChangedNets.append(r.rangeStart)
                        }
                    }
                }
                expectedRecvSeq = AURPHeader.nextSequence(expectedRecvSeq)
                // AIR 3.0.1 CODE:3 (0x46c6, bset #14, d2): always set SZI (0x4000) on RI-Ack for RI-Upd.
                let ack = AURPPacket.routing(
                    destinationDI: peerDI,
                    sourceDI: localDI,
                    connectionID: receiverConnID,
                    sequenceNumber: header.sequenceNumber,
                    flags: .sendZoneInfo,
                    command: .riAck
                )
                try? await sendWire(ack.encode())
                if !zoneChangedNets.isEmpty {
                    // Purge stale cached domain-wide GDZL list so renamed/removed zones do not linger,
                    // then refresh both per-network zones (ZI-Req) and domain zone list (GDZL-Req).
                    extraDomainZones.removeAll()
                    let ziReq = AURPPacket.routing(
                        destinationDI: peerDI,
                        sourceDI: localDI,
                        connectionID: receiverConnID,
                        sequenceNumber: 0,
                        flags: [],
                        command: .ziReq(networks: zoneChangedNets)
                    )
                    try? await sendWire(ziReq.encode())
                    let gdzlReq = AURPPacket.routing(
                        destinationDI: peerDI,
                        sourceDI: localDI,
                        connectionID: receiverConnID,
                        sequenceNumber: 0,
                        flags: [],
                        command: .gdzlReq(startIndex: 1)
                    )
                    try? await sendWire(gdzlReq.encode())
                }
            } else if header.sequenceNumber == AURPHeader.prevSequence(expectedRecvSeq) {
                let ack = AURPPacket.routing(
                    destinationDI: peerDI,
                    sourceDI: localDI,
                    connectionID: receiverConnID,
                    sequenceNumber: header.sequenceNumber,
                    flags: .sendZoneInfo,
                    command: .riAck
                )
                try? await sendWire(ack.encode())
            }

        case .ziRsp(let isExtended, let declaredCount, let tuples):
            guard header.connectionID == receiverConnID, header.sequenceNumber == 0 else { return }
            lastHeardFromPeer = .now
            // AIR 3.0.1 CODE:1 RTMPOSTEXTZONEFUNC (0x6f72): subcode 2 (isExtended) carries the
            // TOTAL zone count for that network across multiple ZI-Rsp packets; track remaining
            // count before declaring zone discovery complete.
            if isExtended, let net = tuples.first?.network, declaredCount > 0 {
                expectedExtendedZoneCount[net] = max(expectedExtendedZoneCount[net] ?? 0, Int(declaredCount))
            }
            for t in tuples {
                var list = zonesByNetwork[t.network] ?? []
                if !list.contains(where: { AppleTalkNameCodec.equalsCaseInsensitive($0, t.zoneName) }) {
                    list.append(t.zoneName)
                    zonesByNetwork[t.network] = list
                }
            }
            if allLearnedRouteZonesComplete() {
                finishZonesWait()
            }

        case .gznRsp(let zoneName, let totalCount, let routes):
            guard header.connectionID == receiverConnID, header.sequenceNumber == 0, totalCount > 0 else { return }
            lastHeardFromPeer = .now
            for r in routes {
                guard r.distance <= AURPConstants.maxValidHopCount else { continue }
                remoteRoutes[r.rangeStart] = r
                var list = zonesByNetwork[r.rangeStart] ?? []
                if !list.contains(where: { AppleTalkNameCodec.equalsCaseInsensitive($0, zoneName) }) {
                    list.append(zoneName)
                    zonesByNetwork[r.rangeStart] = list
                }
            }

        case .gdzlRsp(let startIndex, let zones):
            guard header.connectionID == receiverConnID, header.sequenceNumber == 0 else { return }
            lastHeardFromPeer = .now
            if startIndex >= 0 {
                for z in zones where !z.isEmpty {
                    if !extraDomainZones.contains(where: { AppleTalkNameCodec.equalsCaseInsensitive($0, z) }) {
                        extraDomainZones.append(z)
                    }
                }
                if !header.flags.contains(.last) && !zones.isEmpty {
                    let nextStart = UInt16(clamping: Int(startIndex) + zones.count)
                    let nextReq = AURPPacket.routing(
                        destinationDI: peerDI,
                        sourceDI: localDI,
                        connectionID: receiverConnID,
                        sequenceNumber: 0,
                        flags: [],
                        command: .gdzlReq(startIndex: nextStart)
                    )
                    try? await sendWire(nextReq.encode())
                }
            }

        case .tickleAck:
            guard header.connectionID == receiverConnID, header.sequenceNumber == 0 else { return }
            lastHeardFromPeer = .now
            tickleAckCount += 1

        case .routerDown:
            // AIR 3.0.1 CODE:3 (0x5118..0x51a0):
            // - seq != 0 matches receiverConnID -> reply RI-Ack(connID, seq), tear down receiver.
            // - seq == 0 matches senderConnID -> reply RI-Ack(connID, seq=0), tear down sender!
            if header.sequenceNumber != 0, header.connectionID == receiverConnID {
                let ack = AURPPacket.routing(
                    destinationDI: peerDI,
                    sourceDI: localDI,
                    connectionID: header.connectionID,
                    sequenceNumber: header.sequenceNumber,
                    flags: [],
                    command: .riAck
                )
                try? await sendWire(ack.encode())
                receiverOpen = false
                remoteRoutes.removeAll()
                zonesByNetwork.removeAll()
                expectedExtendedZoneCount.removeAll()
                extraDomainZones.removeAll()
            } else if header.sequenceNumber == 0, header.connectionID == senderConnID {
                let ack = AURPPacket.routing(
                    destinationDI: peerDI,
                    sourceDI: localDI,
                    connectionID: header.connectionID,
                    sequenceNumber: 0,
                    flags: [],
                    command: .riAck
                )
                try? await sendWire(ack.encode())
                senderConnID = nil
                lastSentRouteNetworks.removeAll()
            } else if header.sequenceNumber == 0, header.connectionID == receiverConnID {
                receiverOpen = false
                remoteRoutes.removeAll()
                zonesByNetwork.removeAll()
                expectedExtendedZoneCount.removeAll()
                extraDomainZones.removeAll()
            }

        // --- Sender-side requests from remote peer (reciprocal peering) ---
        case .openReq(let version, _):
            // AIR 3.0.1 CODE:3 (0x4ed0..0x4fb8): reject connID == 0 (0x4ee0) and seq != 0 (0x4ee8).
            guard header.connectionID != 0, header.sequenceNumber == 0 else { return }
            if version != AURPConstants.aurpVersion {
                let rsp = AURPPacket.routing(
                    destinationDI: peerDI,
                    sourceDI: localDI,
                    connectionID: header.connectionID,
                    sequenceNumber: 0,
                    flags: [],
                    command: .openRsp(updateRateOrError: AURPErrorCode.invalidVersion.rawValue, options: [])
                )
                try? await sendWire(rsp.encode())
                return
            }
            // AIR 3.0.1 CODE:3 (0x4f26 -> 0x4fba): if senderConnID is already open with a different
            // connID, transmit a Null RI-Upd on the existing senderConnID instead of overwriting it.
            if let existing = senderConnID, existing != header.connectionID {
                let seq = nextSendSeq
                nextSendSeq = AURPHeader.nextSequence(nextSendSeq)
                let nullUpd = AURPPacket.routing(
                    destinationDI: peerDI,
                    sourceDI: localDI,
                    connectionID: existing,
                    sequenceNumber: seq,
                    flags: [],
                    command: .riUpd(events: [.nullEvent])
                )
                try? await sendWire(nullUpd.encode())
                return
            }
            senderConnID = header.connectionID
            nextSendSeq = 1
            let rsp = AURPPacket.routing(
                destinationDI: peerDI,
                sourceDI: localDI,
                connectionID: header.connectionID,
                sequenceNumber: 0,
                flags: [],
                command: .openRsp(updateRateOrError: 3, options: [])
            )
            try? await sendWire(rsp.encode())

        case .riReq:
            guard header.connectionID == senderConnID, header.sequenceNumber == 0 else { return }
            await sendPaginatedRouteInfo(connectionID: header.connectionID)

        case .riAck:
            guard header.connectionID == senderConnID else { return }
            if header.flags.contains(.sendZoneInfo) {
                let nets = lastSentRouteNetworks.isEmpty ? exportedRoutes.map(\.rangeStart) : lastSentRouteNetworks
                await sendPaginatedZoneInfo(for: nets, connectionID: header.connectionID)
            }

        case .ziReq(let networks):
            // AIR 3.0.1 CODE:3 `RouteReceive` (`0x51ca`, `09-appletalk-core-aurp.md` §3.3):
            // require an active `senderConnID` match; never answer after sender teardown.
            guard header.sequenceNumber == 0, let senderConnID, header.connectionID == senderConnID else { return }
            let targetNets = networks.isEmpty ? exportedRoutes.map(\.rangeStart) : networks
            await sendPaginatedZoneInfo(for: targetNets, connectionID: header.connectionID)

        case .gznReq(let zoneName):
            // AIR 3.0.1 CODE:3 (0x5288) & CODE:1 RTMGETZONENETSFUNC (0x7296): reject empty zone / seq != 0 / inactive sender.
            guard header.sequenceNumber == 0, !zoneName.isEmpty,
                  let senderConnID, header.connectionID == senderConnID else { return }
            let matching = exportedRoutes.filter { route in
                (exportedZones[route.rangeStart] ?? []).contains {
                    AppleTalkNameCodec.equalsCaseInsensitive($0, zoneName)
                }
            }
            // Truncate cleanly at packet MTU per AIR 3.0.1 CODE:1 (0x737c..0x73a0).
            let zoneLen = AppleTalkNameCodec.encode(zoneName).count
            let headerOverhead = 2 + 1 + zoneLen + 2 // subcode[2] + zoneLen[1] + zoneName + count[2]
            let budget = max(0, maxCommandBodyBytes() - headerOverhead)
            var fitted: [AURPRouteTuple] = []
            var used = 0
            for route in matching {
                let sz = route.isExtended ? 6 : 3
                if used + sz > budget { break }
                fitted.append(route)
                used += sz
            }
            let rsp = AURPPacket.routing(
                destinationDI: peerDI,
                sourceDI: localDI,
                connectionID: header.connectionID,
                sequenceNumber: 0,
                flags: [],
                command: .gznRsp(zoneName: zoneName, totalTupleCount: Int16(fitted.count), routes: fitted)
            )
            try? await sendWire(rsp.encode())

        case .gdzlReq(let startIndex):
            // AIR 3.0.1 CODE:3 (`0x5312`): require active `senderConnID` match.
            guard header.sequenceNumber == 0, let senderConnID, header.connectionID == senderConnID else { return }
            var seen = Set<String>()
            var allExported: [String] = []
            for list in exportedZones.values {
                for z in list where seen.insert(z.lowercased()).inserted {
                    allExported.append(z)
                }
            }
            allExported.sort { $0.lowercased() < $1.lowercased() }
            // AIR 3.0.1 CODE:1 BuildDomainZoneList (0x7518) & CODE:3 (0x5368..0x5370):
            // 1-based startIndex, paginated within MTU, Last flag (0x8000) only on final chunk.
            let idx = max(0, Int(startIndex) - 1)
            let budget = max(0, maxCommandBodyBytes() - 4) // subcode[2] + startIndex[2]
            var chunk: [String] = []
            var used = 0
            var cursor = idx
            while cursor < allExported.count {
                let z = allExported[cursor]
                let entrySize = 1 + AppleTalkNameCodec.encode(z).count
                if !chunk.isEmpty && used + entrySize > budget {
                    break
                }
                chunk.append(z)
                used += entrySize
                cursor += 1
            }
            let isLast = cursor >= allExported.count
            let rsp = AURPPacket.routing(
                destinationDI: peerDI,
                sourceDI: localDI,
                connectionID: header.connectionID,
                sequenceNumber: 0,
                flags: isLast ? .last : [],
                command: .gdzlRsp(startIndex: Int16(clamping: startIndex), zones: chunk)
            )
            try? await sendWire(rsp.encode())

        case .tickle:
            // AIR 3.0.1 CODE:3 (`0x4818`): require active `senderConnID` match so torn-down
            // sender sessions do not keep a remote peer's stale AURP session alive.
            guard header.sequenceNumber == 0, let senderConnID, header.connectionID == senderConnID else { return }
            let ack = AURPPacket.routing(
                destinationDI: peerDI,
                sourceDI: localDI,
                connectionID: header.connectionID,
                sequenceNumber: 0,
                flags: [],
                command: .tickleAck
            )
            try? await sendWire(ack.encode())
        }
    }

    // MARK: - Sender MTU Pagination Helpers (`AIR 3.0.1` `UCns:0` `+0x12 = 1024`)

    /// Maximum AURP command body size fitting inside `maxPacketSize` after Domain Header + 8-byte AURP header.
    private func maxCommandBodyBytes() -> Int {
        let domainHdrSize = peerDI.encode().count + localDI.encode().count + 6
        return max(16, maxPacketSize - domainHdrSize - AURPHeader.size)
    }

    /// Paginate `exportedRoutes` into MTU-bounded `RI-Rsp` packets, setting `Last` (`0x8000`)
    /// only on the final packet (`AIR 3.0.1` `CODE:3` `0x4a86` & `CODE:1` `RTMGETNETFUNC` `0x5d32`).
    private func sendPaginatedRouteInfo(connectionID: UInt16) async {
        let budget = maxCommandBodyBytes()
        lastSentRouteNetworks = exportedRoutes.map(\.rangeStart)

        if exportedRoutes.isEmpty {
            let seq = nextSendSeq
            nextSendSeq = AURPHeader.nextSequence(nextSendSeq)
            let rsp = AURPPacket.routing(
                destinationDI: peerDI,
                sourceDI: localDI,
                connectionID: connectionID,
                sequenceNumber: seq,
                flags: .last,
                command: .riRsp(routes: [])
            )
            try? await sendWire(rsp.encode())
            return
        }

        var chunks: [[AURPRouteTuple]] = []
        var current: [AURPRouteTuple] = []
        var used = 0
        for route in exportedRoutes {
            let sz = route.isExtended ? 6 : 3
            if !current.isEmpty && used + sz > budget {
                chunks.append(current)
                current = []
                used = 0
            }
            current.append(route)
            used += sz
        }
        if !current.isEmpty {
            chunks.append(current)
        }

        for (index, chunk) in chunks.enumerated() {
            let seq = nextSendSeq
            nextSendSeq = AURPHeader.nextSequence(nextSendSeq)
            let isLast = (index == chunks.count - 1)
            let rsp = AURPPacket.routing(
                destinationDI: peerDI,
                sourceDI: localDI,
                connectionID: connectionID,
                sequenceNumber: seq,
                flags: isLast ? .last : [],
                command: .riRsp(routes: chunk)
            )
            try? await sendWire(rsp.encode())
        }
    }

    /// Paginate zone tuples for `networks` within `maxPacketSize` per `AIR 3.0.1` `CODE:1`
    /// `RTMGETZONEFUNC` (`0x641a`):
    /// - Networks whose full zone list fits in one packet are packed into subcode `1`
    ///   (`isExtended: false`) `ZI-Rsp` packets where `declaredCount` = tuples in that packet.
    /// - Any single network whose zone list exceeds one packet is emitted as multiple subcode `2`
    ///   (`isExtended: true`) `ZI-Rsp` packets where `declaredCount` = total zones for that network.
    private func sendPaginatedZoneInfo(for networks: [UInt16], connectionID: UInt16) async {
        let tupleBudget = max(12, maxCommandBodyBytes() - 4) // subcode[2] + count[2]
        var packetsToSend: [AURPPacket] = []
        var normalBatch: [AURPZoneTuple] = []
        var normalUsed = 0

        func enqueueNormalBatch() {
            guard !normalBatch.isEmpty else { return }
            packetsToSend.append(AURPPacket.routing(
                destinationDI: peerDI,
                sourceDI: localDI,
                connectionID: connectionID,
                sequenceNumber: 0,
                flags: [],
                command: .ziRsp(
                    isExtended: false,
                    declaredCount: UInt16(normalBatch.count),
                    tuples: normalBatch
                )
            ))
            normalBatch.removeAll(keepingCapacity: true)
            normalUsed = 0
        }

        for net in networks {
            let zones = exportedZones[net] ?? []
            guard !zones.isEmpty else { continue }
            let netTuples = zones.map { AURPZoneTuple(network: net, zoneName: $0) }
            let netTotalBytes = netTuples.reduce(0) { $0 + 3 + AppleTalkNameCodec.encode($1.zoneName).count }

            if netTotalBytes > tupleBudget {
                // Single network's zone list spans multiple packets -> emit subcode 2 (isExtended: true)
                // carrying total zone count in declaredCount on every packet (CODE:1 0x641a / 0x6f72).
                enqueueNormalBatch()
                var extChunk: [AURPZoneTuple] = []
                var extUsed = 0
                for tuple in netTuples {
                    let sz = 3 + AppleTalkNameCodec.encode(tuple.zoneName).count
                    if !extChunk.isEmpty && extUsed + sz > tupleBudget {
                        packetsToSend.append(AURPPacket.routing(
                            destinationDI: peerDI,
                            sourceDI: localDI,
                            connectionID: connectionID,
                            sequenceNumber: 0,
                            flags: [],
                            command: .ziRsp(
                                isExtended: true,
                                declaredCount: UInt16(netTuples.count),
                                tuples: extChunk
                            )
                        ))
                        extChunk.removeAll(keepingCapacity: true)
                        extUsed = 0
                    }
                    extChunk.append(tuple)
                    extUsed += sz
                }
                if !extChunk.isEmpty {
                    packetsToSend.append(AURPPacket.routing(
                        destinationDI: peerDI,
                        sourceDI: localDI,
                        connectionID: connectionID,
                        sequenceNumber: 0,
                        flags: [],
                        command: .ziRsp(
                            isExtended: true,
                            declaredCount: UInt16(netTuples.count),
                            tuples: extChunk
                        )
                    ))
                }
            } else {
                if !normalBatch.isEmpty && normalUsed + netTotalBytes > tupleBudget {
                    enqueueNormalBatch()
                }
                normalBatch.append(contentsOf: netTuples)
                normalUsed += netTotalBytes
            }
        }
        enqueueNormalBatch()

        for packet in packetsToSend {
            try? await sendWire(packet.encode())
        }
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
                destinationDI: peerDI,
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

    private func minDuration(_ a: Duration, _ b: Duration) -> Duration {
        a < b ? a : b
    }
}
