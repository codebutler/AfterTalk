// ANATransport.swift
// AppleNetworkAssistant
//
// Unified datagram transport abstractions and implementations carrying 4-byte-header
// `NetCommander` packets identically over:
// 1. Native AppleTalk **DDP** on static socket `0x27` (39) with DDP protocol type `0xAF` (175)
//    (`PROC_600.bin` `FUN_100027a0`, `FUN_100032dc`).
// 2. IPv4 **UDP port `3283`** (`0x0CD3`, max 1450 B payload; `ARD Agent` `FUN_00006374`,
//    `PROC_600.bin` `FUN_10004a6c`).
//
// Authoritative reverse-engineered specifications (`docs/specs/appletalk/Apple_Network_Assistant_Protocol.md`):
// - Transport & Framing: `PROC_600.bin` `FUN_10001888`, `FUN_100027a0`, `FUN_100032dc`, `FUN_10004a6c`;
//   `ARD Agent` `FUN_0000584c`, `FUN_00006374`.

#if !os(WASI)
public import Foundation
import Dispatch
#else
import Foundation
#endif
import Utilities
import AppleTalkCore
import Logging

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// MARK: - Unified Datagram Transport Abstraction (DDP 0x27/0xAF & UDP 3283)

/// Carries Network Assistant's packets to one Mac and back.
///
/// They are the same over AppleTalk DDP (`socket 0x27`, `type 0xAF`) and UDP (`port 3283`).
public protocol ANADatagramTransport: Sendable {
    /// Transport family (`.appleTalkDDP` or `.udpIPv4`).
    var transportKind: ANATransportKind { get }
    /// Maximum NetCommander payload bytes (`582` over DDP, `1450` over UDP).
    var maxPayloadSize: Int { get }
    /// Local address encoded into `0x7D00` / `0x23` payloads.
    var localNetAddress: ANANetAddress { get }
    /// Send a single `NetCommander` datagram to the connected remote peer.
    func send(_ datagram: ANADatagram) async throws
    /// Receive the next `NetCommander` datagram from the remote peer, or `nil` when closed.
    func receive() async throws -> ANADatagram?
    /// Close the transport and release its socket.
    func close() async
}

/// Carries Network Assistant's packets over AppleTalk.
///
/// It uses socket `0x27` (39) and DDP type `0xAF` (175) (`PROC_600.bin` `FUN_100027a0 @ 0x100027a0`,
/// `FUN_100032dc @ 0x100032dc`).
internal final class ANADDPTransport: ANADatagramTransport, Sendable {
    let transportKind: ANATransportKind = .appleTalkDDP
    let maxPayloadSize: Int = ANAConstants.maxDDPPayloadSize
    let localNetAddress: ANANetAddress

    private let io: any AppleTalkDatagramIO
    private let localSocket: UInt8
    private let remoteAddress: AppleTalkAddress
    private let closeIOOnTeardown: Bool
    private let closed = Locked(false)

    init(
        io: any AppleTalkDatagramIO,
        localAddress: AppleTalkAddress,
        remoteAddress: AppleTalkAddress,
        closeIOOnTeardown: Bool
    ) {
        self.io = io
        self.localSocket = localAddress.socket
        self.remoteAddress = remoteAddress
        self.localNetAddress = .appleTalk(localAddress)
        self.closeIOOnTeardown = closeIOOnTeardown
    }

    func send(_ datagram: ANADatagram) async throws {
        guard !isClosed else { throw ANAClientError.sessionClosed }
        let wire = try ANAWireCodec.encodeDatagram(datagram, maxPayloadSize: maxPayloadSize)
        try await io.sendDDP(
            destination: remoteAddress,
            sourceSocket: localSocket,
            protocolType: ANAConstants.ddpProtocolType,
            payload: wire
        )
    }

    /// Receive the next `NetCommander` datagram (`protocolType == 0xAF`) on `localSocket`.
    ///
    /// Note on non-parking `RawFrameDevice` transports (macOS `BPFDevice`, Linux `AFPacketDevice`):
    /// `LocalAppleTalkService.readDDP()` returns `nil` whenever a single non-parking poll cycle
    /// yields no matching frame (not EOF). Continuing after a brief 5 ms sleep matches
    /// `MacIPGateway.runReadLoop` and `TimeLordServer.runReadLoop` and avoids spurious
    /// `ANAClientError.sessionClosed` failures on live BPF EtherTalk interfaces (`vmenet*`, `en*`).
    func receive() async throws -> ANADatagram? {
        while !isClosed && !Task.isCancelled {
            guard let raw = try await io.readDDP() else {
                // Short 250µs poll backoff keeps BPF capture drained during 512-byte
                // Classic ANA DDP screen-sharing bursts without pegging CPU when idle.
                try await Task.sleep(for: .microseconds(250))
                continue
            }
            // Filter strictly to DDP protocol type 0xAF (175) destined for our socket from remote peer.
            guard raw.protocolType == ANAConstants.ddpProtocolType else { continue }
            guard raw.destinationSocket == localSocket else { continue }
            if remoteAddress.node != 0xFF {
                guard raw.sourceNode == remoteAddress.node else { continue }
                if remoteAddress.network != 0 && raw.sourceNet != 0 && raw.sourceNet != remoteAddress.network {
                    continue
                }
            }
            do {
                return try ANAWireCodec.decodeDatagram(raw.payload)
            } catch {
                ANASession.logger.warning("DDP 0xAF decodeDatagram failed (rawLen=\(raw.payload.count), head=\(raw.payload.prefix(24).map { $0.hex(2) }.joined(separator: " "))): \(error)")
            }
        }
        return nil
    }

