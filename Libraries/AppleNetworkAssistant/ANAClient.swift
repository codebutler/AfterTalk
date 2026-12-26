// ANAClient.swift
// AppleNetworkAssistant
//
// High-level async/await authentic `NetCommander` administrator client & session
// supporting BOTH:
// 1. Native AppleTalk **DDP** on static socket `0x27` (39) with DDP protocol type `0xAF` (175)
//    and NBP entity lookup for `"MLS 2.0"` (`PROC_600.bin` `FUN_100027a0`, `FUN_100032dc`).
// 2. IPv4 **UDP port `3283`** (`0x0CD3`, max 1450 B payload; `ARD Agent` `FUN_00006374`).
//
// Authoritative reverse-engineered specifications (`Documentation/AppleTalk/Apple_Network_Assistant_Protocol.md`):
// - Transport & Framing: `PROC_600.bin` `FUN_10001888`, `FUN_100027a0`, `FUN_100032dc`, `FUN_10004a6c`;
//   `ARD Agent` `FUN_0000584c`, `FUN_00006374`.
// - 4-Tier Auth (`0x7D01` -> `0x7D00` / `0x7D02`): `Remote Desktop` `FUN_0000b08c`.
// - Unauthenticated Beacons: `0x15` -> `0x06` (`FUN_0000e7a8`), `0x14` -> `0x01` (`FUN_000072fc`).
// - Screen Sharing & ARQ: `0x23` (`Handler_0x23`), `0x03` (`FUN_00003244`), `0x05` (`FUN_00035ea0`),
//   `0x20` (`FUN_00062de8` / `FUN_0001b568`).

#if os(WASI)
import FoundationEssentials
#else
import Foundation
import Dispatch
#endif
import AppleTalkCore
import Logging

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

private let anaLogger = Logger(label: "com.codebutler.aftertalk.ana")

// MARK: - Client Errors

/// High-level errors returned by `ANAClient` and `ANASession`.
public enum ANAClientError: Error, Sendable, Equatable, CustomStringConvertible {
    /// Workstation rejected the supplied administrator credentials during `0x7D01`/`0x7D00` handshake.
    case authenticationFailed(String)
    /// Remote agent returned a non-OK `Int16` status code inside a `0x0000` RPC reply.
    case remoteError(ANAStatusCode, String)
    /// Session or underlying datagram transport was closed.
    case sessionClosed
    /// Peer sent an unexpected opcode or malformed reply.
    case unexpectedResponse(UInt16)
    /// Request timed out waiting for the remote workstation to reply.
    case timeout(String)
    /// Transport-level socket / I/O failure.
    case transportError(String)
    /// Wire framing, crypto, or payload decoding error.
    case wireError(ANAWireError)

