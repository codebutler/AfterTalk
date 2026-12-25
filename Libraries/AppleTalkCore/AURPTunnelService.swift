// AURPTunnelService.swift
// AppleTalkCore
//
// RFC 1504 AURP (AppleTalk Update-Based Routing Protocol, UDP port 387)
// exterior-router peer & AppleTalkDatagramIO bridge for Apple Internet Router 3.0,
// jrouter, and GlobalTalk peering.

#if !os(WASI)

import Foundation
import Dispatch
import Logging
import Utilities

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

private let aurpLogger = Logger(label: "com.codebutler.aftertalk.aurp")

// MARK: - Errors

public enum AURPError: Error, LocalizedError, Sendable {
    case socketFailed(operation: String, errno: Int32)
    case resolutionFailed(String)
    case handshakeTimeout(String)
    case peerRejected(Int16)
    case notOpen

    public var errorDescription: String? {
        switch self {
        case .socketFailed(let op, let code):
            let msg = String(cString: strerror(code))
            return "AURP \(op) failed (errno \(code): \(msg))"
        case .resolutionFailed(let host):
            return "Could not resolve AURP peer '\(host)'"
        case .handshakeTimeout(let peer):
            return "AURP handshake with '\(peer)' timed out"
        case .peerRejected(let code):
            return "AURP peer rejected connection (error \(code))"
        case .notOpen:
            return "AURP tunnel is not open"
        }
    }
}

// MARK: - Injectable Wire Link (UDP Socket or Deterministic In-Memory Loopback)

/// Low-level packet link underneath `AURPTunnelService`.
/// Implemented by `AURPUDPWireLink` (real UDP port 387) and `AURPLoopbackWireLink` (in-process tests).
public protocol AURPWireLink: Sendable {
    func open(onPacket: @escaping @Sendable (Data) -> Void) async throws -> (
        localDI: AURPDomainIdentifier,
        peerDI: AURPDomainIdentifier
    )
    func send(_ data: Data) async throws
    func close() async
}

/// Deterministic in-memory bidirectional link pair for two-peer RFC 1504 testing.
public final class AURPLoopbackWireLink: AURPWireLink, @unchecked Sendable {
    private let lock = NSLock()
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

/// Real POSIX UDP IPv4 socket for RFC 1504 AURP over port 387 (macOS & Linux).
public final class AURPUDPWireLink: AURPWireLink, @unchecked Sendable {
    private let peerHost: String
    private let peerPort: UInt16
    private let localPort: UInt16

    private let lock = NSLock()
    private var fd: Int32 = -1
    private var peerAddr = sockaddr_in()
    private var readSource: DispatchSourceRead?
    private let readQueue = DispatchQueue(label: "com.codebutler.aftertalk.aurp.rx", qos: .userInitiated)