    func close() async {
        let shouldClose = closed.withLock { closed in
            guard !closed else { return false }
            closed = true
            return true
        }
        if shouldClose && closeIOOnTeardown {
            await io.close()
        }
    }

    private var isClosed: Bool { closed.withLock { $0 } }
}

#if !os(WASI)
/// A UDP socket for Network Assistant's packets.
///
/// They go to port `3283` (`0x0CD3`) and have at most `1450` bytes (`ARD Agent` `FUN_00006374 @ 0x00006374`,
/// `PROC_600.bin` `FUN_10004a6c @ 0x10004a6c`).
///
/// Uses non-blocking (`O_NONBLOCK`) BSD POSIX `SOCK_DGRAM` sockets driven by
/// `DispatchSource.makeReadSource` on a dedicated serial `DispatchQueue`, closing the file
/// descriptor strictly inside `setCancelHandler`. This guarantees zero blocking POSIX calls on
/// Swift's cooperative thread pool or `DispatchQueue.global()`, instant task cancellation, and
/// zero FD-close races under parallel test load on macOS and Linux.
///
/// `@unchecked` because `lock` also guards the file descriptor: nobody may send on it while it is closed.
public final class ANAUDPSocket: @unchecked Sendable {
    /// A single received UDP datagram buffered by the non-blocking read source.
    private struct BufferedDatagram: Sendable {
        let data: Data
        let sourceIPv4: UInt32
        let sourcePort: UInt16
    }

    /// An async waiter suspended inside `receiveOnceAsync(maxBytes:timeout:)`.
    private struct AsyncWaiter {
        let id: UInt64
        let maxBytes: Int
        let continuation: CheckedContinuation<(data: Data, sourceIPv4: UInt32, sourcePort: UInt16)?, any Error>
        let timer: (any DispatchSourceTimer)?
    }

    /// Shared serial queue driving all non-blocking `ANAUDPSocket` read sources and timers.
    private static let ioQueue = DispatchQueue(
        label: "com.codebutler.aftertalk.ana.udp.io",
        qos: .userInitiated
    )

    /// Client sockets that share one static local port, keyed by that port.
    ///
    /// `PROC 600` (`FUN_10004a6c @ 0x10004a6c`) always replies to static port `3283`, so every client
    /// socket must bind it (`SO_REUSEADDR`/`SO_REUSEPORT`). The kernel hands a unicast reply to only
    /// one of those sockets, whichever Mac it came from. The socket that reads a reply therefore
    /// passes it to every registered client socket that expects that source address.
    ///
    /// `@unchecked` because `routingLock` guards `members`, and is also held while a packet goes to its socket.
    private final class ClientPortRegistry: @unchecked Sendable {
        private struct Member {
            weak var socket: ANAUDPSocket?
        }

        /// Held while a shared-port datagram is read and routed, which keeps arrival order.
        /// Always taken before a socket's own `lock`, never after it.
        let routingLock = NSLock()
        private var members: [UInt16: [Member]] = [:]

        func register(_ socket: ANAUDPSocket) {
            routingLock.withLock {
                members[socket.boundPort, default: []].append(Member(socket: socket))
            }
        }

        /// Drops closed and released sockets from the list for `port`.
        func prune(port: UInt16) {
            // Keep the strong references alive until the lock is released: releasing the last one
            // runs `deinit` -> `closeSync()` -> `prune(port:)`.
            var retained: [ANAUDPSocket] = []
            routingLock.withLock {
                let open = (members[port] ?? []).filter { member in
                    guard let socket = member.socket else { return false }
                    retained.append(socket)
                    return !socket.isClosed
                }
                members[port] = open.isEmpty ? nil : open
            }
            withExtendedLifetime(retained) {}
        }

