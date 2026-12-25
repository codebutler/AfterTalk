// SLPServiceAgent.swift
// AppleTalkCore
//
// Server-side SLPv1 (RFC 2165, 224.0.1.22:427) + SLPv2 (RFC 2608, 239.255.255.253:427)
// Service Agent (SA) listening on UDP port 427 with graceful fallback if port 427 is
// privileged or already in use. Also includes `SLPPacketBus` for deterministic in-process
// SA <-> UA testing without touching live network sockets.

#if os(WASI)
import FoundationEssentials
#else
import Foundation
import Dispatch
#endif
import Logging

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// MARK: - Deterministic In-Process Bus (for Unit & Round-Trip Tests)

/// Represents a peer endpoint on the in-memory `SLPPacketBus`.
public struct SLPBusEndpoint: Sendable, Equatable, Hashable {
    public let host: String
    public let port: UInt16

    public init(host: String, port: UInt16) {
        self.host = host
        self.port = port
    }
}

/// A datagram transmitted over `SLPPacketBus`.
public struct SLPBusDatagram: Sendable, Equatable {
    public let data: Data
    public let source: SLPBusEndpoint
    public let destination: SLPBusEndpoint
    public let isMulticast: Bool

    public init(data: Data, source: SLPBusEndpoint, destination: SLPBusEndpoint, isMulticast: Bool) {
        self.data = data
        self.source = source
        self.destination = destination
        self.isMulticast = isMulticast
    }
}

/// In-memory UDP multicast/unicast bus for deterministic SLP SA <-> UA testing
/// without requiring root privileges or binding UDP port 427.
public actor SLPPacketBus {
    private struct Subscriber {
        let endpoint: SLPBusEndpoint
        let multicastGroups: Set<String>
        let continuation: AsyncStream<SLPBusDatagram>.Continuation
    }

    private var subscribers: [UUID: Subscriber] = [:]

    public init() {}

    public func subscribe(
        endpoint: SLPBusEndpoint,
        multicastGroups: Set<String> = []
    ) -> (id: UUID, stream: AsyncStream<SLPBusDatagram>) {
        let id = UUID()
        var captured: AsyncStream<SLPBusDatagram>.Continuation!
        let stream = AsyncStream<SLPBusDatagram> { continuation in
            captured = continuation
        }
        subscribers[id] = Subscriber(
            endpoint: endpoint,
            multicastGroups: multicastGroups,
            continuation: captured
        )
        return (id, stream)
    }

    public func unsubscribe(_ id: UUID) {
        if let sub = subscribers.removeValue(forKey: id) {
            sub.continuation.finish()
        }
    }

    public func send(_ datagram: SLPBusDatagram) {
        for sub in subscribers.values {
            if datagram.isMulticast {
                if sub.endpoint.port == datagram.destination.port
                    && sub.multicastGroups.contains(datagram.destination.host) {
                    sub.continuation.yield(datagram)
                }
            } else {
                if sub.endpoint == datagram.destination
                    || (sub.endpoint.host == "0.0.0.0" && sub.endpoint.port == datagram.destination.port) {
                    sub.continuation.yield(datagram)
                }
            }
        }
    }
}

// MARK: - POSIX UDP Socket & SLPServiceAgent (non-WASI)

#if !os(WASI)

private let slpSALogger = Logger(label: "com.codebutler.aftertalk.slp.sa")

public enum SLPAgentError: Error, LocalizedError, Sendable {
    case socketFailed(operation: String, errno: Int32)
    case invalidAddress(String)

    public var errorDescription: String? {
        switch self {
        case .socketFailed(let op, let code):
            let msg = String(cString: strerror(code))
            return "SLP \(op) failed (errno \(code): \(msg))"
        case .invalidAddress(let msg):
            return "SLP invalid address: \(msg)"
        }
    }
}

/// Active non-loopback IPv4 interface enumeration helper for multicast membership & PRList matching.
public enum SLPNetworkInterfaceHelper {
    public static func localIPv4Addresses() -> [String] {
        var addrs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrs) == 0, let first = addrs else { return [] }
        defer { freeifaddrs(addrs) }