    public var description: String {
        switch self {
        case .authenticationFailed(let msg):
            return msg.isEmpty ? "Authentication failed (incorrect credentials)." : "Authentication failed: \(msg)"
        case .remoteError(let code, let detail):
            return detail.isEmpty ? "Workstation error: \(code)" : "Workstation error (\(code)): \(detail)"
        case .sessionClosed:
            return "Apple Network Assistant session closed."
        case .unexpectedResponse(let op):
            return "Unexpected NetCommander response opcode 0x\(String(op, radix: 16, uppercase: true))."
        case .timeout(let op):
            return "Timed out waiting for \(op)."
        case .transportError(let msg):
            return "NetCommander transport error: \(msg)"
        case .wireError(let err):
            return err.description
        }
    }
}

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
                ANASession.logger.warning("DDP 0xAF decodeDatagram failed (rawLen=\(raw.payload.count), head=\(raw.payload.prefix(24).map { String(format: "%02X", $0) }.joined(separator: " "))): \(error)")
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
        _ = setsockopt(sockFD, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        #if canImport(Darwin)
        _ = setsockopt(sockFD, SOL_SOCKET, SO_REUSEPORT, &yes, socklen_t(MemoryLayout<Int32>.size))
        #endif
        if allowBroadcast {
            _ = setsockopt(sockFD, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))
        }

        // Set 50ms receive timeout so background reader loops exit promptly on cancel/close.
        var tv = timeval(tv_sec: 0, tv_usec: 50_000)
        _ = setsockopt(sockFD, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        #if canImport(Darwin)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = bindPort.bigEndian
        if bindHost.isEmpty || bindHost == "0.0.0.0" {
            addr.sin_addr.s_addr = INADDR_ANY
        } else {
            _ = bindHost.withCString { inet_pton(AF_INET, $0, &addr.sin_addr) }
        }

        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(sockFD, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else {
            let err = errno
            _ = DarwinOrGlibcClose(sockFD)
            throw ANAClientError.transportError("Failed to bind UDP \(bindHost):\(bindPort) (errno=\(err))")
        }

        var actual = sockaddr_in()
        var actualLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &actual) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getsockname(sockFD, sa, &actualLen)
            }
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

        let connRes = withUnsafePointer(to: &dst) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                connect(probeFD, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connRes == 0 else { return 0 }

        var local = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRes = withUnsafeMutablePointer(to: &local) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getsockname(probeFD, sa, &len)
            }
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
        var hints = addrinfo()
        hints.ai_family = AF_INET
        #if canImport(Darwin)
        hints.ai_socktype = SOCK_DGRAM
        #else
        hints.ai_socktype = Int32(SOCK_DGRAM.rawValue)
        #endif
        var result: UnsafeMutablePointer<addrinfo>?
        let status = host.withCString { getaddrinfo($0, nil, &hints, &result) }
        guard status == 0, let info = result else {
            throw ANAClientError.transportError("Could not resolve IPv4 host '\(host)'")
        }
        defer { freeaddrinfo(info) }
        let sin = info.pointee.ai_addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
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

        let sent: Int = data.withUnsafeBytes { rawBuf in
            withUnsafePointer(to: &dest) { destPtr in
                destPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    sendto(fd, rawBuf.baseAddress, rawBuf.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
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

        let n: Int = buffer.withUnsafeMutableBytes { bufPtr in
            withUnsafeMutablePointer(to: &sender) { senderPtr in
                senderPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    recvfrom(fd, bufPtr.baseAddress, bufPtr.count, 0, sa, &senderLen)
                }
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

// MARK: - Live Screen Frame Stream Item

/// Snapshot emitted by `ANASession.startObserving` each time one or more `0x03` packets
/// update the remote framebuffer.
public struct ANAScreenFrame: Sendable {
    /// Latest packet sequence number.
    public let sequence: UInt32
    /// Updated RGBA8888 framebuffer snapshot ready for display or thumbnailing.
    public let framebuffer: ANAFramebuffer
    /// Number of tiles/rects applied in this update.
    public let appliedTileCount: Int

    public init(sequence: UInt32, framebuffer: ANAFramebuffer, appliedTileCount: Int) {
        self.sequence = sequence
        self.framebuffer = framebuffer
        self.appliedTileCount = appliedTileCount
    }
}

// MARK: - High-Level Authentic NetCommander Client

/// Apple Network Assistant (ANA 3.6–4.0) & Apple Remote Desktop (ARD 1.0–1.2) `NetCommander`
/// administrator client supporting:
/// - **AppleTalk DDP** on static socket `0x27` (39) with DDP type `0xAF` (175) & NBP `"MLS 2.0"`
/// - **IPv4 UDP** on port `3283` (`0x0CD3`) with subnet discovery (`0x15` → `0x06`)
/// - Unauthenticated workstation status beacons (`0x14` → `0x01`, 226 B)
/// - 4-tier `0x7D01` → `0x7D00` authentication (`"DHEX"` DH+AES-128-ECB, `0x006E`, Classic `Hash32`+`"Mike"`, ANA 3.x `Hash32`)
public enum ANAClient {

    // MARK: - AppleTalk NBP Discovery ("MLS 2.0")

    /// Discover Classic Macs advertising `"MLS 2.0"` over an `AppleTalkNode` via NBP lookup
    /// (`PROC_600.bin` `STR# 160` = `"MLS 2.0"`, *Inside AppleTalk* Ch. 7 pp. 7-9–7-17).
    public static func discoverClients(
        on node: AppleTalkNode,
        zone: String = ANAConstants.defaultNBPZone,
        nbpTypes: [String] = ANAConstants.knownNBPTypes,
        interface: String = "",
        timeout: Duration = .seconds(2),
        interval: Duration = .milliseconds(250)
    ) async throws -> [ANAClientEndpoint] {
        var byAddress: [AppleTalkAddress: ANAClientEndpoint] = [:]
        for nbpType in nbpTypes {
            let tuples = try await node.lookup(
                object: "=",
                type: nbpType,
                zone: zone,
                timeout: timeout,
                interval: interval
            )
            for tuple in tuples {
                let entity = NBPZoneEntity(tuple: tuple, resolvedZone: zone, interface: interface)
                let endpoint = ANAClientEndpoint(entity: entity)
                byAddress[entity.address] = endpoint
            }
        }
        return byAddress.values.sorted { $0.name.lowercased() < $1.name.lowercased() }
    }

    /// Discover ANA/ARD workstations advertising `"MLS 2.0"` across AppleTalk zones over any
    /// `AppleTalkDatagramIO` (EtherTalk, LToUDP, TashTalk, AURP, XPC Helper).
    public static func discoverClients(
        io: any AppleTalkDatagramIO,
        localAddress: AppleTalkAddress,
        replySocket: UInt8,
        router: AppleTalkRouterInfo?,
        zones: [String] = [],
        targetZone: String? = nil,
        nbpTypes: [String] = ANAConstants.knownNBPTypes,
        interface: String = "",
        timeout: Duration = .seconds(2)
    ) async throws -> [ANAClientEndpoint] {
        var byAddress: [AppleTalkAddress: ANAClientEndpoint] = [:]
        for nbpType in nbpTypes {
            let entities = try await AppleTalkZoneDiscovery.nbpLookupAcrossZones(
                io: io,
                localAddress: localAddress,
                replySocket: replySocket,
                router: router,
                zones: zones,
                object: "=",
                type: nbpType,
                targetZone: targetZone,
                interface: interface,
                timeout: timeout
            )
            for entity in entities {
                let endpoint = ANAClientEndpoint(entity: entity)
                byAddress[entity.address] = endpoint
            }
        }
        return byAddress.values.sorted { lhs, rhs in
            if lhs.zone != rhs.zone { return lhs.zone.lowercased() < rhs.zone.lowercased() }
            return lhs.name.lowercased() < rhs.name.lowercased()
        }
    }

    // MARK: - Unauthenticated UDP Subnet Discovery (`0x15` → `0x06`) & Status Polling (`0x14` → `0x01`)

    #if !os(WASI)
    /// Discover ANA 4.0 / ARD 1.0–1.2 workstations on an IPv4 subnet or target IP via
    /// unauthenticated `0x15` → `0x06` UDP port 3283 probes (`ARD Agent` `Handler_0x15 @ 0x0003a0f4`).
    public static func discoverUDPClients(
        targetHost: String = "255.255.255.255",
        port: UInt16 = ANAConstants.udpPort,
        immediate: Bool = true,
        timeout: Duration = .seconds(2)
    ) async throws -> [(endpoint: ANAClientEndpoint, discovery: ANADiscoveryReply)] {
        let targetIP = try await ANAUDPSocket.resolveIPv4Async(targetHost)
        // Classic Mac `PROC 600` (`FUN_10004a6c`) sends 0x06 discovery replies back to static UDP 3283.
        let sock = try ANAUDPSocket.openClientSocket(
            remoteIPv4: targetIP,
            remotePort: port,
            allowBroadcast: true
        )
        defer { sock.closeSync() }
        let probe = ANADatagram(
            handlerID: ANAOpcodes.discoveryProbe,
            payload: ANAWireCodec.encodeDiscoveryProbe(immediate: immediate)
        )
        let wire = try ANAWireCodec.encodeDatagram(probe, maxPayloadSize: ANAConstants.maxUDPPayloadSize)
        try sock.send(wire, toIPv4: targetIP, port: port)
        var lastProbeSent = ContinuousClock.now

        var resultsByKey: [String: (ANAClientEndpoint, ANADiscoveryReply)] = [:]
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline && !Task.isCancelled {
            let received = try await sock.receiveOnceAsync(maxBytes: 2048)
            guard let (raw, srcIP, srcPort) = received else {
                // Re-send the UDP discovery probe every 400 ms while waiting for an initial reply
                // so transient packet loss or listener startup jitter never stalls discovery.
                if resultsByKey.isEmpty, ContinuousClock.now - lastProbeSent >= .milliseconds(400) {
                    try? sock.send(wire, toIPv4: targetIP, port: port)
                    lastProbeSent = ContinuousClock.now
                }
                continue
            }
            guard let dgram = try? ANAWireCodec.decodeDatagram(raw) else { continue }

            let replyPayload: Data?
            if dgram.handlerID == ANAOpcodes.discoveryReply {
                replyPayload = dgram.payload
            } else if dgram.handlerID == ANAOpcodes.rpcReply,
                      let rpc = try? ANAWireCodec.decodeRPCReply(dgram.payload),
                      rpc.echoedOpcode == ANAOpcodes.discoveryProbe {
                replyPayload = rpc.body
            } else {
                replyPayload = nil
            }

            if let body = replyPayload, let disc = try? ANAWireCodec.decodeDiscoveryReply(body) {
                let hostStr = ANANetAddress.formatIPv4(srcIP)
                let ep = ANAClientEndpoint(
                    name: disc.computerName.isEmpty ? hostStr : disc.computerName,
                    host: hostStr,
                    port: srcPort
                )
                resultsByKey["\(hostStr):\(srcPort)"] = (ep, disc)
                // If probing a specific unicast host, return immediately upon first reply.
                if targetIP != 0xFFFF_FFFF && (targetIP & 0xFF) != 0xFF {
                    break
                }
            }
        }
        return resultsByKey.values.sorted { $0.0.name.lowercased() < $1.0.name.lowercased() }
    }

    /// Perform an unauthenticated `0x14` → `0x01` (226 B) workstation status poll over UDP port 3283
    /// (`ARD Agent` `Handler_0x14 @ 0x00009f88`, `FUN_000072fc @ 0x000072fc`).
    public static func pollStatusUDP(
        host: String,
        port: UInt16 = ANAConstants.udpPort,
        priority: UInt8 = 3,
        timeout: Duration = .seconds(3)
    ) async throws -> ANAWorkstationStatus {
        let remoteIP = try await ANAUDPSocket.resolveIPv4Async(host)
        let transport = try ANAUDPTransport(remoteIPv4: remoteIP, remotePort: port)
        defer { Task { await transport.close() } }
        return try await pollStatus(over: transport, priority: priority, timeout: timeout)
    }

    /// Send an authentic `0x1388` (`5000`) Wake-on-LAN Magic Packet (`106` bytes) over UDP port 3283
    /// (`Remote Desktop` `FUN_000145f4`).
    public static func sendWakeOnLAN(
        macAddress: [UInt8],
        broadcastHost: String = "255.255.255.255",
        port: UInt16 = ANAConstants.udpPort
    ) async throws {
        let payload = try ANAWireCodec.encodeWakeOnLAN(macAddress: macAddress)
        let dgram = ANADatagram(handlerID: ANAOpcodes.wakeOnLAN, payload: payload)
        let wire = try ANAWireCodec.encodeDatagram(dgram, maxPayloadSize: ANAConstants.maxUDPPayloadSize)
        let sock = try ANAUDPSocket(bindPort: 0, allowBroadcast: true)
        defer { sock.closeSync() }
        let ip = try await ANAUDPSocket.resolveIPv4Async(broadcastHost)
        // Remote Desktop sends the 106B WoL packet twice per `ard12_admin_send_summary.txt`.
        try sock.send(wire, toIPv4: ip, port: port)
        try sock.send(wire, toIPv4: ip, port: port)
    }
    #endif

    /// Perform an unauthenticated `0x14` → `0x01` (226 B) workstation status poll over AppleTalk DDP
    /// (`AppleTalkNode`, static socket `0x27`, DDP protocol type `0xAF`).
    public static func pollStatus(
        endpoint: ANAClientEndpoint,
        using node: AppleTalkNode,
        priority: UInt8 = 3,
        timeout: Duration = .seconds(3)
    ) async throws -> ANAWorkstationStatus {
        guard let targetAddr = endpoint.appleTalkAddress else {
            throw ANAClientError.transportError("Endpoint \(endpoint.name) is not an AppleTalk endpoint")
        }
        let socket = try await openDDPSocket(on: node)
        let transport = ANADDPTransport(
            io: socket,
            localAddress: socket.boundAddress,
            remoteAddress: targetAddr,
            closeIOOnTeardown: true
        )
        defer { Task { await transport.close() } }
        return try await pollStatus(over: transport, priority: priority, timeout: timeout)
    }

    /// Perform an unauthenticated `0x14` → `0x01` status poll over any `ANADatagramTransport`.
    internal static func pollStatus(
        over transport: any ANADatagramTransport,
        priority: UInt8 = 3,
        timeout: Duration = .seconds(3)
    ) async throws -> ANAWorkstationStatus {
        let req = ANADatagram(
            handlerID: ANAOpcodes.statusPoll,
            payload: ANAWireCodec.encodeStatusPoll(priority: priority)
        )
        try await transport.send(req)
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            let remaining = deadline - ContinuousClock.now
            let received = try await receiveWithTimeout(from: transport, timeout: remaining, operation: "0x01 workstation status")
            guard let dgram = received else { throw ANAClientError.sessionClosed }
            if dgram.handlerID == ANAOpcodes.statusReply {
                do {
                    return try ANAWireCodec.decodeWorkstationStatus(dgram.payload)
                } catch let wire as ANAWireError {
                    throw ANAClientError.wireError(wire)
                }
            }
        }
        throw ANAClientError.timeout("0x01 workstation status")
    }

    // MARK: - Authenticated Session Establishment (DDP & UDP)

    /// Connect and authenticate to a Classic Mac ANA/ARD workstation over an `AppleTalkNode`
    /// using raw DDP on static socket `0x27` (39) and DDP protocol type `0xAF` (175).
    public static func connect(
        to endpoint: ANAClientEndpoint,
        using node: AppleTalkNode,
        username: String = "",
        password: String = ANAConstants.defaultClassicPassword,
        adminName: String = "Administrator",
        preferredTier: ANAAuthTier? = nil,
        requestTimeout: Duration = .seconds(6)
    ) async throws -> ANASession {
        guard let targetAddr = endpoint.appleTalkAddress else {
            throw ANAClientError.transportError("Endpoint \(endpoint.name) is not an AppleTalk DDP endpoint")
        }
        let socket = try await openDDPSocket(on: node)
        let transport = ANADDPTransport(
            io: socket,
            localAddress: socket.boundAddress,
            remoteAddress: targetAddr,
            closeIOOnTeardown: true
        )
        return try await authenticate(
            transport: transport,
            endpoint: endpoint,
            username: username,
            password: password,
            adminName: adminName,
            preferredTier: preferredTier,
            requestTimeout: requestTimeout
        )
    }

    /// Connect and authenticate over an arbitrary `AppleTalkDatagramIO` (EtherTalk, LToUDP,
    /// TashTalk, AURP, or XPC Helper) using raw DDP (`protocolType = 0xAF`).
    public static func connect(
        to endpoint: ANAClientEndpoint,
        over io: any AppleTalkDatagramIO,
        localAddress: AppleTalkAddress,
        username: String = "",
        password: String = ANAConstants.defaultClassicPassword,
        adminName: String = "Administrator",
        preferredTier: ANAAuthTier? = nil,
        requestTimeout: Duration = .seconds(6),
        closeIOOnTeardown: Bool = false
    ) async throws -> ANASession {
        guard let targetAddr = endpoint.appleTalkAddress else {
            throw ANAClientError.transportError("Endpoint \(endpoint.name) is not an AppleTalk DDP endpoint")
        }
        let transport = ANADDPTransport(
            io: io,
            localAddress: localAddress,
            remoteAddress: targetAddr,
            closeIOOnTeardown: closeIOOnTeardown
        )
        return try await authenticate(
            transport: transport,
            endpoint: endpoint,
            username: username,
            password: password,
            adminName: adminName,
            preferredTier: preferredTier,
            requestTimeout: requestTimeout
        )
    }

    #if !os(WASI)
    /// Connect and authenticate to an ANA 4.0 or ARD 1.0–1.2 workstation over IPv4 **UDP port `3283`**.
    public static func connectUDP(
        host: String,
        port: UInt16 = ANAConstants.udpPort,
        name: String? = nil,
        username: String = "",
        password: String = ANAConstants.defaultClassicPassword,
        adminName: String = "Administrator",
        preferredTier: ANAAuthTier? = nil,
        requestTimeout: Duration = .seconds(6)
    ) async throws -> ANASession {
        let remoteIP = try await ANAUDPSocket.resolveIPv4Async(host)
        let transport = try ANAUDPTransport(remoteIPv4: remoteIP, remotePort: port)
        let endpoint = ANAClientEndpoint(name: name ?? host, host: host, port: port)
        return try await authenticate(
            transport: transport,
            endpoint: endpoint,
            username: username,
            password: password,
            adminName: adminName,
            preferredTier: preferredTier,
            requestTimeout: requestTimeout
        )
    }
    #endif

    /// Open authentic static DDP socket `0x27` (39) on `node`, falling back to a dynamic socket
    /// only if another local session on the same `AppleTalkNode` already holds `0x27`.
    internal static func openDDPSocket(on node: AppleTalkNode) async throws -> AppleTalkSocket {
        do {
            return try await node.openSocket(ANAConstants.ddpSocket)
        } catch AppleTalkNodeError.socketInUse {
            return try await node.openSocket()
        }
    }

    // MARK: - 4-Tier `0x7D01` → `0x7D00` Authentication Handshake

    /// Execute authentic `NetCommander` authentication (`0x7D01` → `0x7D00`) over `transport`
    /// (`Remote Desktop` `FUN_0000b08c @ 0x0000b08c`).
    ///
    /// Automatic fallback order when `preferredTier == nil`:
    /// - Over UDP/IPv4: `0x012D` (`"DHEX"`) → `0x006E` (ARD 1.0 `crypt`+SHA-1, if username non-empty) → `0x0001` (Classic ANA 4.0 / 3.x).
    /// - Over AppleTalk DDP: `0x0001` (Classic ANA 4.0 / 3.x) → `0x012D` (`"DHEX"`).
    internal static func authenticate(
        transport: any ANADatagramTransport,
        endpoint: ANAClientEndpoint,
        username: String,
        password: String,
        adminName: String,
        preferredTier: ANAAuthTier?,
        requestTimeout: Duration
    ) async throws -> ANASession {
        do {
            let tiersToTry: [ANAAuthTier]
            if let explicit = preferredTier {
                tiersToTry = [explicit]
            } else if transport.transportKind == .udpIPv4 {
                tiersToTry = [.ard12DHEX, .ard10CryptSHA1, .classicANA4]
            } else {
                tiersToTry = [.classicANA4, .ard12DHEX]
            }

            var lastError: Error = ANAClientError.authenticationFailed("No supported authentication tier negotiated.")

            for tier in tiersToTry {
                let challengeReq: ANAAuthChallengeRequest
                switch tier {
                case .ard12DHEX:
                    challengeReq = .dhex
                case .ard10CryptSHA1:
                    guard !username.isEmpty else { continue }
                    challengeReq = .ard10(username: username)
                case .classicANA4, .classicANA3:
                    challengeReq = .classic
                }

                // Step 1: Send 0x7D01 challenge/negotiation request and await 0x0000 reply echoing 0x7D01.
                let challengeDgram = ANADatagram(
                    handlerID: ANAOpcodes.authChallenge,
                    payload: ANAWireCodec.encodeAuthChallengeRequest(challengeReq)
                )
                let challengeReplyBody = try await sendHandshakeRPC(
                    challengeDgram,
                    expectOpcode: ANAOpcodes.authChallenge,
                    over: transport,
                    timeout: requestTimeout
                )
                let challengeReply = try ANAWireCodec.decodeAuthChallengeReply(challengeReplyBody, requested: challengeReq)

                // Step 2: Construct 0x7D00 login request & optional AES-128-ECB session cipher.
                let loginReq: ANAAuthLoginRequest
                let negotiatedTier: ANAAuthTier
                var sessionCipher: ANACrypto.AES128ECB? = nil

                switch challengeReply {
                case .error(let code):
                    if code == .unsupportedVersion {
                        lastError = ANAClientError.remoteError(code, "Auth tier \(tier) not supported by workstation")
                        continue // Fall back to next tier!
                    } else if code == .lockedOut {
                        throw ANAClientError.authenticationFailed("Workstation has no password set or is locked out (-6410).")
                    } else {
                        throw ANAClientError.authenticationFailed("Challenge rejected: \(code)")
                    }

                case .dhex(let generator, let serverPub):
                    let kp = ANACrypto.DiffieHellman.generateKeyPair(generator: generator)
                    let aesKey = ANACrypto.DiffieHellman.deriveAES128Key(peerPublicKey: serverPub, privateKey: kp.privateKey)
                    guard let cipher = ANACrypto.AES128ECB(key: aesKey) else {
                        throw ANAClientError.wireError(.cryptoError("Invalid derived AES-128 key"))
                    }
                    let encCreds = try ANAWireCodec.encryptDHEXCredentials(
                        username: username.isEmpty ? adminName : username,
                        password: password,
                        cipher: cipher
                    )
                    loginReq = .dhex(clientPublicKey: kp.publicKey, encryptedCredentials: encCreds, adminName: adminName)
                    negotiatedTier = .ard12DHEX
                    sessionCipher = cipher

                case .ard10(let salt, let challenge8):
                    guard let shaDigest = ANACrypto.ard10ChallengeResponse(
                        password: password,
                        salt2: salt,
                        challenge8: challenge8
                    ) else {
                        lastError = ANAClientError.authenticationFailed("UNIX crypt() unavailable on this platform for ARD 1.0 auth.")
                        continue
                    }
                    let (atU32, ipU32) = packedLocalAddresses(from: transport.localNetAddress)
                    loginReq = .ard10(
                        username: username,
                        sha1Digest: shaDigest,
                        adminName: adminName,
                        adminAppleTalk: atU32,
                        adminIPv4: ipU32
                    )
                    negotiatedTier = .ard10CryptSHA1

                case .classic(let version, let challenge):
                    // Authentic Classic Mac OS `Network Assistant Security` uppercases passwords before
                    // computing `Hash32` (verified live on Mac OS 8.1 ANA 4.0.3 `Network Assistant Preferences`
                    // `'mcp ' 1000` `+0x118`: `Hash32("AFTPASS1") == 0xF145BF53`). Populate slot 0 with the
                    // Classic uppercased hash and slot 1 with the exact-case hash so both real Classic ANA
                    // workstations and case-sensitive test/mock agents authenticate seamlessly.
                    let upperResponse = ANACrypto.classicChallengeResponse(
                        challenge: challenge,
                        password: password.uppercased()
                    )
                    let exactResponse = ANACrypto.classicChallengeResponse(
                        challenge: challenge,
                        password: password
                    )
                    let secondSlot = (exactResponse == upperResponse) ? 0 : exactResponse
                    let (atU32, ipU32) = packedLocalAddresses(from: transport.localNetAddress)
                    let useMike = (version == 100) && (preferredTier != .classicANA3)
                    loginReq = .classic(
                        candidateHashes: [upperResponse, secondSlot, 0, 0],
                        adminName: adminName,
                        adminAppleTalk: atU32,
                        adminIPv4: ipU32,
                        hasMikeTrailer: useMike
                    )
                    negotiatedTier = useMike ? .classicANA4 : .classicANA3
                }

                // Step 3: Send 0x7D00 login request and await 0x0000 reply echoing 0x7D00 (56 B body).
                let loginDgram = ANADatagram(
                    handlerID: ANAOpcodes.authLogin,
                    payload: ANAWireCodec.encodeAuthLoginRequest(loginReq)
                )
                let loginReplyBody = try await sendHandshakeRPC(
                    loginDgram,
                    expectOpcode: ANAOpcodes.authLogin,
                    over: transport,
                    timeout: requestTimeout
                )
                let loginReply = try ANAWireCodec.decodeLoginReply(loginReplyBody)
                guard loginReply.status == .ok else {
                    throw ANAClientError.authenticationFailed("Login rejected by workstation (\(loginReply.status)).")
                }

                let session = ANASession(
                    endpoint: endpoint,
                    transport: transport,
                    authTier: negotiatedTier,
                    loginReply: loginReply,
                    sessionCipher: sessionCipher,
                    requestTimeout: requestTimeout
                )
                await session.startReaderLoop()
                return session
            }

            await transport.close()
            throw lastError
        } catch let err as ANAWireError {
            await transport.close()
            throw ANAClientError.wireError(err)
        } catch {
            await transport.close()
            throw error
        }
    }

    /// Send a handshake datagram with automatic datagram retransmission (3 attempts) and await
    /// the matching `0x0000` RPC reply echoing `expectOpcode`.
    private static func sendHandshakeRPC(
        _ datagram: ANADatagram,
        expectOpcode: UInt16,
        over transport: any ANADatagramTransport,
        timeout: Duration
    ) async throws -> Data {
        let attempts = 3
        let perAttempt = timeout / attempts
        let overallDeadline = ContinuousClock.now.advanced(by: timeout)

        for attempt in 0..<attempts {
            try await transport.send(datagram)
            let attemptDeadline = min(overallDeadline, ContinuousClock.now.advanced(by: perAttempt))
            while ContinuousClock.now < attemptDeadline {
                let remaining = attemptDeadline - ContinuousClock.now
                do {
                    guard let incoming = try await receiveWithTimeout(
                        from: transport,
                        timeout: remaining,
                        operation: "0x\(String(expectOpcode, radix: 16)) reply"
                    ) else {
                        throw ANAClientError.sessionClosed
                    }
                    if incoming.handlerID == ANAOpcodes.rpcReply,
                       let rpc = try? ANAWireCodec.decodeRPCReply(incoming.payload),
                       rpc.echoedOpcode == expectOpcode {
                        return rpc.body
                    }
                } catch ANAClientError.timeout {
                    break // Retry on next attempt
                }
            }
            if attempt == attempts - 1 {
                throw ANAClientError.timeout("0x\(String(expectOpcode, radix: 16)) reply")
            }
        }
        throw ANAClientError.timeout("0x\(String(expectOpcode, radix: 16)) reply")
    }

    private static func receiveWithTimeout(
        from transport: any ANADatagramTransport,
        timeout: Duration,
        operation: String
    ) async throws -> ANADatagram? {
        guard timeout > .zero else { throw ANAClientError.timeout(operation) }
        return try await withThrowingTaskGroup(of: ANADatagram?.self) { group in
            group.addTask {
                try await transport.receive()
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw ANAClientError.timeout(operation)
            }
            defer { group.cancelAll() }
            return try await group.next() ?? nil
        }
    }

    private static func packedLocalAddresses(from addr: ANANetAddress) -> (appleTalk: UInt32, ipv4: UInt32) {
        switch addr {
        case .appleTalk(let at):
            let packed = (UInt32(at.network) << 16) | (UInt32(at.node) << 8) | UInt32(at.socket)
            return (packed, 0)
        case .ipv4(let ip, _):
            return (0, ip)
        default:
            return (0, 0)
        }
    }
}

// MARK: - Authenticated NetCommander Session Actor

/// An authenticated `NetCommander` session over AppleTalk DDP (`socket 0x27`, `type 0xAF`)
/// or IPv4 UDP (`port 3283`).
///
/// Demultiplexes:
/// - Synchronous RPC replies on `handlerID == 0x0000` (keyed by `echoedOpcode`)
/// - Unsolicited `0x01` workstation status replies & `0x2E` ping replies
/// - Live `0x03` screen-sharing streams (with automatic 32-packet `0x05` ACK/NACK selective-repeat ARQ)
/// - Unified `0x20` mouse & keyboard input (cleartext 40 B on Classic, AES-128-ECB 48 B on ARD 1.2 DHEX)
public actor ANASession {
    /// Remote workstation endpoint metadata.
    public nonisolated let endpoint: ANAClientEndpoint
    /// Authentication tier negotiated during `0x7D01` → `0x7D00`.
    public nonisolated let authTier: ANAAuthTier
    /// Authenticated session metadata returned in the 56-byte `0x7D00` reply.
    public nonisolated let loginReply: ANALoginReply
    /// Whether `0x20` keyboard/mouse input events are encrypted with AES-128-ECB (ARD 1.2 DHEX).
    public nonisolated var isInputEncrypted: Bool { sessionCipher != nil }

    private let transport: any ANADatagramTransport
    private let sessionCipher: ANACrypto.AES128ECB?
    private let requestTimeout: Duration

    private var readerTask: Task<Void, Never>?
    private var isClosed: Bool = false

    /// Pending RPC reply continuations keyed by echoed opcode (`handlerID == 0x0000`).
    private var pendingRPCs: [UInt16: [CheckedContinuation<Data, Error>]] = [:]
    /// Pending direct-opcode continuations (e.g., `0x01` status reply, `0x2E` ping reply).
    private var pendingDirect: [UInt16: [CheckedContinuation<Data, Error>]] = [:]

    /// Active screen-sharing state (`0x23` / `0x03` / `0x05`).
    private var activeScreenSessionID: UInt16 = 0
    private var activeScreenControlMode: ANAScreenControlMode = .observe
    private var screenFramebuffer: ANAFramebuffer?
    private var screenARQ: ANAScreenARQReceiver?
    private var screenStreamContinuation: AsyncStream<ANAScreenFrame>.Continuation?
    /// Classic `0x03 sub=2/3` per-batch received packet bitmap (`PROC_501.bin` `FUN_10002448`:
    /// bit `pktIdx` = `1 << pktIdx` for `pktIdx` in `0...min(31, lastPacketIndex)`).
    private var classicBatchFrameSeq: UInt32 = 0
    private var classicBatchReceivedMask: UInt32 = 0
    private var screenTilesApplied: Int = 0

    /// Strictly increasing per-session `0x20` input event sequence counter (starts at 2 per `Remote Desktop`).
    private var inputSequence: UInt32 = 2
    /// Deduplication transaction ID for `0x42` Open Application / Item.
    private var openItemTxID: UInt32 = 1

    internal init(
        endpoint: ANAClientEndpoint,
        transport: any ANADatagramTransport,
        authTier: ANAAuthTier,
        loginReply: ANALoginReply,
        sessionCipher: ANACrypto.AES128ECB?,
        requestTimeout: Duration
    ) {
        self.endpoint = endpoint
        self.transport = transport
        self.authTier = authTier
        self.loginReply = loginReply
        self.sessionCipher = sessionCipher
        self.requestTimeout = requestTimeout
    }

    deinit {
        readerTask?.cancel()
        screenStreamContinuation?.finish()
    }

    /// Whether the session is currently open.
    public var connected: Bool { !isClosed }

    /// Whether an opcode `0x23` screen-sharing observe/control stream is currently active.
    public var isObserving: Bool { activeScreenSessionID != 0 }

    /// The negotiated control mode (`.observe` vs `.control`) for the active screen stream.
    public var screenControlMode: ANAScreenControlMode { activeScreenControlMode }

    /// Snapshot of the latest composited remote framebuffer, if screen sharing has started.
    public var currentFramebuffer: ANAFramebuffer? { screenFramebuffer }

    /// Cumulative number of 32×32 tiles or legacy rects applied across the active screen session.
    public var totalScreenTilesApplied: Int { screenTilesApplied }

    /// Start the background datagram demultiplexing reader loop.
    internal func startReaderLoop() {
        guard readerTask == nil, !isClosed else { return }
        let xport = self.transport
        readerTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    guard let dgram = try await xport.receive() else {
                        await self?.handleTransportClosed(error: ANAClientError.sessionClosed)
                        return
                    }
                    await self?.dispatchIncoming(dgram)
                } catch {
                    await self?.handleTransportClosed(error: error)
                    return
                }
            }
        }
    }

    // MARK: - Status, Privileges, Inventory & Administration Opcodes

    /// Poll the workstation's live 226-byte status beacon (`0x14` → `0x01`; `FUN_000072fc`).
    public func pollStatus(priority: UInt8 = 3) async throws -> ANAWorkstationStatus {
        let req = ANADatagram(
            handlerID: ANAOpcodes.statusPoll,
            payload: ANAWireCodec.encodeStatusPoll(priority: priority)
        )
        let body = try await sendDirectRequest(req, expectHandlerID: ANAOpcodes.statusReply)
        do {
            return try ANAWireCodec.decodeWorkstationStatus(body)
        } catch let wire as ANAWireError {
            throw ANAClientError.wireError(wire)
        }
    }

    /// Query the authenticated administrator's granted `naprivs` bitmask (`0x12`; `Handler_0x12`).
    public func getPrivileges() async throws -> ANAPrivileges {
        let body = try await sendRPC(handlerID: ANAOpcodes.getPrivileges, payload: Data([0x00]))
        guard body.count >= 4 else {
            if let status = statusFromBody(body), status != .ok {
                throw ANAClientError.remoteError(status, "0x12 Get Privileges failed")
            }
            throw ANAClientError.wireError(.truncatedData(expected: 4, available: body.count))
        }
        return ANAPrivileges(rawValue: ANAWireCodec.readBE32(body, at: 0))
    }

    /// Fetch hardware & software inventory by issuing `0x16` System Information (and falling back
    /// to live `0x01` workstation status + `0x23 sub=9` display query when the agent sends only
    /// an immediate 2-byte `0x0000` ACK on `0x16`).
    public func fetchInventory() async throws -> ANAInventoryReport {
        let body = try await sendRPC(
            handlerID: ANAOpcodes.systemInfoReport,
            payload: ANAWireCodec.encodeSystemInfoRequest()
        )
        if let status = statusFromBody(body), status != .ok {
            throw ANAClientError.remoteError(status, "System Info report rejected")
        }
        if let detailed = ANAWireCodec.decodeInventoryReportBody(body) {
            return detailed
        }
        // Real OS X / Classic agents ACK `0x16` with 2-byte `0x0000` and stream async report
        // blocks; synthesize an authoritative inventory snapshot from `0x14`->`0x01` + `0x23 sub=9`.
        let status = try await pollStatus()
        let screenInfo = try? await queryScreenInfo()
        return ANAInventoryReport(status: status, screenInfo: screenInfo, endpoint: endpoint)
    }

    /// Send an administrator text message dialog to the workstation (`0x1E`; `naprivs & 0x80000001`).
    @discardableResult
    public func sendMessage(
        _ body: String,
        title: String = "Message from Administrator"
    ) async throws -> ANAStatusCode {
        let payload = ANAWireCodec.encodeSendMessage(ANAMessageRequest(title: title, body: body))
        return try await sendStatusRPC(handlerID: ANAOpcodes.sendMessage, payload: payload)
    }

    /// Engage (`locked = true`) or release (`locked = false`) the Screen Curtain (`0x1F`; `naprivs & 0x80000002`).
    @discardableResult
    public func setScreenLocked(
        _ locked: Bool,
        message: String = "Screen locked by Administrator."
    ) async throws -> ANAStatusCode {
        let payload = ANAWireCodec.encodeLockScreen(ANAScreenLockRequest(locked: locked, curtainMessage: message))
        let status = try await sendStatusRPC(handlerID: ANAOpcodes.lockScreen, payload: payload)
        if screenFramebuffer != nil {
            screenFramebuffer?.isScreenLocked = locked
        }
        return status
    }

    /// Execute an authentic `0x3D` Power Control action (`1`=Restart, `2`=ShutDown, `3`=ForceRestart,
    /// `4`=ForceShutDown, `5`=Wake, `6`=Sleep; `naprivs & 0x80000080`).
    @discardableResult
    public func performPowerAction(_ action: ANAPowerAction) async throws -> ANAStatusCode {
        let payload = ANAWireCodec.encodePowerControl(action)
        return try await sendStatusRPC(handlerID: ANAOpcodes.powerControl, payload: payload)
    }

    @discardableResult public func restart(force: Bool = false) async throws -> ANAStatusCode {
        try await performPowerAction(force ? .forceRestart : .restart)
    }

    @discardableResult public func shutDown(force: Bool = false) async throws -> ANAStatusCode {
        try await performPowerAction(force ? .forceShutDown : .shutDown)
    }

    @discardableResult public func sleep() async throws -> ANAStatusCode {
        try await performPowerAction(.sleep)
    }

    @discardableResult public func wake() async throws -> ANAStatusCode {
        try await performPowerAction(.wake)
    }

    /// Empty the workstation Trash (`0x26`; `naprivs & 0x80000040`).
    @discardableResult
    public func emptyTrash() async throws -> ANAStatusCode {
        try await sendStatusRPC(handlerID: ANAOpcodes.emptyTrash, payload: Data([0x00]))
    }

    /// Log out the current user on the workstation (`0x41`; `naprivs & 0x80000020`).
    @discardableResult
    public func logoutUser() async throws -> ANAStatusCode {
        try await sendStatusRPC(handlerID: ANAOpcodes.logoutUser, payload: Data([0x00]))
    }

    /// Open / launch an application or document on the workstation (`0x42`, 602 B; `naprivs & 0x80000020`).
    @discardableResult
    public func openApplication(_ name: String, path: String? = nil, useExactPath: Bool = false) async throws -> ANAStatusCode {
        let txID = openItemTxID
        openItemTxID &+= 1
        let req = ANAOpenItemRequest(
            applicationName: name,
            path: path ?? name,
            useExactPath: useExactPath,
            launchApplicationMode: true,
            transactionID: txID
        )
        let payload = ANAWireCodec.encodeOpenItem(req, maxSize: transport.maxPayloadSize)
        return try await sendStatusRPC(handlerID: ANAOpcodes.openApplication, payload: payload)
    }

    /// Rename the workstation (`0x0C`, 32 B Pascal `Str31`; `naprivs & 0x80000040`).
    @discardableResult
    public func renameComputer(_ newName: String) async throws -> ANAStatusCode {
        try await sendStatusRPC(handlerID: ANAOpcodes.renameWorkstation, payload: ANAWireCodec.encodeRename(newName))
    }

    /// Send a one-way `0x2C` keepalive touch to refresh the 120-second session idle timer.
    public func sendKeepalive() async throws {
        guard !isClosed else { throw ANAClientError.sessionClosed }
        try await transport.send(ANADatagram(handlerID: ANAOpcodes.keepalive, payload: Data([0x00])))
    }

    /// Measure round-trip latency with authentic `0x2D` → `0x2E` ping echo (`PROC_600.bin` `FUN_10005608`).
    public func ping(sequence: UInt16 = 1) async throws -> Duration {
        let start = ContinuousClock.now
        let payload = ANAWireCodec.encodePingRequest(sequence: sequence, timestampMicroseconds: 0)
        let reply = try await sendDirectRequest(
            ANADatagram(handlerID: ANAOpcodes.pingRequest, payload: payload),
            expectHandlerID: ANAOpcodes.pingReply
        )
        let elapsed = ContinuousClock.now - start
        guard reply.count >= 8 else {
            throw ANAClientError.wireError(.truncatedData(expected: 8, available: reply.count))
        }
        return elapsed
    }

    /// Send a raw `0x29` File Copy control packet and await its `0x0000` status reply.
    @discardableResult
    public func sendFileCopyControl(_ control: ANAFileCopyControl) async throws -> ANAStatusCode {
        let payload = ANAWireCodec.encodeFileCopyControl(control)
        return try await sendStatusRPC(handlerID: ANAOpcodes.fileCopyControl, payload: payload)
    }

    // MARK: - Screen Sharing (`0x23`, `0x03`, `0x05`) & Unified Input (`0x20`)

    /// Query the workstation's display QuickDraw `Rect`, color depth, busy state, and active
    /// viewers using `0x23 sub = 9` (`542` B; `ARD Agent` `Handler_0x23 @ 0x00012550`).
    public func queryScreenInfo() async throws -> ANAScreenShareControl {
        let payload = ANAWireCodec.encodeScreenControl(.queryDisplay())
        let body = try await sendRPC(handlerID: ANAOpcodes.screenControl, payload: payload)
        if body.count < ANAConstants.screenControlPacketSize, let status = statusFromBody(body), status != .ok {
            throw ANAClientError.remoteError(status, "Screen query rejected")
        }
        do {
            return try ANAWireCodec.decodeScreenControl(body)
        } catch let wire as ANAWireError {
            throw ANAClientError.wireError(wire)
        }
    }

    /// Negotiate and start an authentic `NetCommander` screen-sharing stream (`0x23 sub=9` → `sub=1`),
    /// returning an `AsyncStream<ANAScreenFrame>` fed by `0x03` tile/rect/CLUT packets with automatic
    /// 32-packet `0x05` selective-repeat ARQ ACK/NACK replies!
    public func startObserving(
        controlMode: ANAScreenControlMode = .observe,
        useTileProtocol: Bool? = nil,
        scaleToThumbnail: Bool = false,
        sessionID: UInt16 = 0x0032
    ) async throws -> AsyncStream<ANAScreenFrame> {
        guard !isClosed else { throw ANAClientError.sessionClosed }
        // Classic ANA 3.x / 4.0 agents (`PROC_500.bin` / `PROC_501.bin`) stream legacy
        // scanline rect (`0x03 sub=2/3`) + planar CLUT (`sub=5`) frames, whereas ARD 1.0+
        // (`ARD Agent`) supports 32×32 RGB555 tile streams (`sub=0/1`). Auto-select based on
        // the negotiated `authTier` unless explicitly overridden.
        let effectiveTileProtocol = useTileProtocol ?? (authTier != .classicANA4 && authTier != .classicANA3)

        // Step 1: Query remote display geometry (`0x23 sub = 9`).
        var info = try await queryScreenInfo()
        // If an orphaned observe session is still open (subcommandRaw == 1), stop it first.
        if info.subcommandRaw == ANAScreenShareSubcommand.startObserveControl.rawValue && info.sessionID != 0 {
            let stopPayload = ANAWireCodec.encodeScreenControl(.stop(sessionID: info.sessionID))
            _ = try? await sendStatusRPC(handlerID: ANAOpcodes.screenControl, payload: stopPayload)
            try? await Task.sleep(for: .milliseconds(300))
            info = try await queryScreenInfo()
        }
        guard !info.isBusy else {
            throw ANAClientError.remoteError(.busy, "Workstation screen is busy")
        }
        let width = max(1, info.bounds.width > 0 ? info.bounds.width : 640)
        let height = max(1, info.bounds.height > 0 ? info.bounds.height : 480)
        let fb = try ANAFramebuffer(width: width, height: height)

        screenStreamContinuation?.finish()
        let (stream, continuation) = AsyncStream.makeStream(
            of: ANAScreenFrame.self,
            bufferingPolicy: .bufferingNewest(8)
        )
        screenFramebuffer = fb
        screenARQ = ANAScreenARQReceiver(sessionID: sessionID)
        activeScreenSessionID = sessionID
        classicBatchFrameSeq = 0
        classicBatchReceivedMask = 0
        activeScreenControlMode = controlMode
        screenTilesApplied = 0
        screenStreamContinuation = continuation

        // Step 2: Send `0x23 sub = 1` (Start Observe / Control).
        let startCtrl = ANAScreenShareControl.start(
            sessionID: sessionID,
            controlMode: controlMode,
            bounds: ANAQuickDrawRect(x: 0, y: 0, width: width, height: height),
            useTileProtocol: effectiveTileProtocol,
            scaleToThumbnail: scaleToThumbnail,
            observerAddress: transport.localNetAddress
        )
        let startPayload = ANAWireCodec.encodeScreenControl(startCtrl)
        _ = try await sendStatusRPC(handlerID: ANAOpcodes.screenControl, payload: startPayload)
        return stream
    }

    /// Stop the active screen-sharing session (`0x23 sub = 3`) and finish the frame stream.
    public func stopObserving() async throws {
        let sid = activeScreenSessionID
        activeScreenSessionID = 0
        if !isClosed, sid != 0 {
            // Wait for the `0x0000` reply to `0x23 sub=3` BEFORE closing the stream so the
            // workstation cleanly ends the session and removes the observe indicator.
            let payload = ANAWireCodec.encodeScreenControl(.stop(sessionID: sid))
            _ = try? await sendStatusRPC(handlerID: ANAOpcodes.screenControl, payload: payload)
        }
        screenStreamContinuation?.finish()
        screenStreamContinuation = nil
        screenARQ = nil
    }

    /// Request an immediate full-screen or dirty-rectangle refresh (`0x23 sub = 0x0C`).
    public func requestDirtyRect(_ rect: ANAQuickDrawRect? = nil) async throws {
        guard !isClosed else { throw ANAClientError.sessionClosed }
        let targetRect: ANAQuickDrawRect
        if let rect {
            targetRect = rect
        } else if let fb = screenFramebuffer {
            targetRect = ANAQuickDrawRect(x: 0, y: 0, width: fb.width, height: fb.height)
        } else {
            targetRect = ANAQuickDrawRect(x: 0, y: 0, width: 640, height: 480)
        }
        let sid = activeScreenSessionID != 0 ? activeScreenSessionID : 0x0032
        let payload = ANAWireCodec.encodeScreenControl(.requestDirtyRect(sessionID: sid, rect: targetRect))
        try await transport.send(ANADatagram(handlerID: ANAOpcodes.screenControl, payload: payload))
    }

    /// Send an authentic opcode `0x20` unified mouse/keyboard input event (automatically
    /// cleartext 40 B on Classic tiers or AES-128-ECB 48 B on ARD 1.2 DHEX sessions!).
    public func sendInputEvent(_ event: ANAInputEvent) async throws {
        guard !isClosed else { throw ANAClientError.sessionClosed }
        let payload = try ANAWireCodec.encodeInputEvent(event, cipher: sessionCipher)
        try await transport.send(ANADatagram(handlerID: ANAOpcodes.inputEvent, payload: payload))
    }

    /// Convenience helper translating a high-level `ANAMouseEvent` into one (or two for double-click)
    /// authentic `0x20` input datagrams with monotonically increasing sequence numbers.
    public func sendMouseEvent(_ event: ANAMouseEvent) async throws {
        let events = event.toInputEvents(startingSequence: inputSequence)
        inputSequence &+= UInt32(events.count)
        for ev in events {
            try await sendInputEvent(ev)
        }
    }

    /// Convenience helper translating a high-level `ANAKeyEvent` into an authentic `0x20` input datagram.
    public func sendKeyEvent(_ event: ANAKeyEvent, at location: ANAQuickDrawPoint = ANAQuickDrawPoint(v: 0, h: 0)) async throws {
        let seq = inputSequence
        inputSequence &+= 1
        try await sendInputEvent(event.toInputEvent(location: location, sequence: seq))
    }

    /// Gracefully send `0x7D02` logout (one-way, 0 B payload) and close the transport.
    public func disconnect() async {
        guard !isClosed else { return }
        if activeScreenSessionID != 0 {
            let stopPayload = ANAWireCodec.encodeScreenControl(.stop(sessionID: activeScreenSessionID))
            try? await transport.send(ANADatagram(handlerID: ANAOpcodes.screenControl, payload: stopPayload))
        }
        try? await transport.send(ANADatagram(handlerID: ANAOpcodes.authLogout, payload: Data()))
        handleTransportClosed(error: ANAClientError.sessionClosed)
        await transport.close()
    }

    // MARK: - Private Demultiplexing, Retransmission & ARQ

    private func statusFromBody(_ body: Data) -> ANAStatusCode? {
        guard body.count >= 2 else { return nil }
        return ANAStatusCode(rawValue: Int16(bitPattern: ANAWireCodec.readBE16(body, at: 0)))
    }

    private func sendStatusRPC(handlerID: UInt16, payload: Data) async throws -> ANAStatusCode {
        let body = try await sendRPC(handlerID: handlerID, payload: payload)
        guard let status = statusFromBody(body) else {
            throw ANAClientError.wireError(.truncatedData(expected: 2, available: body.count))
        }
        guard status == .ok else {
            throw ANAClientError.remoteError(status, "Opcode 0x\(String(handlerID, radix: 16)) failed")
        }
        return status
    }

    private func sendRPC(handlerID: UInt16, payload: Data) async throws -> Data {
        try await sendExpecting(
            ANADatagram(handlerID: handlerID, payload: payload),
            isRPCReply: true,
            key: handlerID
        )
    }

    private func sendDirectRequest(_ datagram: ANADatagram, expectHandlerID: UInt16) async throws -> Data {
        try await sendExpecting(datagram, isRPCReply: false, key: expectHandlerID)
    }

    private func sendExpecting(
        _ datagram: ANADatagram,
        isRPCReply: Bool,
        key: UInt16
    ) async throws -> Data {
        guard !isClosed else { throw ANAClientError.sessionClosed }
        let timeout = self.requestTimeout
        let xport = self.transport

        let retryTask = Task { [weak self] in
            // Retransmit datagram once halfway through timeout in case of DDP/UDP packet loss.
            try? await Task.sleep(for: timeout / 2)
            guard !Task.isCancelled else { return }
            try? await xport.send(datagram)
            try? await Task.sleep(for: timeout / 2)
            guard !Task.isCancelled else { return }
            await self?.failOldestPending(
                isRPCReply: isRPCReply,
                key: key,
                error: ANAClientError.timeout("opcode 0x\(String(datagram.handlerID, radix: 16))")
            )
        }
        defer { retryTask.cancel() }

        return try await withCheckedThrowingContinuation { cont in
            if self.isClosed {
                cont.resume(throwing: ANAClientError.sessionClosed)
                return
            }
            if isRPCReply {
                self.pendingRPCs[key, default: []].append(cont)
            } else {
                self.pendingDirect[key, default: []].append(cont)
            }
            Task { [weak self] in
                do {
                    try await xport.send(datagram)
                } catch {
                    await self?.failOldestPending(isRPCReply: isRPCReply, key: key, error: error)
                }
            }
        }
    }

    private func failOldestPending(isRPCReply: Bool, key: UInt16, error: Error) {
        if isRPCReply {
            if var list = pendingRPCs[key], !list.isEmpty {
                let first = list.removeFirst()
                if list.isEmpty { pendingRPCs.removeValue(forKey: key) } else { pendingRPCs[key] = list }
                first.resume(throwing: error)
            }
        } else {
            if var list = pendingDirect[key], !list.isEmpty {
                let first = list.removeFirst()
                if list.isEmpty { pendingDirect.removeValue(forKey: key) } else { pendingDirect[key] = list }
                first.resume(throwing: error)
            }
        }
    }

    internal static let logger = Logger(label: "com.codebutler.aftertalk.ana.client")

    private func dispatchIncoming(_ datagram: ANADatagram) {
        Self.logger.trace("RX ANA handler=0x\(String(datagram.handlerID, radix: 16)) len=\(datagram.payload.count)")
        // 1. Synchronous RPC reply channel (`handlerID == 0x0000`).
        if datagram.handlerID == ANAOpcodes.rpcReply {
            guard let rpc = try? ANAWireCodec.decodeRPCReply(datagram.payload) else { return }
            if var list = pendingRPCs[rpc.echoedOpcode], !list.isEmpty {
                let cont = list.removeFirst()
                if list.isEmpty {
                    pendingRPCs.removeValue(forKey: rpc.echoedOpcode)
                } else {
                    pendingRPCs[rpc.echoedOpcode] = list
                }
                cont.resume(returning: rpc.body)
            }
            return
        }

        // 2. Direct-opcode request/reply waiters (`0x01` status, `0x2E` ping reply, etc.).
        if var list = pendingDirect[datagram.handlerID], !list.isEmpty {
            let cont = list.removeFirst()
            if list.isEmpty {
                pendingDirect.removeValue(forKey: datagram.handlerID)
            } else {
                pendingDirect[datagram.handlerID] = list
            }
            cont.resume(returning: datagram.payload)
            return
        }

        // 3. Incoming Ping probe (`0x2D` -> echo exact payload on `0x2E`; `ARD Agent`
        // `Handler_0x2d @ 0x0001e190`, `PROC_600.bin @ 0x10005200`). Classic ANA 4.0.3
        // sends three `0x2D` probes immediately after `0x23 sub=1` to verify liveness
        // and link speed before streaming `0x03` screen frames!
        if datagram.handlerID == ANAOpcodes.pingRequest {
            let reply = ANADatagram(handlerID: ANAOpcodes.pingReply, payload: datagram.payload)
            let xport = self.transport
            Task { try? await xport.send(reply) }
            return
        }

        // 4. Screen-sharing data stream (`0x03`) with automatic `0x05` selective-repeat ARQ.
        if datagram.handlerID == ANAOpcodes.screenData {
            handleIncomingScreenData(datagram.payload)
            return
        }
    }

    private func handleIncomingScreenData(_ payload: Data) {
        let pkt: ANAScreenPacket
        do {
            pkt = try ANAWireCodec.decodeScreenPacket(payload)
        } catch {
            Self.logger.warning("Failed to decode 0x03 screen packet (len=\(payload.count)): \(error)")
            return
        }
        guard var fb = screenFramebuffer else { return }

        switch pkt {
        case .tileStream(let sub, let sid, let seq, let cursor, let tileData, let splitCont, let splitTail):
            if var arq = screenARQ {
                let (ordered, arqReply) = arq.receiveTilePacket(
                    sequence: seq,
                    tileData: tileData,
                    splitContinueBytes: splitCont,
                    splitTailOffset: splitTail,
                    cursor: cursor
                )
                screenARQ = arq
                var totalTiles = 0
                for item in ordered {
                    let orderedPkt = ANAScreenPacket.tileStream(
                        subType: sub,
                        sessionID: sid,
                        packetSeq: item.sequence,
                        cursor: item.cursor,
                        tileData: item.data,
                        splitContinueBytes: item.splitContinueBytes,
                        splitTailOffset: item.splitTailOffset
                    )
                    do {
                        totalTiles += try fb.apply(orderedPkt)
                    } catch {
                        Self.logger.warning("Failed to apply tile packet seq=\(item.sequence) len=\(item.data.count) cont=\(item.splitContinueBytes) tail=\(item.splitTailOffset): \(error)")
                    }
                }
                screenFramebuffer = fb
                screenTilesApplied += totalTiles
                if !ordered.isEmpty {
                    screenStreamContinuation?.yield(
                        ANAScreenFrame(sequence: arq.lastInOrderSeq, framebuffer: fb, appliedTileCount: totalTiles)
                    )
                }
                if let reply = arqReply {
                    let replyDgram = ANADatagram(
                        handlerID: ANAOpcodes.screenARQ,
                        payload: ANAWireCodec.encodeARQPacket(reply)
                    )
                    let xport = self.transport
                    Task { try? await xport.send(replyDgram) }
                }
            } else {
                do {
                    let applied = try fb.apply(pkt)
                    screenFramebuffer = fb
                    screenTilesApplied += applied
                    screenStreamContinuation?.yield(
                        ANAScreenFrame(sequence: seq, framebuffer: fb, appliedTileCount: applied)
                    )
                } catch {
                    Self.logger.warning("Failed to apply tile packet seq=\(seq): \(error)")
                }
            }

        case .arqProbe(_, _, let latestSeq):
            if var arq = screenARQ {
                let reply = arq.handleProbe(latestSeq: latestSeq)
                screenARQ = arq
                let replyDgram = ANADatagram(
                    handlerID: ANAOpcodes.screenARQ,
                    payload: ANAWireCodec.encodeARQPacket(reply)
                )
                let xport = self.transport
                Task { try? await xport.send(replyDgram) }
            }

        case .legacyRect(let subType, let sid, _, _, let frameSeq, let pktIdx, let lastPktIdx, _, _, let endOfFrame, _, _, _):
            if frameSeq != classicBatchFrameSeq {
                classicBatchFrameSeq = frameSeq
                classicBatchReceivedMask = 0
            }
            if pktIdx < 32 {
                classicBatchReceivedMask |= (UInt32(1) << UInt32(pktIdx))
            }
            if let applied = try? fb.apply(pkt) {
                screenFramebuffer = fb
                if applied > 0 {
                    screenStreamContinuation?.yield(
                        ANAScreenFrame(sequence: fb.lastSequence, framebuffer: fb, appliedTileCount: applied)
                    )
                }
            }
            let expectedCount = min(32, Int(lastPktIdx) + 1)
            let expectedMask: UInt32 = expectedCount >= 32 ? 0xFFFF_FFFF : ((UInt32(1) << UInt32(expectedCount)) - 1)
            let batchComplete = (expectedMask & ~classicBatchReceivedMask) == 0
            // Acknowledge immediately at batch boundary (`pktIdx == lastPktIdx || endOfFrame`),
            // or as soon as a `sub=3` retransmission fills the final missing packet (`ARD Agent`
            // `Handler_0x03` line 220: `bVar12 = (*param_3 == 3)`).
            if pktIdx == lastPktIdx || endOfFrame || (subType == 3 && batchComplete) {
                sendClassicBatchARQ(sessionID: sid, frameSeq: frameSeq, lastPacketIndex: lastPktIdx)
            }

        case .clutUpdate(let sid, let frameSeq, let chunkIdx, let lastChunkIdx, _, _, _, _):
            if let applied = try? fb.apply(pkt) {
                screenFramebuffer = fb
                if applied > 0 {
                    screenStreamContinuation?.yield(
                        ANAScreenFrame(sequence: fb.lastSequence, framebuffer: fb, appliedTileCount: applied)
                    )
                }
            }
            if chunkIdx == lastChunkIdx {
                sendClassicFrameAck(sessionID: sid, frameSeq: frameSeq, lastPacketIndex: lastChunkIdx)
            }

        case .monoCursor, .colorCursor:
            // Per `ARD Agent` `Handler_0x03 case 0xb / 0xc`, cursor packets update cursor state
            // without sending an opcode `0x05` ARQ ACK.
            if let applied = try? fb.apply(pkt) {
                screenFramebuffer = fb
                screenTilesApplied += applied
                if applied > 0 {
                    screenStreamContinuation?.yield(
                        ANAScreenFrame(sequence: fb.lastSequence, framebuffer: fb, appliedTileCount: applied)
                    )
                }
            }

        case .flush(let sid, let frameSeq, let lastPktIdx):
            // Classic ANA 4.0 `PROC_501.bin` (`FUN_10002448`) sends a `sub=4` probe if our
            // batch ACK/NACK or the batch's last packet was lost. Reply with selective NACK
            // (`0x0012`) for any missing packets in the active `frameSeq`, or ACK (`0x0010`)
            // once the batch is complete (`ARD Agent` `Handler_0x03 case 4` -> `FUN_00035c24`).
            if frameSeq == classicBatchFrameSeq {
                sendClassicBatchARQ(sessionID: sid, frameSeq: frameSeq, lastPacketIndex: lastPktIdx)
            } else {
                sendClassicFrameAck(sessionID: sid, frameSeq: frameSeq, lastPacketIndex: lastPktIdx)
            }

        case .stop:
            screenStreamContinuation?.finish()
            screenStreamContinuation = nil

        case .keepalive:
            break
        }
    }

    /// Send an authentic 22-byte opcode `0x05` ACK (`0x0010`) or selective NACK (`0x0012`)
    /// for a Classic ANA 3.x/4.0 `sub=2/3` packet batch (`PROC_501.bin` `FUN_10002448`:
    /// `local_2c[0]` uses LSB-first `1 << pktIdx` for `pktIdx = 0...min(31, lastPacketIndex)`).
    private func sendClassicBatchARQ(sessionID: UInt16, frameSeq: UInt32, lastPacketIndex: UInt16) {
        let count = min(32, Int(lastPacketIndex) + 1)
        let expectedMask: UInt32 = count >= 32 ? 0xFFFF_FFFF : ((UInt32(1) << UInt32(count)) - 1)
        let missingMask = expectedMask & ~classicBatchReceivedMask
        let pkt = ANAARQPacket(
            sessionID: sessionID,
            sequence: frameSeq,
            lastPacketIndex: lastPacketIndex,
            status: missingMask == 0 ? .ack : .nack,
            missingBitmask: missingMask
        )
        let replyDgram = ANADatagram(
            handlerID: ANAOpcodes.screenARQ,
            payload: ANAWireCodec.encodeARQPacket(pkt)
        )
        let xport = self.transport
        Task { try? await xport.send(replyDgram) }
    }

    /// Send an authentic 22-byte opcode `0x05` cumulative ACK (`status = 0x0010`) for
    /// Classic ANA 3.x/4.0 frame-based updates (`sub=2/3/4/5`; `PROC_501.bin @ 0x10002448`).
    private func sendClassicFrameAck(sessionID: UInt16, frameSeq: UInt32, lastPacketIndex: UInt16) {
        let ack = ANAARQPacket(
            sessionID: sessionID,
            sequence: frameSeq,
            lastPacketIndex: lastPacketIndex,
            status: .ack
        )
        let replyDgram = ANADatagram(
            handlerID: ANAOpcodes.screenARQ,
            payload: ANAWireCodec.encodeARQPacket(ack)
        )
        let xport = self.transport
        Task { try? await xport.send(replyDgram) }
    }

    private func handleTransportClosed(error: Error) {
        guard !isClosed else { return }
        isClosed = true
        readerTask?.cancel()
        readerTask = nil

        let rpcs = pendingRPCs
        pendingRPCs.removeAll()
        for (_, list) in rpcs {
            for cont in list { cont.resume(throwing: error) }
        }
        let directs = pendingDirect
        pendingDirect.removeAll()
        for (_, list) in directs {
            for cont in list { cont.resume(throwing: error) }
        }

        screenStreamContinuation?.finish()
        screenStreamContinuation = nil
    }
}