        /// Live sockets bound to `port`. Call only while holding `routingLock`, and keep the result
        /// alive until after it is released (see ``prune(port:)``).
        func socketsLocked(port: UInt16) -> [ANAUDPSocket] {
            (members[port] ?? []).compactMap(\.socket)
        }
    }

    private static let clientPorts = ClientPortRegistry()

    /// Upper bound on queued inbound datagrams per socket if no consumer is currently awaiting.
    private static let maxBufferedDatagrams = 256

    private let fd: Int32
    private let lock = NSLock()
    private var readSource: (any DispatchSourceRead)?
    private var closed = false
    private var buffered: [BufferedDatagram] = []
    private var waiters: [AsyncWaiter] = []
    private var cancelledBeforePark: Set<UInt64> = []
    private var nextWaiterID: UInt64 = 0
    /// Whether this socket shares its static local port with other client sockets.
    private let sharesClientPort: Bool
    /// The only source address this socket wants, or `nil` for any (broadcast discovery).
    private let expectedSourceIPv4: UInt32?
    /// Bound local IPv4 port (useful when binding ephemeral port `0`).
    public let boundPort: UInt16
    /// Bound local IPv4 address in host byte order.
    public let boundIPv4: UInt32

    /// Open and bind a non-blocking IPv4 UDP socket on `bindHost:bindPort` (pass `0` for an ephemeral port).
    public convenience init(bindHost: String = "0.0.0.0", bindPort: UInt16 = 0, allowBroadcast: Bool = true) throws {
        try self.init(
            bindHost: bindHost,
            bindPort: bindPort,
            allowBroadcast: allowBroadcast,
            sharesClientPort: false,
            expectedSourceIPv4: nil
        )
    }