        var results: [String] = []
        var seen = Set<String>()
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            defer { ptr = current.pointee.ifa_next }
            let flags = Int(current.pointee.ifa_flags)
            guard (flags & Int(IFF_UP)) != 0, (flags & Int(IFF_LOOPBACK)) == 0 else { continue }
            guard let sa = current.pointee.ifa_addr, sa.pointee.sa_family == sa_family_t(AF_INET) else {
                continue
            }
            var sin = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            if inet_ntop(AF_INET, &sin.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                let ip = decodeCStringBuffer(buf)
                if !ip.hasPrefix("169.254.") && seen.insert(ip).inserted {
                    results.append(ip)
                }
            }
        }
        return results
    }

    static func activeMulticastInterfaceAddresses() -> [in_addr] {
        var addrs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrs) == 0, let first = addrs else { return [] }
        defer { freeifaddrs(addrs) }

        var results: [in_addr] = []
        var seen = Set<UInt32>()
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            defer { ptr = current.pointee.ifa_next }
            let flags = Int(current.pointee.ifa_flags)
            guard (flags & Int(IFF_UP)) != 0,
                  (flags & Int(IFF_LOOPBACK)) == 0,
                  (flags & Int(IFF_MULTICAST)) != 0 else { continue }
            guard let sa = current.pointee.ifa_addr, sa.pointee.sa_family == sa_family_t(AF_INET) else {
                continue
            }
            let sin = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            if seen.insert(sin.sin_addr.s_addr).inserted {
                results.append(sin.sin_addr)
            }
        }
        return results
    }

    static func formatIPv4(_ addr: in_addr) -> String {
        var copy = addr
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &copy, &buf, socklen_t(INET_ADDRSTRLEN)) != nil else {
            return "0.0.0.0"
        }
        return decodeCStringBuffer(buf)
    }

    private static func decodeCStringBuffer(_ buf: [CChar]) -> String {
        let bytes = buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    static func isMulticastIPv4(_ addr: in_addr) -> Bool {
        let hostOrder = UInt32(bigEndian: addr.s_addr)
        // 224.0.0.0/4 -> top 4 bits == 0xE; 255.255.255.255 -> broadcast
        return (hostOrder & 0xF000_0000) == 0xE000_0000 || hostOrder == 0xFFFF_FFFF
    }
}

/// Low-level UDP socket for SLPServiceAgent supporting simultaneous SLPv1 & SLPv2 multicast
/// group membership, unicast replies, and destination multicast detection.
final class SLPServiceAgentSocket: @unchecked Sendable {
    struct ReceivedPacket: Sendable {
        let data: Data
        let peerHost: String
        let peerPort: UInt16
        let peerAddress: sockaddr_in
        let receivedViaMulticast: Bool
    }

    private let lock = NSLock()
    private var fd: Int32 = -1
    private var readSource: DispatchSourceRead?
    private let readQueue = DispatchQueue(label: "com.codebutler.aftertalk.slp.sa.rx", qos: .userInitiated)
    private var joinedMemberships: [ip_mreq] = []
    private(set) var boundPort: UInt16 = 0

