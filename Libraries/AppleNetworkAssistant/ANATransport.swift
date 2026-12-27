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
// Authoritative reverse-engineered specifications (`Documentation/AppleTalk/Apple_Network_Assistant_Protocol.md`):
// - Transport & Framing: `PROC_600.bin` `FUN_10001888`, `FUN_100027a0`, `FUN_100032dc`, `FUN_10004a6c`;
//   `ARD Agent` `FUN_0000584c`, `FUN_00006374`.

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
import Dispatch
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

/// Underlying datagram transport carrying 4-byte-header `NetCommander` packets
/// identically over AppleTalk DDP (`socket 0x27`, `type 0xAF`) or IPv4 UDP (`port 3283`).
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

/// Raw AppleTalk DDP transport on static socket `0x27` (39) with DDP protocol type `0xAF` (175)
/// (`PROC_600.bin` `FUN_100027a0 @ 0x100027a0`, `FUN_100032dc @ 0x100032dc`).
internal final class ANADDPTransport: ANADatagramTransport, @unchecked Sendable {
    let transportKind: ANATransportKind = .appleTalkDDP
    let maxPayloadSize: Int = ANAConstants.maxDDPPayloadSize
    let localNetAddress: ANANetAddress

    private let io: any AppleTalkDatagramIO
    private let localSocket: UInt8
    private let remoteAddress: AppleTalkAddress
    private let closeIOOnTeardown: Bool
    private let closeLock = NSLock()
    private var closed = false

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
        let shouldClose: Bool = closeLock.withLock {
            guard !closed else { return false }
            closed = true
            return true
        }
        if shouldClose && closeIOOnTeardown {
            await io.close()
        }
    }

    private var isClosed: Bool { closeLock.withLock { closed } }
}

#if !os(WASI)
/// IPv4 UDP datagram socket wrapper for NetCommander port `3283` (`0x0CD3`, max `1450` B payload;
/// `ARD Agent` `FUN_00006374 @ 0x00006374`, `PROC_600.bin` `FUN_10004a6c @ 0x10004a6c`).
///
/// Uses standard BSD POSIX `SOCK_DGRAM` sockets (`Darwin`/`Glibc`) with `SO_BROADCAST` and
/// short `SO_RCVTIMEO` polling so cancellation is immediate across both macOS and Linux.
public final class ANAUDPSocket: @unchecked Sendable {
    private let fd: Int32
    private let lock = NSLock()
    private var closed = false
    /// Bound local IPv4 port (useful when binding ephemeral port `0`).
    public let boundPort: UInt16
    /// Bound local IPv4 address in host byte order.
    public let boundIPv4: UInt32