    /// Designated initializer. `sharesClientPort` adds the socket to ``ClientPortRegistry`` so replies
    /// read by another client socket on the same port still reach it.
    private init(
        bindHost: String,
        bindPort: UInt16,
        allowBroadcast: Bool,
        sharesClientPort: Bool,
        expectedSourceIPv4: UInt32?
    ) throws {
        #if canImport(Darwin)
        let sockFD = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        #else
        let sockFD = Glibc.socket(AF_INET, Int32(SOCK_DGRAM.rawValue), Int32(IPPROTO_UDP))
        #endif
        guard sockFD >= 0 else {
            throw ANAClientError.transportError("Failed to create UDP socket (errno=\(errno))")
        }

        var yes: Int32 = 1
        // Only enable SO_REUSEADDR / SO_REUSEPORT when explicitly binding a static well-known
        // port (e.g. UDP 3283); OS-assigned ephemeral ports (`bindPort == 0`) remain exclusively owned
        // on both macOS and Linux.
        if bindPort != 0 {
            _ = unsafe setsockopt(sockFD, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            #if canImport(Darwin)
            _ = unsafe setsockopt(sockFD, SOL_SOCKET, SO_REUSEPORT, &yes, socklen_t(MemoryLayout<Int32>.size))
            #endif
        }
        if allowBroadcast {
            _ = unsafe setsockopt(sockFD, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))
        }

        // Configure O_NONBLOCK so recvfrom/sendto never block any GCD or Swift cooperative worker thread.
        let flags = fcntl(sockFD, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(sockFD, F_SETFL, flags | O_NONBLOCK)
        }

        var addr = sockaddr_in()
        #if canImport(Darwin)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = bindPort.bigEndian
        if bindHost.isEmpty || bindHost == "0.0.0.0" {
            addr.sin_addr.s_addr = INADDR_ANY
        } else {
            _ = unsafe anaWithCString(bindHost) { unsafe inet_pton(AF_INET, $0, &addr.sin_addr) }
        }

        let bindRes = unsafe anaWithSockAddr(&addr) { sa in
            unsafe bind(sockFD, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
        guard bindRes == 0 else {
            let err = errno
            _ = DarwinOrGlibcClose(sockFD)
            throw ANAClientError.transportError("Failed to bind UDP \(bindHost):\(bindPort) (errno=\(err))")
        }

        var actual = sockaddr_in()
        var actualLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = unsafe anaWithMutableSockAddr(&actual) { sa in
            unsafe getsockname(sockFD, sa, &actualLen)
        }

        self.fd = sockFD
        self.sharesClientPort = sharesClientPort
        self.expectedSourceIPv4 = expectedSourceIPv4
        self.boundPort = UInt16(bigEndian: actual.sin_port)
        self.boundIPv4 = UInt32(bigEndian: actual.sin_addr.s_addr)

        // Attach an event-driven kqueue/epoll DispatchSourceRead on `Self.ioQueue`, closing
        // `sockFD` strictly inside `setCancelHandler` once GCD deregisters the descriptor.
        // Capture only `closeLock` and `sockFD` (never `self`) so releasing `self` can never
        // invoke `deinit -> closeSync()` while `closeLock` is already held on `Self.ioQueue`.
        let source = DispatchSource.makeReadSource(fileDescriptor: sockFD, queue: Self.ioQueue)
        source.setEventHandler { [weak self] in
            self?.drainReadableSocket()
        }
        let closeLock = self.lock
        let capturedFD = sockFD
        source.setCancelHandler {
            // Serialize close(fd) against any concurrent non-blocking sendto() under `lock`.
            // `closeSync()` always sets `closed = true` under `lock` before calling `cancel()`.
            closeLock.withLock {
                _ = DarwinOrGlibcClose(capturedFD)
            }
        }
        self.readSource = source
        if sharesClientPort {
            Self.clientPorts.register(self)
        }
        source.resume()
    }

    deinit {
        closeSync()
    }

    /// Open an IPv4 UDP client socket suitable for Classic Mac ANA 3.6–4.0 / ARD 1.0–1.2
    /// NetCommander exchanges (`Remote Desktop Startup` `PROC 600` `FUN_10004a6c @ 0x10004a6c`,
    /// `docs/reverse-engineering/01-ana-ard.md` §2.3).
    ///
    /// Classic Mac `PROC 600` (`FUN_10004a6c`) always transmits UDP replies back to static port
    /// `3283` (`'UDP ' 128` = `0x0CD3`), ignoring the administrator's ephemeral UDP source port.
    /// When talking to a non-loopback workstation on port `3283` and `explicitBindPort == 0`,
    /// prefer binding local port `3283` (`SO_REUSEADDR`/`SO_REUSEPORT`), falling back to an
    /// ephemeral port only if port `3283` is unavailable.
    ///
    /// Several client sockets may be open at once (a live session plus discovery or status polling);
    /// each receives every reply from `remoteIPv4`, or from any host when it is a broadcast address.
    public static func openClientSocket(
        remoteIPv4: UInt32,
        remotePort: UInt16,
        explicitBindPort: UInt16 = 0,
        allowBroadcast: Bool = true
    ) throws -> ANAUDPSocket {
        let preferredPort = preferredClientBindPort(
            remoteIPv4: remoteIPv4,
            remotePort: remotePort,
            explicitBindPort: explicitBindPort
        )
        // In a network such as 192.168.1.0/25 the broadcast address does not end in 255.
        let isBroadcast = (remoteIPv4 & 0xFF) == 0xFF || SLPNetworkInterfaceHelper.localIPv4Subnets().contains {
            $0.netmask < 0xFFFF_FFFE && remoteIPv4 == $0.addressValue | ~$0.netmask
        }
        if preferredPort != 0,
           let staticSocket = try? ANAUDPSocket(
               bindHost: "0.0.0.0",
               bindPort: preferredPort,
               allowBroadcast: allowBroadcast,
               sharesClientPort: true,
               expectedSourceIPv4: isBroadcast ? nil : remoteIPv4
           ) {
            return staticSocket
        }
        return try ANAUDPSocket(bindPort: explicitBindPort, allowBroadcast: allowBroadcast)
    }

    /// Compute the local UDP bind port to attempt for a NetCommander client socket
    /// (`PROC 600` `FUN_10004a6c @ 0x10004a6c`: Classic Mac replies always target static port `3283`).
    public static func preferredClientBindPort(
        remoteIPv4: UInt32,
        remotePort: UInt16,
        explicitBindPort: UInt16 = 0
    ) -> UInt16 {
        if explicitBindPort != 0 {
            return explicitBindPort
        }
        let isLoopback = (remoteIPv4 >> 24) == 127
        if !isLoopback && remotePort == ANAConstants.udpPort {
            return ANAConstants.udpPort
        }
        return 0
    }

    /// Determine the local IPv4 interface address the OS routing table selects when sending UDP
    /// packets to `remoteIPv4:port`, without transmitting any packets on the wire.
    ///
    /// Required by Classic Mac `PROC 501` (`0x23 sub=1` `observerAddress` at bytes `+0..+9`):
    /// when a client binds `0.0.0.0:3283`, passing `0.0.0.0` as `observerAddress` causes
    /// Mac OS 9.2.2 `Remote Desktop Startup` to suppress or misdirect `0x03` framebuffer packets.
    public static func localIPv4ForRouting(to remoteIPv4: UInt32, port: UInt16) -> UInt32 {
        #if canImport(Darwin)
        let probeFD = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        #else
        let probeFD = Glibc.socket(AF_INET, Int32(SOCK_DGRAM.rawValue), Int32(IPPROTO_UDP))
        #endif
        guard probeFD >= 0 else { return 0 }
        defer { _ = DarwinOrGlibcClose(probeFD) }

        var dst = sockaddr_in()
        #if canImport(Darwin)
        dst.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        dst.sin_family = sa_family_t(AF_INET)
        dst.sin_port = port.bigEndian
        dst.sin_addr.s_addr = remoteIPv4.bigEndian

        let connRes = unsafe anaWithSockAddr(&dst) { sa in
            unsafe connect(probeFD, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
        guard connRes == 0 else { return 0 }

        var local = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRes = unsafe anaWithMutableSockAddr(&local) { sa in
            unsafe getsockname(probeFD, sa, &len)
        }
        guard nameRes == 0 else { return 0 }
        return UInt32(bigEndian: local.sin_addr.s_addr)
    }

    /// Async wrapper over ``resolveIPv4(_:)`` that parses IPv4 literals inline and dispatches
    /// blocking `getaddrinfo(3)` hostname lookups onto a non-cooperative GCD queue.
    public static func resolveIPv4Async(_ host: String) async throws -> UInt32 {
        if let parsed = IPv4Text.parse(host) {
            return parsed
        }
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    continuation.resume(returning: try Self.resolveIPv4(host))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Resolve an IPv4 dotted-quad or hostname string into a host-byte-order `UInt32`.
    public static func resolveIPv4(_ host: String) throws -> UInt32 {
        if let parsed = IPv4Text.parse(host) {
            return parsed
        }
        var hints = unsafe addrinfo()
        unsafe hints.ai_family = AF_INET
        #if canImport(Darwin)
        unsafe hints.ai_socktype = SOCK_DGRAM
        #else
        unsafe hints.ai_socktype = Int32(SOCK_DGRAM.rawValue)
        #endif
        var result: UnsafeMutablePointer<addrinfo>?
        let status = unsafe anaWithCString(host) { unsafe getaddrinfo($0, nil, &hints, &result) }
        guard status == 0, let info = unsafe result else {
            throw ANAClientError.transportError("Could not resolve IPv4 host '\(host)'")
        }
        defer { unsafe freeaddrinfo(info) }
        let sin = unsafe info.pointee.ai_addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { unsafe $0.pointee }
        return UInt32(bigEndian: sin.sin_addr.s_addr)
    }

    /// Send raw bytes to `(ipv4HostOrder, port)` using the non-blocking UDP socket.
    public func send(_ data: Data, toIPv4 ipv4: UInt32, port: UInt16) throws {
        var dest = sockaddr_in()
        #if canImport(Darwin)
        dest.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        dest.sin_family = sa_family_t(AF_INET)
        dest.sin_port = port.bigEndian
        dest.sin_addr.s_addr = ipv4.bigEndian

        // Serialize non-blocking sendto() against setCancelHandler's close(fd) under `lock`
        // so the file descriptor can never be closed or reused mid-syscall; retry EINTR so
        // signal interruption under parallel load never drops a datagram.
        let (sent, err): (Int, Int32) = try lock.withLock {
            guard !closed else { throw ANAClientError.sessionClosed }
            var n: Int = -1
            var lastErr: Int32 = 0
            for _ in 0..<4 {
                n = unsafe data.withUnsafeBytes { rawBuf in
                    unsafe anaWithSockAddr(&dest) { sa in
                        unsafe sendto(fd, rawBuf.baseAddress, rawBuf.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                if n >= 0 {
                    lastErr = 0
                    break
                }
                lastErr = errno
                if lastErr != EINTR {
                    break
                }
            }
            return (n, lastErr)
        }
        if sent < 0 {
            throw ANAClientError.transportError("UDP sendto failed (errno=\(err))")
        }
    }

    /// Pop the next buffered UDP datagram if one has already arrived, returning `nil` immediately
    /// when none is queued (non-blocking). Prefer ``receiveOnceAsync(maxBytes:timeout:)`` for
    /// event-driven async reception.
    public func receiveOnce(maxBytes: Int = 2048) throws -> (data: Data, sourceIPv4: UInt32, sourcePort: UInt16)? {
        if let item: BufferedDatagram = lock.withLock({
            buffered.isEmpty ? nil : buffered.removeFirst()
        }) {
            let slice = item.data.count <= maxBytes ? item.data : Data(item.data.prefix(maxBytes))
            return (slice, item.sourceIPv4, item.sourcePort)
        }
        if !isClosed {
            drainReadableSocket()
        }
        let item: BufferedDatagram? = lock.withLock {
            guard !buffered.isEmpty else { return nil }
            return buffered.removeFirst()
        }
        guard let item else { return nil }
        let slice = item.data.count <= maxBytes ? item.data : Data(item.data.prefix(maxBytes))
        return (slice, item.sourceIPv4, item.sourcePort)
    }

    /// Event-driven async UDP receive powered by `O_NONBLOCK` + `DispatchSource.makeReadSource`.
    ///
    /// Suspends without occupying any GCD or Swift cooperative worker thread until a datagram
    /// arrives, the optional `timeout` expires, the socket closes, or the calling task is
    /// cancelled (returning `nil` without discarding queued packets).
    public func receiveOnceAsync(
        maxBytes: Int = 2048,
        timeout: Duration? = nil
    ) async throws -> (data: Data, sourceIPv4: UInt32, sourcePort: UInt16)? {
        if Task.isCancelled { return nil }

        // Fast path: return an already-buffered datagram without allocating a continuation.
        let fastResult: (hit: Bool, item: BufferedDatagram?) = lock.withLock {
            if !buffered.isEmpty {
                return (true, buffered.removeFirst())
            }
            if closed {
                return (true, nil)
            }
            return (false, nil)
        }
        if fastResult.hit {
            guard let item = fastResult.item else { return nil }
            let slice = item.data.count <= maxBytes ? item.data : Data(item.data.prefix(maxBytes))
            return (slice, item.sourceIPv4, item.sourcePort)
        }

        // Opportunistically drain the non-blocking socket before parking a waiter so datagrams
        // that arrived before Linux `epoll` finished activating `DispatchSourceRead` are still
        // picked up immediately.
        drainReadableSocket()

        let waiterID: UInt64 = lock.withLock {
            nextWaiterID &+= 1
            return nextWaiterID
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                enum ParkDecision {
                    case immediate(BufferedDatagram?)
                    case parked
                }
                let decision: ParkDecision = lock.withLock {
                    if !buffered.isEmpty {
                        return .immediate(buffered.removeFirst())
                    }
                    if closed || cancelledBeforePark.remove(waiterID) != nil {
                        return .immediate(nil)
                    }
                    let timer: (any DispatchSourceTimer)?
                    if let timeout {
                        let ns = max(1_000_000, Int64(timeout.components.seconds) * 1_000_000_000
                            + Int64(timeout.components.attoseconds / 1_000_000_000))
                        let t = DispatchSource.makeTimerSource(queue: Self.ioQueue)
                        t.schedule(deadline: .now() + .nanoseconds(Int(min(ns, Int64(Int.max)))))
                        t.setEventHandler { [weak self] in
                            self?.drainReadableSocket()
                            self?.wakeWaiter(id: waiterID, result: .success(nil))
                        }
                        t.resume()
                        timer = t
                    } else {
                        timer = nil
                    }
                    waiters.append(AsyncWaiter(
                        id: waiterID,
                        maxBytes: maxBytes,
                        continuation: continuation,
                        timer: timer
                    ))
                    return .parked
                }

                switch decision {
                case .parked:
                    break
                case .immediate(let item):
                    if let item {
                        let slice = item.data.count <= maxBytes ? item.data : Data(item.data.prefix(maxBytes))
                        continuation.resume(returning: (slice, item.sourceIPv4, item.sourcePort))
                    } else {
                        continuation.resume(returning: nil)
                    }
                }
            }
        } onCancel: {
            self.wakeWaiter(id: waiterID, result: .success(nil), rememberIfUnparked: true)
        }
    }

    /// Close the UDP socket immediately, cancelling its `DispatchSourceRead` (which closes `fd`
    /// strictly inside `setCancelHandler`) and waking all suspended async receivers with `nil`.
    public func closeSync() {
        if sharesClientPort && !isClosed {
            // Hand over replies for other client sockets that are still in this kernel buffer.
            drainReadableSocket()
        }
        let (sourceToCancel, pendingWaiters): ((any DispatchSourceRead)?, [AsyncWaiter]) = lock.withLock {
            guard !closed else { return (nil, []) }
            closed = true
            let src = readSource
            readSource = nil
            let w = waiters
            waiters.removeAll()
            buffered.removeAll()
            cancelledBeforePark.removeAll()
            return (src, w)
        }

        for waiter in pendingWaiters {
            waiter.timer?.cancel()
            waiter.continuation.resume(returning: nil)
        }
        sourceToCancel?.cancel()
        if sharesClientPort {
            Self.clientPorts.prune(port: boundPort)
        }
    }

    public var isClosed: Bool { lock.withLock { closed } }

    /// Outcome of one non-blocking `recvfrom`.
    private enum ReadStep {
        case done
        case retry
        case received(BufferedDatagram)
        case fail(AsyncWaiter?, any Error)
    }

    /// Drain all immediately readable UDP datagrams from the non-blocking descriptor.
    ///
    /// Safe to invoke both from `DispatchSourceRead` on `Self.ioQueue` and opportunistically
    /// before parking/timing out in `receiveOnce`/`receiveOnceAsync`. Every `recvfrom` is
    /// non-blocking (`O_NONBLOCK`) and serialized with `close(fd)` and queue mutations under
    /// `lock` (plus the registry's `routingLock` for a shared client port) to preserve strict FIFO
    /// ordering, while waiter continuations are strictly resumed outside the locks.
    private func drainReadableSocket() {
        var buffer = [UInt8](repeating: 0, count: 2048)
        while true {
            // Declared outside the locked region so the last reference to a peer socket is never
            // released while `routingLock` is held.
            var recipients: [ANAUDPSocket] = []
            var deliveries: [AsyncWaiter] = []

            let step: ReadStep
            if sharesClientPort {
                step = Self.clientPorts.routingLock.withLock {
                    let step = lock.withLock { readOneLocked(into: &buffer) }
                    if case .received(let datagram) = step {
                        recipients = Self.clientPorts.socketsLocked(port: boundPort).filter {
                            $0.expectedSourceIPv4 == nil || $0.expectedSourceIPv4 == datagram.sourceIPv4
                        }
                        deliveries = recipients.compactMap { peer in
                            peer.lock.withLock { peer.enqueueLocked(datagram) }
                        }
                    }
                    return step
                }
            } else {
                step = lock.withLock {
                    let step = readOneLocked(into: &buffer)
                    if case .received(let datagram) = step, let waiter = enqueueLocked(datagram) {
                        deliveries = [waiter]
                    }
                    return step
                }
            }

            switch step {
            case .done:
                return
            case .retry:
                continue
            case .received(let datagram):
                for waiter in deliveries {
                    waiter.timer?.cancel()
                    let slice = datagram.data.count <= waiter.maxBytes
                        ? datagram.data
                        : Data(datagram.data.prefix(waiter.maxBytes))
                    waiter.continuation.resume(returning: (slice, datagram.sourceIPv4, datagram.sourcePort))
                }
            case .fail(let waiter, let failure):
                if let waiter {
                    waiter.timer?.cancel()
                    waiter.continuation.resume(throwing: failure)
                }
                return
            }
        }
    }

    /// Reads one datagram with a non-blocking `recvfrom`. Call only while holding `lock`.
    private func readOneLocked(into buffer: inout [UInt8]) -> ReadStep {
        guard !closed else { return .done }
        var sender = sockaddr_in()
        var senderLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let n: Int = unsafe anaWithMutableByteBuffer(&buffer) { bufPtr in
            unsafe anaWithMutableSockAddr(&sender) { sa in
                unsafe recvfrom(fd, bufPtr.baseAddress, bufPtr.count, 0, sa, &senderLen)
            }
        }
        if n < 0 {
            let err = errno
            // Retry EINTR rather than returning so Linux EPOLLET never drops edge readiness.
            if err == EINTR {
                return .retry
            }
            if err == EAGAIN || err == EWOULDBLOCK {
                return .done
            }
            let failure = ANAClientError.transportError("UDP recvfrom failed (errno=\(err))")
            return .fail(waiters.isEmpty ? nil : waiters.removeFirst(), failure)
        }
        return .received(BufferedDatagram(
            data: Data(buffer.prefix(n)),
            sourceIPv4: UInt32(bigEndian: sender.sin_addr.s_addr),
            sourcePort: UInt16(bigEndian: sender.sin_port)
        ))
    }

    /// Queues `datagram`, or returns the waiter that must be resumed with it once the locks are
    /// released. Call only while holding `lock`.
    private func enqueueLocked(_ datagram: BufferedDatagram) -> AsyncWaiter? {
        guard !closed else { return nil }
        if !waiters.isEmpty {
            return waiters.removeFirst()
        }
        if buffered.count >= Self.maxBufferedDatagrams {
            buffered.removeFirst()
        }
        buffered.append(datagram)
        return nil
    }

    private func wakeWaiter(
        id: UInt64,
        result: Result<(data: Data, sourceIPv4: UInt32, sourcePort: UInt16)?, any Error>,
        rememberIfUnparked: Bool = false
    ) {
        let waiter: AsyncWaiter? = lock.withLock {
            if let idx = waiters.firstIndex(where: { $0.id == id }) {
                return waiters.remove(at: idx)
            }
            if rememberIfUnparked && !closed {
                cancelledBeforePark.insert(id)
            }
            return nil
        }
        guard let waiter else { return }
        waiter.timer?.cancel()
        waiter.continuation.resume(with: result)
    }
}

private func DarwinOrGlibcClose(_ fd: Int32) -> Int32 {
    #if canImport(Darwin)
    return Darwin.close(fd)
    #else
    return Glibc.close(fd)
    #endif
}

@unsafe
private func anaWithSockAddr<T, R>(_ addr: inout T, _ body: (UnsafePointer<sockaddr>) throws -> R) rethrows -> R {
    #if compiler(>=6.4)
    return try withUnsafePointer(to: &addr) { ptr in
        try unsafe ptr.withMemoryRebound(to: sockaddr.self, capacity: 1, body)
    }
    #else
    return try unsafe withUnsafePointer(to: &addr) { ptr in
        try unsafe ptr.withMemoryRebound(to: sockaddr.self, capacity: 1, body)
    }
    #endif
}

@unsafe
private func anaWithMutableSockAddr<T, R>(_ addr: inout T, _ body: (UnsafeMutablePointer<sockaddr>) throws -> R) rethrows -> R {
    #if compiler(>=6.4)
    return try withUnsafeMutablePointer(to: &addr) { ptr in
        try unsafe ptr.withMemoryRebound(to: sockaddr.self, capacity: 1, body)
    }
    #else
    return try unsafe withUnsafeMutablePointer(to: &addr) { ptr in
        try unsafe ptr.withMemoryRebound(to: sockaddr.self, capacity: 1, body)
    }
    #endif
}

@unsafe
private func anaWithMutableByteBuffer<R>(_ buffer: inout [UInt8], _ body: (UnsafeMutableRawBufferPointer) throws -> R) rethrows -> R {
    #if compiler(>=6.4)
    return try buffer.withUnsafeMutableBytes { raw in
        try unsafe body(raw)
    }
    #else
    return try unsafe buffer.withUnsafeMutableBytes { raw in
        try unsafe body(raw)
    }
    #endif
}

@unsafe
private func anaWithCString<R>(_ string: String, _ body: (UnsafePointer<CChar>) throws -> R) rethrows -> R {
    #if compiler(>=6.4)
    return try string.withCString { cStr in
        try unsafe body(cStr)
    }
    #else
    return try unsafe string.withCString { cStr in
        try unsafe body(cStr)
    }
    #endif
}

/// Connected IPv4 UDP transport bound to a remote NetCommander workstation (`host:3283`).
internal final class ANAUDPTransport: ANADatagramTransport, Sendable {
    let transportKind: ANATransportKind = .udpIPv4
    let maxPayloadSize: Int = ANAConstants.maxUDPPayloadSize
    let localNetAddress: ANANetAddress

    private let socket: ANAUDPSocket
    private let remoteIPv4: UInt32
    private let remotePort: UInt16

    convenience init(remoteHost: String, remotePort: UInt16 = ANAConstants.udpPort, bindPort: UInt16 = 0) throws {
        let resolvedIP = try ANAUDPSocket.resolveIPv4(remoteHost)
        try self.init(remoteIPv4: resolvedIP, remotePort: remotePort, bindPort: bindPort)
    }

    init(remoteIPv4: UInt32, remotePort: UInt16 = ANAConstants.udpPort, bindPort: UInt16 = 0) throws {
        self.remoteIPv4 = remoteIPv4
        self.remotePort = remotePort
        // Classic Mac ANA 4.0 / ARD 1.0–1.2 (`PROC 600` `FUN_10004a6c`) always replies to static
        // UDP port 3283 rather than the sender's ephemeral port, so bind 3283 for non-loopback targets.
        self.socket = try ANAUDPSocket.openClientSocket(
            remoteIPv4: remoteIPv4,
            remotePort: remotePort,
            explicitBindPort: bindPort,
            allowBroadcast: true
        )
        let effectiveLocalIP: UInt32 = socket.boundIPv4 != 0
            ? socket.boundIPv4
            : ANAUDPSocket.localIPv4ForRouting(to: remoteIPv4, port: remotePort)
        self.localNetAddress = .ipv4(address: effectiveLocalIP, port: socket.boundPort)
    }

    func send(_ datagram: ANADatagram) async throws {
        let wire = try ANAWireCodec.encodeDatagram(datagram, maxPayloadSize: maxPayloadSize)
        try socket.send(wire, toIPv4: remoteIPv4, port: remotePort)
    }

    func receive() async throws -> ANADatagram? {
        while !socket.isClosed && !Task.isCancelled {
            let result = try await socket.receiveOnceAsync(maxBytes: 2048)
            if let (data, srcIP, srcPort) = result {
                // Accept replies from the target host (or loopback in tests).
                if remoteIPv4 != 0xFFFF_FFFF && srcIP != remoteIPv4 {
                    continue
                }
                if srcPort != remotePort { continue }
                if let decoded = try? ANAWireCodec.decodeDatagram(data) {
                    return decoded
                }
            } else if socket.isClosed {
                return nil
            }
        }
        return nil
    }

    func closeSync() {
        socket.closeSync()
    }

    func close() async {
        socket.closeSync()
    }
}
#endif