    func open(
        port: UInt16,
        multicastGroups: [String],
        onPacket: @escaping @Sendable (ReceivedPacket) -> Void
    ) throws {
        #if canImport(Darwin)
        let sockFD = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        #elseif canImport(Glibc)
        let sockFD = Glibc.socket(AF_INET, Int32(SOCK_DGRAM.rawValue), Int32(IPPROTO_UDP))
        #endif
        guard sockFD >= 0 else {
            throw SLPAgentError.socketFailed(operation: "socket", errno: errno)
        }

        do {
            var one: Int32 = 1
            guard setsockopt(sockFD, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                throw SLPAgentError.socketFailed(operation: "SO_REUSEADDR", errno: errno)
            }
            _ = setsockopt(sockFD, SOL_SOCKET, SO_REUSEPORT, &one, socklen_t(MemoryLayout<Int32>.size))
            _ = setsockopt(sockFD, SOL_SOCKET, SO_BROADCAST, &one, socklen_t(MemoryLayout<Int32>.size))

            // Request destination IPv4 address via ancillary control data so we know if SLPv1 came via multicast
            #if canImport(Darwin)
            _ = setsockopt(sockFD, IPPROTO_IP, IP_RECVDSTADDR, &one, socklen_t(MemoryLayout<Int32>.size))
            #elseif canImport(Glibc)
            _ = setsockopt(sockFD, Int32(IPPROTO_IP), IP_PKTINFO, &one, socklen_t(MemoryLayout<Int32>.size))
            #endif

            var bindAddr = sockaddr_in()
            #if canImport(Darwin)
            bindAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            #endif
            bindAddr.sin_family = sa_family_t(AF_INET)
            bindAddr.sin_port = port.bigEndian
            bindAddr.sin_addr = in_addr(s_addr: INADDR_ANY)

            let bindRes = withUnsafePointer(to: &bindAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    bind(sockFD, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bindRes == 0 else {
                throw SLPAgentError.socketFailed(operation: "bind(:\(port))", errno: errno)
            }

            // Read back actual bound port (supports port == 0 ephemeral binding in tests)
            var actualAddr = sockaddr_in()
            var actualLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let nameRes = withUnsafeMutablePointer(to: &actualAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    getsockname(sockFD, sa, &actualLen)
                }
            }
            let resolvedPort = (nameRes == 0) ? UInt16(bigEndian: actualAddr.sin_port) : port

            // Join multicast groups on every active IPv4 multicast interface (with INADDR_ANY fallback)
            let ifaceAddrs = SLPNetworkInterfaceHelper.activeMulticastInterfaceAddresses()
            var memberships: [ip_mreq] = []
            for groupStr in multicastGroups where !groupStr.isEmpty {
                var groupAddr = in_addr()
                guard inet_pton(AF_INET, groupStr, &groupAddr) == 1 else {
                    throw SLPAgentError.invalidAddress(groupStr)
                }
                var joinedAny = false
                for ifAddr in ifaceAddrs {
                    var mreq = ip_mreq(imr_multiaddr: groupAddr, imr_interface: ifAddr)
                    if setsockopt(sockFD, Int32(IPPROTO_IP), IP_ADD_MEMBERSHIP, &mreq, socklen_t(MemoryLayout<ip_mreq>.size)) == 0 {
                        memberships.append(mreq)
                        joinedAny = true
                    }
                }
                if !joinedAny {
                    var mreq = ip_mreq(imr_multiaddr: groupAddr, imr_interface: in_addr(s_addr: INADDR_ANY))
                    if setsockopt(sockFD, Int32(IPPROTO_IP), IP_ADD_MEMBERSHIP, &mreq, socklen_t(MemoryLayout<ip_mreq>.size)) == 0 {
                        memberships.append(mreq)
                    } else {
                        slpSALogger.debug("SLP could not join multicast group \(groupStr) (errno \(errno)); unicast still active")
                    }
                }
            }

            // Set non-blocking for DispatchSourceRead
            let flags = fcntl(sockFD, F_GETFL, 0)
            if flags >= 0 {
                _ = fcntl(sockFD, F_SETFL, flags | O_NONBLOCK)
            }

            let source = DispatchSource.makeReadSource(fileDescriptor: sockFD, queue: readQueue)
            source.setEventHandler { [weak self] in
                self?.drainReadable(sockFD: sockFD, onPacket: onPacket)
            }
            source.setCancelHandler {
                _ = close(sockFD)
            }

            lock.withLock {
                self.fd = sockFD
                self.joinedMemberships = memberships
                self.boundPort = resolvedPort
                self.readSource = source
            }
            source.resume()
        } catch {
            _ = close(sockFD)
            throw error
        }
    }

    func send(_ data: Data, to address: sockaddr_in) {
        let sockFD = lock.withLock { fd }
        guard sockFD >= 0 else { return }
        var dst = address
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            _ = withUnsafePointer(to: &dst) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    sendto(sockFD, base, data.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    func closeSocket() {
        let (sockFD, source, memberships) = lock.withLock { () -> (Int32, DispatchSourceRead?, [ip_mreq]) in
            let f = fd
            let s = readSource
            let m = joinedMemberships
            fd = -1
            readSource = nil
            joinedMemberships = []
            boundPort = 0
            return (f, s, m)
        }
        if sockFD >= 0 {
            for var mreq in memberships {
                _ = setsockopt(sockFD, Int32(IPPROTO_IP), IP_DROP_MEMBERSHIP, &mreq, socklen_t(MemoryLayout<ip_mreq>.size))
            }
        }
        if let source {
            source.cancel()
        } else if sockFD >= 0 {
            _ = close(sockFD)
        }
    }

    private func drainReadable(sockFD: Int32, onPacket: @Sendable (ReceivedPacket) -> Void) {
        var payloadBuf = [UInt8](repeating: 0, count: 4096)
        var controlBuf = [UInt8](repeating: 0, count: 128)

        while true {
            var peerAddr = sockaddr_in()
            var receivedMulticast = false

            let bytesRead: Int = payloadBuf.withUnsafeMutableBytes { dataRaw in
                controlBuf.withUnsafeMutableBytes { ctrlRaw in
                    withUnsafeMutablePointer(to: &peerAddr) { peerPtr in
                        var iov = iovec(iov_base: dataRaw.baseAddress, iov_len: dataRaw.count)
                        var msg = msghdr()
                        msg.msg_name = UnsafeMutableRawPointer(peerPtr)
                        msg.msg_namelen = socklen_t(MemoryLayout<sockaddr_in>.size)
                        msg.msg_iov = withUnsafeMutablePointer(to: &iov) { $0 }
                        msg.msg_iovlen = 1
                        msg.msg_control = ctrlRaw.baseAddress
                        msg.msg_controllen = .init(ctrlRaw.count)
                        let n = recvmsg(sockFD, &msg, 0)
                        if n > 0 {
                            receivedMulticast = Self.detectMulticastDestination(in: &msg)
                        }
                        return n
                    }
                }
            }

            if bytesRead <= 0 {
                let err = errno
                if err == EAGAIN || err == EWOULDBLOCK || err == EINTR {
                    break
                }
                break
            }

            let packetData = Data(payloadBuf[0..<bytesRead])
            let host = SLPNetworkInterfaceHelper.formatIPv4(peerAddr.sin_addr)
            let port = UInt16(bigEndian: peerAddr.sin_port)
            onPacket(ReceivedPacket(
                data: packetData,
                peerHost: host,
                peerPort: port,
                peerAddress: peerAddr,
                receivedViaMulticast: receivedMulticast
            ))
        }
    }

    private static func detectMulticastDestination(in msg: inout msghdr) -> Bool {
        guard msg.msg_control != nil, msg.msg_controllen >= MemoryLayout<cmsghdr>.size else {
            return false
        }
        let base = msg.msg_control!
        let end = base.advanced(by: Int(msg.msg_controllen))
        var ptr = base
        let hdrSize = MemoryLayout<cmsghdr>.size
        let align = MemoryLayout<UInt>.size

        func alignUp(_ n: Int) -> Int {
            (n + align - 1) & ~(align - 1)
        }

        while ptr.advanced(by: hdrSize) <= end {
            let hdr = ptr.assumingMemoryBound(to: cmsghdr.self).pointee
            let cmsgLen = Int(hdr.cmsg_len)
            guard cmsgLen >= hdrSize, ptr.advanced(by: cmsgLen) <= end else { break }
            let dataPtr = ptr.advanced(by: alignUp(hdrSize))
            let dataLen = cmsgLen - alignUp(hdrSize)

            #if canImport(Darwin)
            if hdr.cmsg_level == IPPROTO_IP && hdr.cmsg_type == IP_RECVDSTADDR && dataLen >= MemoryLayout<in_addr>.size {
                let dstAddr = dataPtr.assumingMemoryBound(to: in_addr.self).pointee
                return SLPNetworkInterfaceHelper.isMulticastIPv4(dstAddr)
            }
            #elseif canImport(Glibc)
            if hdr.cmsg_level == Int32(IPPROTO_IP) && hdr.cmsg_type == IP_PKTINFO && dataLen >= MemoryLayout<in_pktinfo>.size {
                let pktInfo = dataPtr.assumingMemoryBound(to: in_pktinfo.self).pointee
                return SLPNetworkInterfaceHelper.isMulticastIPv4(pktInfo.ipi_addr)
            }
            #endif

            let step = alignUp(cmsgLen)
            guard step > 0 else { break }
            ptr = ptr.advanced(by: step)
        }
        return false
    }
}

/// Server-side SLPv1 & SLPv2 Service Agent (SA).
/// Listens on UDP port 427 (joining `224.0.1.22` for SLPv1 and `239.255.255.253` for SLPv2)
/// and responds to `SrvRqst`, `SrvTypeRqst`, `AttrRqst`, and SLPv2 `SAAdvert` queries.
///
/// Designed for graceful startup: call `startGracefully()` when embedded inside `DSIServer` /
/// `AFPServerCore` so privileged-port or port-in-use errors log a warning without crashing.
public actor SLPServiceAgent {
    public let requestedPort: UInt16
    public let v1MulticastGroup: String
    public let v2MulticastGroup: String
    private let explicitLocalAddresses: [String]
    private let bus: SLPPacketBus?

    private var registrations: [String: SLPServiceRegistration] = [:]
    private var socket: SLPServiceAgentSocket?
    private var busSubscriptionID: UUID?
    private var busTask: Task<Void, Never>?

    /// True while the SA is actively listening on UDP or the injected test bus.
    public private(set) var isRunning: Bool = false

    /// Bound UDP port once listening (equals `requestedPort` unless `0` was requested).
    public private(set) var boundPort: UInt16 = 0

    /// Non-nil if `startGracefully()` failed to bind (e.g. EACCES / EADDRINUSE on port 427).
    public private(set) var lastStartError: String?

    public init(
        port: UInt16 = SLPConstants.port,
        v1MulticastGroup: String = SLPConstants.v1MulticastAddress,
        v2MulticastGroup: String = SLPConstants.v2MulticastAddress,
        localAddresses: [String] = [],
        bus: SLPPacketBus? = nil
    ) {
        self.requestedPort = port
        self.v1MulticastGroup = v1MulticastGroup
        self.v2MulticastGroup = v2MulticastGroup
        self.explicitLocalAddresses = localAddresses
        self.bus = bus
    }

    // MARK: - Extensible Service Registry

    /// Register (or update) a service in this Service Agent's registry.
    public func register(_ service: SLPServiceRegistration) {
        registrations[service.id] = service
    }

    /// Unregister a service by its `id`.
    public func unregister(id: String) {
        registrations.removeValue(forKey: id)
    }

    /// Remove all registered services.
    public func unregisterAll() {
        registrations.removeAll()
    }

    /// Snapshot of all currently registered services.
    public func registeredServices() -> [SLPServiceRegistration] {
        Array(registrations.values)
    }

    // MARK: - Lifecycle

    /// Start the Service Agent, throwing on socket bind failure.
    public func start() async throws {
        guard !isRunning else { return }
        lastStartError = nil

        if let bus {
            let effectivePort = requestedPort == 0 ? SLPConstants.port : requestedPort
            let host = explicitLocalAddresses.first ?? "0.0.0.0"
            let endpoint = SLPBusEndpoint(host: host, port: effectivePort)
            let groups: Set<String> = [v1MulticastGroup, v2MulticastGroup]
            let (subID, stream) = await bus.subscribe(endpoint: endpoint, multicastGroups: groups)
            self.busSubscriptionID = subID
            self.boundPort = effectivePort
            self.isRunning = true

            self.busTask = Task { [weak self] in
                for await dgram in stream {
                    guard let self else { break }
                    await self.handleBusDatagram(dgram, bus: bus, localEndpoint: endpoint)
                }
            }
            return
        }

        let sock = SLPServiceAgentSocket()
        let agent = self
        try sock.open(
            port: requestedPort,
            multicastGroups: [v1MulticastGroup, v2MulticastGroup]
        ) { received in
            Task {
                await agent.handleSocketPacket(received, socket: sock)
            }
        }
        self.socket = sock
        self.boundPort = sock.boundPort
        self.isRunning = true
        slpSALogger.info("SLP Service Agent listening on UDP port \(boundPort) (SLPv1 \(v1MulticastGroup), SLPv2 \(v2MulticastGroup))")
    }

    /// Start the Service Agent with graceful fallback: if UDP port 427 is unavailable
    /// (e.g. EACCES on Linux without privileges or EADDRINUSE), logs a warning and returns `false`
    /// without throwing or disrupting `DSIServer`.
    @discardableResult
    public func startGracefully() async -> Bool {
        do {
            try await start()
            return true
        } catch {
            lastStartError = error.localizedDescription
            isRunning = false
            slpSALogger.warning("SLP Service Agent could not bind UDP port \(requestedPort) (\(error.localizedDescription)); continuing without SLP")
            return false
        }
    }

    /// Stop the Service Agent and release sockets/multicast memberships.
    public func stop() async {
        guard isRunning || socket != nil || busSubscriptionID != nil else { return }
        isRunning = false
        boundPort = 0

        if let sock = socket {
            socket = nil
            sock.closeSocket()
        }
        if let task = busTask {
            busTask = nil
            task.cancel()
        }
        if let subID = busSubscriptionID, let bus {
            busSubscriptionID = nil
            await bus.unsubscribe(subID)
        }
        slpSALogger.info("SLP Service Agent stopped")
    }

    // MARK: - Request Dispatch

    private func effectiveLocalAddresses() -> Set<String> {
        if !explicitLocalAddresses.isEmpty {
            return Set(explicitLocalAddresses)
        }
        return Set(SLPNetworkInterfaceHelper.localIPv4Addresses())
    }

    private func handleSocketPacket(_ received: SLPServiceAgentSocket.ReceivedPacket, socket: SLPServiceAgentSocket) {
        guard isRunning else { return }
        guard let packet = try? SLPCodec.decode(received.data) else {
            slpSALogger.debug("Ignoring malformed SLP packet (\(received.data.count) bytes) from \(received.peerHost):\(received.peerPort)")
            return
        }
        let regs = Array(registrations.values)
        guard let reply = SLPServiceResponder.handleRequest(
            packet,
            registrations: regs,
            localAddresses: effectiveLocalAddresses(),
            receivedViaMulticast: received.receivedViaMulticast
        ) else {
            return
        }
        guard let encoded = try? SLPCodec.encode(reply) else { return }
        socket.send(encoded, to: received.peerAddress)
    }

    private func handleBusDatagram(
        _ datagram: SLPBusDatagram,
        bus: SLPPacketBus,
        localEndpoint: SLPBusEndpoint
    ) async {
        guard isRunning else { return }
        guard let packet = try? SLPCodec.decode(datagram.data) else { return }
        let regs = Array(registrations.values)
        guard let reply = SLPServiceResponder.handleRequest(
            packet,
            registrations: regs,
            localAddresses: effectiveLocalAddresses(),
            receivedViaMulticast: datagram.isMulticast
        ) else {
            return
        }
        guard let encoded = try? SLPCodec.encode(reply) else { return }
        await bus.send(SLPBusDatagram(
            data: encoded,
            source: localEndpoint,
            destination: datagram.source,
            isMulticast: false
        ))
    }
}

#endif // !os(WASI)