    /// Open and bind an IPv4 UDP socket on `bindHost:bindPort` (pass `0` for an ephemeral port).
    public init(bindHost: String = "0.0.0.0", bindPort: UInt16 = 0, allowBroadcast: Bool = true) throws {
        #if canImport(Darwin)
        let sockFD = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        #else
        let sockFD = Glibc.socket(AF_INET, Int32(SOCK_DGRAM.rawValue), Int32(IPPROTO_UDP))
        #endif
        guard sockFD >= 0 else {
            throw ANAClientError.transportError("Failed to create UDP socket (errno=\(errno))")
        }

        var yes: Int32 = 1
        _ = unsafe setsockopt(sockFD, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        #if canImport(Darwin)
        _ = unsafe setsockopt(sockFD, SOL_SOCKET, SO_REUSEPORT, &yes, socklen_t(MemoryLayout<Int32>.size))
        #endif
        if allowBroadcast {
            _ = unsafe setsockopt(sockFD, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))
        }

        // Set 50ms receive timeout so background reader loops exit promptly on cancel/close.
        var tv = timeval(tv_sec: 0, tv_usec: 50_000)
        _ = unsafe setsockopt(sockFD, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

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
        self.boundPort = UInt16(bigEndian: actual.sin_port)
        self.boundIPv4 = UInt32(bigEndian: actual.sin_addr.s_addr)
    }

    deinit {
        closeSync()
    }

    /// Open an IPv4 UDP client socket suitable for Classic Mac ANA 3.6–4.0 / ARD 1.0–1.2
    /// NetCommander exchanges (`Remote Desktop Startup` `PROC 600` `FUN_10004a6c @ 0x10004a6c`,
    /// `Documentation/ReverseEngineering/01-ana-ard.md` §2.3).
    ///
    /// Classic Mac `PROC 600` (`FUN_10004a6c`) always transmits UDP replies back to static port
    /// `3283` (`'UDP ' 128` = `0x0CD3`), ignoring the administrator's ephemeral UDP source port.
    /// When talking to a non-loopback workstation on port `3283` and `explicitBindPort == 0`,
    /// prefer binding local port `3283` (`SO_REUSEADDR`/`SO_REUSEPORT`), falling back to an
    /// ephemeral port only if port `3283` is unavailable.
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
        if preferredPort != 0,
           let staticSocket = try? ANAUDPSocket(bindPort: preferredPort, allowBroadcast: allowBroadcast) {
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
        if let parsed = ANANetAddress.parseIPv4(host) {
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
        if let parsed = ANANetAddress.parseIPv4(host) {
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

    /// Send raw bytes to `(ipv4HostOrder, port)`.
    public func send(_ data: Data, toIPv4 ipv4: UInt32, port: UInt16) throws {
        guard !isClosed else { throw ANAClientError.sessionClosed }
        var dest = sockaddr_in()
        #if canImport(Darwin)
        dest.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        dest.sin_family = sa_family_t(AF_INET)
        dest.sin_port = port.bigEndian
        dest.sin_addr.s_addr = ipv4.bigEndian

        let sent: Int = unsafe data.withUnsafeBytes { rawBuf in
            unsafe anaWithSockAddr(&dest) { sa in
                unsafe sendto(fd, rawBuf.baseAddress, rawBuf.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if sent < 0 {
            throw ANAClientError.transportError("UDP sendto failed (errno=\(errno))")
        }
    }

    /// Receive a single UDP datagram (blocking up to `SO_RCVTIMEO = 50ms`), returning `nil` on timeout.
    public func receiveOnce(maxBytes: Int = 2048) throws -> (data: Data, sourceIPv4: UInt32, sourcePort: UInt16)? {
        guard !isClosed else { return nil }
        var buffer = [UInt8](repeating: 0, count: maxBytes)
        var sender = sockaddr_in()
        var senderLen = socklen_t(MemoryLayout<sockaddr_in>.size)

        let n: Int = unsafe anaWithMutableByteBuffer(&buffer) { bufPtr in
            unsafe anaWithMutableSockAddr(&sender) { sa in
                unsafe recvfrom(fd, bufPtr.baseAddress, bufPtr.count, 0, sa, &senderLen)
            }
        }
        if n < 0 {
            let err = errno
            if err == EAGAIN || err == EWOULDBLOCK || err == EINTR {
                return nil
            }
            if isClosed { return nil }
            throw ANAClientError.transportError("UDP recvfrom failed (errno=\(err))")
        }
        let ip = UInt32(bigEndian: sender.sin_addr.s_addr)
        let port = UInt16(bigEndian: sender.sin_port)
        return (Data(buffer.prefix(n)), ip, port)
    }

    /// Async wrapper over ``receiveOnce(maxBytes:)`` that runs the blocking `SO_RCVTIMEO`
    /// `recvfrom` call on a global `DispatchQueue` rather than Swift's bounded cooperative
    /// thread pool, preventing starvation on 3-core macOS runners under heavy parallel load.
    public func receiveOnceAsync(
        maxBytes: Int = 2048
    ) async throws -> (data: Data, sourceIPv4: UInt32, sourcePort: UInt16)? {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    continuation.resume(returning: try self.receiveOnce(maxBytes: maxBytes))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Close the UDP socket immediately.
    public func closeSync() {
        let shouldClose: Bool = lock.withLock {
            guard !closed else { return false }
            closed = true
            return true
        }
        if shouldClose {
            _ = DarwinOrGlibcClose(fd)
        }
    }

    public var isClosed: Bool { lock.withLock { closed } }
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
internal final class ANAUDPTransport: ANADatagramTransport, @unchecked Sendable {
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

    func close() async {
        socket.closeSync()
    }
}
#endif