    public init(peerHost: String, peerPort: UInt16 = AURPConstants.defaultPort, localPort: UInt16 = AURPConstants.defaultPort) {
        self.peerHost = peerHost
        self.peerPort = peerPort
        self.localPort = localPort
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
            resolvedPeerIP = try Self.resolveIPv4(host: peerHost)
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
            var reuse: Int32 = 1
            _ = setsockopt(sockFD, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
            var reusePort: Int32 = 1
            _ = setsockopt(sockFD, SOL_SOCKET, SO_REUSEPORT, &reusePort, socklen_t(MemoryLayout<Int32>.size))

            // Bind requested local port (default 387); if unprivileged bind on 387 fails with
            // EACCES/EPERM/EADDRINUSE, fall back to an ephemeral port so userspace peering works.
            if !Self.bindSocket(sockFD, port: localPort) {
                let firstErr = errno
                if localPort == AURPConstants.defaultPort && (firstErr == EACCES || firstErr == EPERM || firstErr == EADDRINUSE) {
                    aurpLogger.info("AURP bind on UDP \(localPort) unavailable (errno \(firstErr)); falling back to ephemeral port")
                    guard Self.bindSocket(sockFD, port: 0) else {
                        throw AURPError.socketFailed(operation: "bind", errno: errno)
                    }
                } else {
                    throw AURPError.socketFailed(operation: "bind(\(localPort))", errno: firstErr)
                }
            }

            let flags = fcntl(sockFD, F_GETFL, 0)
            if flags >= 0 {
                _ = fcntl(sockFD, F_SETFL, flags | O_NONBLOCK)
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
                    let received = buf.withUnsafeMutableBytes { raw -> Int in
                        guard let base = raw.baseAddress else { return -1 }
                        return withUnsafeMutablePointer(to: &sender) { ptr in
                            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                                #if canImport(Darwin)
                                return Darwin.recvfrom(sockFD, base, raw.count, 0, sa, &senderLen)
                                #elseif canImport(Glibc)
                                return Glibc.recvfrom(sockFD, base, raw.count, 0, sa, &senderLen)
                                #endif
                            }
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
                    } else {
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
        let sent = data.withUnsafeBytes { raw -> Int in
            guard let base = raw.baseAddress else { return 0 }
            return withUnsafePointer(to: &target) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    #if canImport(Darwin)
                    return Darwin.sendto(sockFD, base, raw.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                    #elseif canImport(Glibc)
                    return Glibc.sendto(sockFD, base, raw.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                    #endif
                }
            }
        }
        if sent < 0 {
            throw AURPError.socketFailed(operation: "sendto", errno: errno)
        }
    }

    public func close() async {
        let src = lock.withLock { () -> DispatchSourceRead? in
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
        return withUnsafePointer(to: &addr) { ptr -> Bool in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                #if canImport(Darwin)
                return Darwin.bind(sockFD, sa, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
                #elseif canImport(Glibc)
                return Glibc.bind(sockFD, sa, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
                #endif
            }
        }
    }

    private static func resolveIPv4(host: String) throws -> in_addr {
        var direct = in_addr()
        if inet_pton(AF_INET, host, &direct) == 1 {
            return direct
        }
        var hints = addrinfo()
        hints.ai_family = AF_INET
        #if canImport(Darwin)
        hints.ai_socktype = SOCK_DGRAM
        #elseif canImport(Glibc)
        hints.ai_socktype = Int32(SOCK_DGRAM.rawValue)
        #endif
        var result: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(host, nil, &hints, &result)
        guard status == 0, let first = result else {
            throw AURPError.resolutionFailed(host)
        }
        defer { freeaddrinfo(result) }
        guard let sa = first.pointee.ai_addr else {
            throw AURPError.resolutionFailed(host)
        }
        let sin = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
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
        let connected = withUnsafePointer(to: &target) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                #if canImport(Darwin)
                return Darwin.connect(probe, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                #elseif canImport(Glibc)
                return Glibc.connect(probe, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                #endif
            }
        }
        guard connected == 0 else { return nil }
        var local = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &local) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getsockname(probe, sa, &len)
            }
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

    // Learned remote routing & zone tables
    private var remoteRoutes: [UInt16: AURPRouteTuple] = [:] // keyed by rangeStart
    private var zonesByNetwork: [UInt16: [String]] = [:]
    private var extraDomainZones: [String] = [] // learned via GDZL-Rsp

    // Lifecycle & async coordination
    private var isOpen = false
    private var rxTask: Task<Void, Never>?
    private var tickleTask: Task<Void, Never>?
    private var rxContinuation: AsyncStream<Data>.Continuation?

    private var openWaiter: CheckedContinuation<Void, Error>?
    private var routesWaiter: CheckedContinuation<Void, Never>?
    private var zonesWaiter: CheckedContinuation<Void, Never>?

    // Incoming DDP datagrams queued for `readDDP()`
    private var pendingDatagrams: [AppleTalkDatagram] = []
    private var readWaiter: CheckedContinuation<AppleTalkDatagram?, Never>?
    private var readWaiterGen: UInt64 = 0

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
        self.autoRespondToAEP = autoRespondToAEP
        self.customLink = link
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
        return result.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    public func networks(inZone zone: String) -> [AURPRouteTuple] {
        let normalized = zone.trimmingCharacters(in: .whitespacesAndNewlines)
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

    public func open(interface: String, promiscuous: Bool) async throws {
        guard !isOpen else { return }

        let activeLink: any AURPWireLink
        if let customLink {
            activeLink = customLink
        } else {
            let spec = AURPConstants.parseSpec(interface)
            let host = spec?.peerHost ?? peerHost
            let pPort = spec?.peerPort ?? peerPort
            let lPort = spec?.localPort ?? localPort
            activeLink = AURPUDPWireLink(peerHost: host, peerPort: pPort, localPort: lPort)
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
            self.rxContinuation = nil
            throw error
        }

        self.link = activeLink
        self.localDI = ids.localDI
        self.peerDI = ids.peerDI
        self.isOpen = true
        self.receiverConnID = UInt16.random(in: 1...UInt16.max)
        self.expectedRecvSeq = 1
        self.receiverOpen = false
        self.initialRoutesComplete = false

        self.rxTask = Task { [weak self] in
            for await raw in stream {
                guard let self else { break }
                await self.handleIncomingPacket(raw)
            }
        }

        do {
            try await performHandshake()
            startTickleLoop()
            aurpLogger.info("AURP connected to \(peerHost):\(peerPort) — learned \(remoteRoutes.count) route(s), \(learnedZones().count) zone(s)")
        } catch {
            await close()
            throw error
        }
    }

    /// Open the underlying link and serve as a passive/bidirectional peer without
    /// blocking on initiating an outbound `Open-Req` first (useful in two-peer tests).
    public func startListenerOnly() async throws {
        guard !isOpen else { return }
        let activeLink = customLink ?? AURPUDPWireLink(peerHost: peerHost, peerPort: peerPort, localPort: localPort)
        let (stream, continuation) = AsyncStream.makeStream(of: Data.self)
        self.rxContinuation = continuation
        let ids = try await activeLink.open { data in
            continuation.yield(data)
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
        let wasOpen = isOpen
        let wasReceiverOpen = receiverOpen
        let connID = receiverConnID
        let activeLink = link

        if wasOpen && wasReceiverOpen, let activeLink {
            let rd = AURPPacket.routing(
                destinationDI: peerDI,
                sourceDI: localDI,
                connectionID: connID,
                sequenceNumber: 0,
                flags: [],
                command: .routerDown(errorCode: AURPErrorCode.normalClose.rawValue)
            ).encode()
            try? await activeLink.send(rd)
        }

        isOpen = false
        receiverOpen = false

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

        if let activeLink {
            await activeLink.close()
        }
        link = nil
        pendingDatagrams.removeAll()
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
            return pendingDatagrams.removeFirst()
        }

        readWaiterGen &+= 1
        let gen = readWaiterGen
        return await withTaskCancellationHandler {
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
    }

    // MARK: - Sender-Side Push Helpers (RI-Upd / Tickle)

    /// Send an `RI-Upd` packet on the active sender connection (for dynamic topology updates & tests).
    public func pushRouteUpdate(_ events: [AURPEventTuple]) async throws {
        guard isOpen, let connID = senderConnID else { return }
        let seq = nextSendSeq
        nextSendSeq = AURPHeader.nextSequence(nextSendSeq)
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

        // Step 2: RI-Req -> RI-Rsp* (+ RI-Ack with SZI)
        let riReq = AURPPacket.routing(
            destinationDI: peerDI,
            sourceDI: localDI,
            connectionID: receiverConnID,
            sequenceNumber: 0,
            flags: .allSUI,
            command: .riReq
        ).encode()
        try await sendWire(riReq)

        await waitForInitialRoutes(timeout: minDuration(handshakeTimeout, .milliseconds(1200)))

        // Step 3: Request any missing zone info via ZI-Req AND query GDZL-Req
        let missingZoneNets = remoteRoutes.keys.filter { zonesByNetwork[$0]?.isEmpty ?? true }.sorted()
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

    private func waitForZones(timeout: Duration) async {
        let allKnown = !remoteRoutes.isEmpty && remoteRoutes.keys.allSatisfy { !(zonesByNetwork[$0]?.isEmpty ?? true) }
        if allKnown && !extraDomainZones.isEmpty { return }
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

    private func startTickleLoop() {
        tickleTask?.cancel()
        let interval = tickleInterval
        tickleTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard let self else { break }
                let active = await self.isOpen
                let connected = await self.receiverOpen
                guard active && connected else { break }
                try? await self.sendTickleNow()
            }
        }
    }

    // MARK: - Incoming Packet Dispatch

    private func handleIncomingPacket(_ raw: Data) async {
        guard isOpen, let packet = AURPPacket.decode(raw) else { return }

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

        guard let parsed = DDPHelper.parse(ddpBytes, lapType: 2) else { return }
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
            guard header.connectionID == receiverConnID else { return }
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
                    remoteRoutes[r.rangeStart] = r
                }
                expectedRecvSeq = AURPHeader.nextSequence(expectedRecvSeq)
                // Acknowledge with SZI flag so peer immediately pushes zone info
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
                var addedAny = false
                for ev in events {
                    switch ev.eventCode {
                    case .null:
                        break
                    case .netAdded:
                        if let r = ev.route {
                            remoteRoutes[r.rangeStart] = r
                            addedAny = true
                        }
                    case .netDeleted, .netRouteChange:
                        if let r = ev.route {
                            remoteRoutes.removeValue(forKey: r.rangeStart)
                            zonesByNetwork.removeValue(forKey: r.rangeStart)
                        }
                    case .netDistChange:
                        if let r = ev.route {
                            if r.distance >= 15 {
                                remoteRoutes.removeValue(forKey: r.rangeStart)
                                zonesByNetwork.removeValue(forKey: r.rangeStart)
                            } else {
                                remoteRoutes[r.rangeStart] = r
                            }
                        }
                    case .netZoneChange:
                        break
                    }
                }
                expectedRecvSeq = AURPHeader.nextSequence(expectedRecvSeq)
                let ack = AURPPacket.routing(
                    destinationDI: peerDI,
                    sourceDI: localDI,
                    connectionID: receiverConnID,
                    sequenceNumber: header.sequenceNumber,
                    flags: addedAny ? .sendZoneInfo : [],
                    command: .riAck
                )
                try? await sendWire(ack.encode())
            } else if header.sequenceNumber == AURPHeader.prevSequence(expectedRecvSeq) {
                let ack = AURPPacket.routing(
                    destinationDI: peerDI,
                    sourceDI: localDI,
                    connectionID: receiverConnID,
                    sequenceNumber: header.sequenceNumber,
                    flags: [],
                    command: .riAck
                )
                try? await sendWire(ack.encode())
            }

        case .ziRsp(_, _, let tuples):
            guard header.connectionID == receiverConnID else { return }
            lastHeardFromPeer = .now
            for t in tuples {
                var list = zonesByNetwork[t.network] ?? []
                if !list.contains(where: { AppleTalkNameCodec.equalsCaseInsensitive($0, t.zoneName) }) {
                    list.append(t.zoneName)
                    zonesByNetwork[t.network] = list
                }
            }
            if !remoteRoutes.isEmpty && remoteRoutes.keys.allSatisfy({ !(zonesByNetwork[$0]?.isEmpty ?? true) }) {
                finishZonesWait()
            }

        case .gznRsp(let zoneName, let totalCount, let routes):
            guard header.connectionID == receiverConnID, totalCount > 0 else { return }
            lastHeardFromPeer = .now
            for r in routes {
                remoteRoutes[r.rangeStart] = r
                var list = zonesByNetwork[r.rangeStart] ?? []
                if !list.contains(where: { AppleTalkNameCodec.equalsCaseInsensitive($0, zoneName) }) {
                    list.append(zoneName)
                    zonesByNetwork[r.rangeStart] = list
                }
            }

        case .gdzlRsp(let startIndex, let zones):
            guard header.connectionID == receiverConnID else { return }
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
            guard header.connectionID == receiverConnID else { return }
            lastHeardFromPeer = .now
            tickleAckCount += 1

        case .routerDown:
            if header.connectionID == receiverConnID {
                if header.sequenceNumber != 0 {
                    let ack = AURPPacket.routing(
                        destinationDI: peerDI,
                        sourceDI: localDI,
                        connectionID: header.connectionID,
                        sequenceNumber: header.sequenceNumber,
                        flags: [],
                        command: .riAck
                    )
                    try? await sendWire(ack.encode())
                }
                receiverOpen = false
                remoteRoutes.removeAll()
                zonesByNetwork.removeAll()
                extraDomainZones.removeAll()
            } else if header.connectionID == senderConnID {
                senderConnID = nil
            }

        // --- Sender-side requests from remote peer (reciprocal peering) ---
        case .openReq(let version, _):
            let rateOrErr: Int16 = (version == AURPConstants.aurpVersion) ? 3 : AURPErrorCode.invalidVersion.rawValue
            if rateOrErr >= 0 {
                senderConnID = header.connectionID
                nextSendSeq = 1
            }
            let rsp = AURPPacket.routing(
                destinationDI: peerDI,
                sourceDI: localDI,
                connectionID: header.connectionID,
                sequenceNumber: 0,
                flags: [],
                command: .openRsp(updateRateOrError: rateOrErr, options: [])
            )
            try? await sendWire(rsp.encode())

        case .riReq:
            guard header.connectionID == senderConnID else { return }
            let seq = nextSendSeq
            nextSendSeq = AURPHeader.nextSequence(nextSendSeq)
            let rsp = AURPPacket.routing(
                destinationDI: peerDI,
                sourceDI: localDI,
                connectionID: header.connectionID,
                sequenceNumber: seq,
                flags: .last,
                command: .riRsp(routes: exportedRoutes)
            )
            try? await sendWire(rsp.encode())

        case .riAck:
            guard header.connectionID == senderConnID else { return }
            if header.flags.contains(.sendZoneInfo) {
                let tuples = exportedRoutes.flatMap { route in
                    (exportedZones[route.rangeStart] ?? []).map {
                        AURPZoneTuple(network: route.rangeStart, zoneName: $0)
                    }
                }
                if !tuples.isEmpty {
                    let ziRsp = AURPPacket.routing(
                        destinationDI: peerDI,
                        sourceDI: localDI,
                        connectionID: header.connectionID,
                        sequenceNumber: 0,
                        flags: [],
                        command: .ziRsp(isExtended: false, declaredCount: UInt16(tuples.count), tuples: tuples)
                    )
                    try? await sendWire(ziRsp.encode())
                }
            }

        case .ziReq(let networks):
            let targetNets = networks.isEmpty ? exportedRoutes.map(\.rangeStart) : networks
            let tuples = targetNets.flatMap { net in
                (exportedZones[net] ?? []).map { AURPZoneTuple(network: net, zoneName: $0) }
            }
            let ziRsp = AURPPacket.routing(
                destinationDI: peerDI,
                sourceDI: localDI,
                connectionID: header.connectionID,
                sequenceNumber: 0,
                flags: [],
                command: .ziRsp(isExtended: false, declaredCount: UInt16(tuples.count), tuples: tuples)
            )
            try? await sendWire(ziRsp.encode())

        case .gznReq(let zoneName):
            let matching = exportedRoutes.filter { route in
                (exportedZones[route.rangeStart] ?? []).contains {
                    AppleTalkNameCodec.equalsCaseInsensitive($0, zoneName)
                }
            }
            let rsp = AURPPacket.routing(
                destinationDI: peerDI,
                sourceDI: localDI,
                connectionID: header.connectionID,
                sequenceNumber: 0,
                flags: [],
                command: .gznRsp(zoneName: zoneName, totalTupleCount: Int16(matching.count), routes: matching)
            )
            try? await sendWire(rsp.encode())

        case .gdzlReq(let startIndex):
            var seen = Set<String>()
            var allExported: [String] = []
            for list in exportedZones.values {
                for z in list where seen.insert(z.lowercased()).inserted {
                    allExported.append(z)
                }
            }
            allExported.sort { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
            let idx = max(0, Int(startIndex) - 1)
            let slice = idx < allExported.count ? Array(allExported[idx...]) : []
            let rsp = AURPPacket.routing(
                destinationDI: peerDI,
                sourceDI: localDI,
                connectionID: header.connectionID,
                sequenceNumber: 0,
                flags: .last,
                command: .gdzlRsp(startIndex: Int16(clamping: startIndex), zones: slice)
            )
            try? await sendWire(rsp.encode())

        case .tickle:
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

#endif // !os(WASI)
