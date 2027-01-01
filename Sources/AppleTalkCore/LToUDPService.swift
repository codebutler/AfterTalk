// LToUDPService.swift
// AppleTalkCore
//
// Zero-privilege LocalTalk over UDP (LToUDP) multicast transport.
// Interoperates with Mini vMac, Snow, TashRouter, Basilisk II / SheepShaver
// LocalTalk bridges, and other LToUDP peers on 239.192.76.84:1954.
//
// Wire format (per LToUDP & Inside AppleTalk 2nd Ed., Ch. 1 & Ch. 4):
//   [4-byte big-endian Sender ID]
//   [1-byte LLAP dstNode][1-byte LLAP srcNode][1-byte LLAP type]
//   [0..600 bytes LLAP payload (no FCS)]
//
// LLAP type values:
//   0x01 = lapDDPShort (5-byte short DDP header + data)
//   0x02 = lapDDPLong  (13-byte extended DDP header + data)
//   0x81 = lapENQ      (node ID acquisition probe, dst == src == tentative)
//   0x82 = lapACK      (node ID collision reply, dst == src == owner)

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
import Dispatch
#endif
import Logging
import Utilities

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// MARK: - LToUDP Wire Constants & Framing (WASI-safe)

/// Multicast group, port and frame values of LocalTalk over UDP: LLAP frames in UDP datagrams, as Mini
/// vMac and TashRouter send them (LLAP: *Inside AppleTalk, 2nd Ed.*, Ch. 1).
public enum LToUDPConstants {
    /// Standard LToUDP IPv4 multicast group ("LT" = 76.84).
    public static let defaultMulticastGroup = "239.192.76.84"
    /// Standard LToUDP UDP port.
    public static let defaultPort: UInt16 = 1954

    /// LLAP packet types (Inside AppleTalk Ch. 1, p. 1-5).
    public static let lapDDPShort: UInt8 = 0x01
    public static let lapDDPLong: UInt8 = 0x02
    public static let lapENQ: UInt8 = 0x81
    public static let lapACK: UInt8 = 0x82
    public static let lapRTS: UInt8 = 0x84
    public static let lapCTS: UInt8 = 0x85

    /// 4-byte Sender ID + 3-byte LLAP header (dst, src, type).
    public static let headerSize = 7
    /// Maximum LLAP data field length (Inside AppleTalk Ch. 1, Appendix B).
    public static let maxLLAPPayload = 600

    /// Default dynamic node ID probe count & spacing.
    public static let defaultProbeCount = 10
    public static let defaultProbeInterval: Duration = .milliseconds(20)

    /// Interface URI scheme prefix used by Chooser / CLI / GUI.
    public static let interfacePrefix = "ltoudp://"

    /// Canonical interface string for a group/port pair.
    public static func interfaceString(
        group: String = defaultMulticastGroup,
        port: UInt16 = defaultPort
    ) -> String {
        "\(interfacePrefix)\(group):\(port)"
    }

    /// Parse `"ltoudp://group:port"`, `"ltoudp"`, or `"group:port"` into `(group, port)`.
    public static func parseSpec(_ spec: String) -> (group: String, port: UInt16)? {
        let trimmed = AURPConstants.trimWhitespace(spec)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.lowercased() == "ltoudp" {
            return (defaultMulticastGroup, defaultPort)
        }
        let body: String
        if trimmed.lowercased().hasPrefix(interfacePrefix) {
            body = String(trimmed.dropFirst(interfacePrefix.count))
        } else {
            body = trimmed
        }
        guard !body.isEmpty else {
            return (defaultMulticastGroup, defaultPort)
        }
        let parts = body.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        let host = String(parts[0])
        guard isIPv4Literal(host) else { return nil }
        if parts.count == 2 {
            guard let p = UInt16(parts[1]), p > 0 else { return nil }
            return (host, p)
        }
        return (host, defaultPort)
    }

    /// Whether `group` is an IPv4 multicast address, 224.0.0.0 to 239.255.255.255 (RFC 5771 §3).
    public static func isMulticastGroup(_ group: String) -> Bool {
        guard isIPv4Literal(group), let first = group.split(separator: ".").first.flatMap({ UInt8($0) }) else { return false }
        return (224...239).contains(first)
    }

    private static func isIPv4Literal(_ s: String) -> Bool {
        let octets = s.split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4 else { return false }
        return octets.allSatisfy { UInt8($0) != nil }
    }
}

/// Wire representation of a single LToUDP datagram.
public struct LToUDPPacket: Equatable, Sendable {
    public let senderID: UInt32
    public let destinationNode: UInt8
    public let sourceNode: UInt8
    public let lapType: UInt8
    public let payload: Data

    public init(
        senderID: UInt32,
        destinationNode: UInt8,
        sourceNode: UInt8,
        lapType: UInt8,
        payload: Data = Data()
    ) {
        self.senderID = senderID
        self.destinationNode = destinationNode
        self.sourceNode = sourceNode
        self.lapType = lapType
        self.payload = payload
    }

    /// The datagram that carries `frame` from the station `senderID`.
    public init(senderID: UInt32, frame: LLAPFrame) {
        self.init(
            senderID: senderID, destinationNode: frame.destinationNode, sourceNode: frame.sourceNode,
            lapType: frame.lapType, payload: frame.payload
        )
    }

    /// The LLAP frame in the datagram.
    public var frame: LLAPFrame {
        LLAPFrame(destinationNode: destinationNode, sourceNode: sourceNode, lapType: lapType, payload: payload)
    }

    /// Encode to wire bytes: `[4B BE senderID][dstNode][srcNode][lapType][payload]`.
    public func encode() -> Data {
        var data = Data(capacity: LToUDPConstants.headerSize + payload.count)
        data.append(UInt8((senderID >> 24) & 0xFF))
        data.append(UInt8((senderID >> 16) & 0xFF))
        data.append(UInt8((senderID >> 8) & 0xFF))
        data.append(UInt8(senderID & 0xFF))
        data.append(destinationNode)
        data.append(sourceNode)
        data.append(lapType)
        data.append(payload)
        return data
    }

    /// Decode from wire bytes. Returns `nil` if shorter than the 7-byte header.
    public static func decode(_ data: Data) -> LToUDPPacket? {
        guard data.count >= LToUDPConstants.headerSize else { return nil }
        let b = data.startIndex
        let senderID = (UInt32(data[b]) << 24)
            | (UInt32(data[b + 1]) << 16)
            | (UInt32(data[b + 2]) << 8)
            | UInt32(data[b + 3])
        let dstNode = data[b + 4]
        let srcNode = data[b + 5]
        let lapType = data[b + 6]
        let payload = data.count > LToUDPConstants.headerSize
            ? Data(data[(b + LToUDPConstants.headerSize)..<data.endIndex])
            : Data()
        return LToUDPPacket(
            senderID: senderID,
            destinationNode: dstNode,
            sourceNode: srcNode,
            lapType: lapType,
            payload: payload
        )
    }
}

// MARK: - Deterministic In-Process Multicast Packet Bus (for tests & loopback)

/// In-memory LToUDP multicast bus for deterministic unit & loopback testing
/// without touching real UDP multicast sockets. Delivers sent packets to ALL
/// attached subscribers (including the sender, exercising self-echo filtering).
public actor LToUDPPacketBus {
    private var subscribers: [UUID: AsyncStream<Data>.Continuation] = [:]

    public init() {}

    public func subscribe() -> (id: UUID, stream: AsyncStream<Data>) {
        let id = UUID()
        var captured: AsyncStream<Data>.Continuation!
        let stream = AsyncStream<Data> { continuation in
            captured = continuation
        }
        subscribers[id] = captured
        return (id, stream)
    }

    public func unsubscribe(_ id: UUID) {
        if let cont = subscribers.removeValue(forKey: id) {
            cont.finish()
        }
    }

    public func broadcast(_ packet: Data) {
        for cont in subscribers.values {
            cont.yield(packet)
        }
    }
}

// MARK: - LToUDPService (macOS & Linux userspace UDP multicast)

#if !os(WASI)

private let ltoUDPLogger = Logger(label: "com.codebutler.aftertalk.ltoudp")

/// Reasons a LocalTalk over UDP socket cannot be opened.
public enum LToUDPError: Error, LocalizedError, Sendable {
    case socketFailed(operation: String, errno: Int32)
    case invalidAddress(String)

    public var errorDescription: String? {
        switch self {
        case .socketFailed(let op, let code):
            let msg = unsafe String(cString: strerror(code))
            return "LToUDP \(op) failed (errno \(code): \(msg))"
        case .invalidAddress(let msg):
            return msg
        }
    }
}

/// Low-level POSIX UDP multicast socket wrapper using `DispatchSourceRead` for
/// zero-polling, sub-millisecond packet delivery on both macOS and Linux.
///
/// Joins the group on both the active LAN interface and `127.0.0.1` (`lo0`), follows when another LAN
/// interface becomes the active one or the first one comes up, and maintains a loopback multicast fallback sender so same-host LToUDP peers
/// (Mini vMac, Snow, GSport, TashRouter) continue to interoperate even when macOS Local
/// Network Privacy / Application Firewall drops `en0` multicast loopback or no LAN is up.
public final class LToUDPMulticastSocket: @unchecked Sendable {
    private let lock = NSLock()
    private var fd: Int32 = -1
    private var loopbackSendFD: Int32 = -1
    private var ownSenderIDPrefix: UInt32?
    private var defaultInterfaceLoopbackVerified = false
    private var readSource: (any DispatchSourceRead)?
    private let readQueue = DispatchQueue(label: "com.codebutler.aftertalk.ltoudp.rx", qos: .userInitiated)
    private var groupAddr = sockaddr_in()
    private var membership: MulticastMembership?
    private var interfaceTimer: (any DispatchSourceTimer)?
    private let wantedInterfaces: @Sendable (in_addr) -> Set<UInt32>

    public convenience init() {
        self.init(wantedInterfaces: MulticastInterfaces.loopbackAndSending(to:))
    }

    /// - Parameter wantedInterfaces: The indexes of the interfaces to listen on now. Tests pass their own.
    init(wantedInterfaces: @escaping @Sendable (in_addr) -> Set<UInt32>) {
        self.wantedInterfaces = wantedInterfaces
    }

    /// Bind the LToUDP multicast socket on `group:port` (`239.192.76.84:1954` by default),
    /// joining both the default LAN interface and `127.0.0.1` loopback, and start dispatching
    /// received datagrams via `onPacket`.
    ///
    /// Enables `SO_REUSEADDR` and `SO_REUSEPORT` only when `port != 0` so multiple LToUDP
    /// peers (e.g. Mini vMac + AfterTalk) can share well-known port `1954` while ephemeral
    /// `port == 0` bindings remain exclusively owned on Linux (`net/ipv4/udp.c` `udp_lib_get_port()`).
    public func open(group: String, port: UInt16, onPacket: @escaping @Sendable (Data) -> Void) throws {
        #if canImport(Darwin)
        let sockFD = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        #elseif canImport(Glibc)
        let sockFD = Glibc.socket(AF_INET, Int32(SOCK_DGRAM.rawValue), Int32(IPPROTO_UDP))
        #endif
        guard sockFD >= 0 else {
            throw LToUDPError.socketFailed(operation: "socket", errno: errno)
        }

        var loFD: Int32 = -1
        do {
            // Only enable SO_REUSEADDR + SO_REUSEPORT for explicit non-zero ports (e.g. LToUDP
            // port 1954 multicast sharing with Mini vMac/Basilisk II); leave both disabled on
            // ephemeral `port == 0` so Linux `udp_lib_get_port()` never collides concurrent sockets.
            if port != 0 {
                var reuse: Int32 = 1
                guard unsafe setsockopt(sockFD, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                    throw LToUDPError.socketFailed(operation: "SO_REUSEADDR", errno: errno)
                }

                // SO_REUSEPORT lets multiple LToUDP processes (e.g. Mini vMac + AfterTalk) share port 1954.
                var reusePort: Int32 = 1
                _ = unsafe setsockopt(sockFD, SOL_SOCKET, SO_REUSEPORT, &reusePort, socklen_t(MemoryLayout<Int32>.size))
            }

            var bindAddr = sockaddr_in()
            #if canImport(Darwin)
            bindAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            bindAddr.sin_family = sa_family_t(AF_INET)
            #elseif canImport(Glibc)
            bindAddr.sin_family = sa_family_t(AF_INET)
            #endif
            bindAddr.sin_port = port.bigEndian
            bindAddr.sin_addr = in_addr(s_addr: in_addr_t(INADDR_ANY).bigEndian)

            let bindRes = unsafe withSockAddr(&bindAddr) { sa -> Int32 in
                #if canImport(Darwin)
                unsafe Darwin.bind(sockFD, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                #elseif canImport(Glibc)
                unsafe Glibc.bind(sockFD, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                #endif
            }
            guard bindRes == 0 else {
                throw LToUDPError.socketFailed(operation: "bind", errno: errno)
            }

            guard var membership = MulticastMembership(group: group) else {
                throw LToUDPError.invalidAddress("Invalid LToUDP multicast group: \(group)")
            }
            let mcastAddr = membership.group

            // Join multicast on the default LAN interface (for remote LAN peers) AND on
            // 127.0.0.1 loopback (for same-host emulators when macOS Application Firewall /
            // Local Network Privacy drops `en0` multicast or when the host is offline).
            // `refreshInterfaces()` joins those that come up later.
            membership.update(on: sockFD, wanted: wantedInterfaces(mcastAddr))
            if membership.interfaces.isEmpty {
                ltoUDPLogger.warning("LToUDP cannot listen on any interface yet")
            }
            var loopbackAddr = in_addr(s_addr: in_addr_t(INADDR_LOOPBACK).bigEndian)

            // Enable multicast loopback so local emulators / processes on the same machine can communicate.
            #if canImport(Darwin)
            var loop: UInt8 = 1
            _ = unsafe setsockopt(sockFD, Int32(IPPROTO_IP), IP_MULTICAST_LOOP, &loop, socklen_t(MemoryLayout<UInt8>.size))
            var ttl: UInt8 = 1
            _ = unsafe setsockopt(sockFD, Int32(IPPROTO_IP), IP_MULTICAST_TTL, &ttl, socklen_t(MemoryLayout<UInt8>.size))
            #elseif canImport(Glibc)
            var loop: Int32 = 1
            _ = unsafe setsockopt(sockFD, Int32(IPPROTO_IP), IP_MULTICAST_LOOP, &loop, socklen_t(MemoryLayout<Int32>.size))
            var ttl: Int32 = 1
            _ = unsafe setsockopt(sockFD, Int32(IPPROTO_IP), IP_MULTICAST_TTL, &ttl, socklen_t(MemoryLayout<Int32>.size))
            #endif

            // Dedicated non-blocking loopback multicast sender (IP_MULTICAST_IF = 127.0.0.1).
            // Used automatically until/unless the default LAN interface is observed looping back
            // our own multicast frames, guaranteeing zero-config same-host delivery on macOS.
            do {
                #if canImport(Darwin)
                let candidateLo = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
                #elseif canImport(Glibc)
                let candidateLo = Glibc.socket(AF_INET, Int32(SOCK_DGRAM.rawValue), Int32(IPPROTO_UDP))
                #endif
                if candidateLo >= 0 {
                    let setIfRes = unsafe setsockopt(
                        candidateLo,
                        Int32(IPPROTO_IP),
                        IP_MULTICAST_IF,
                        &loopbackAddr,
                        socklen_t(MemoryLayout<in_addr>.size)
                    )
                    if setIfRes == 0 {
                        #if canImport(Darwin)
                        var loLoop: UInt8 = 1
                        var loTTL: UInt8 = 1
                        _ = unsafe setsockopt(candidateLo, Int32(IPPROTO_IP), IP_MULTICAST_LOOP, &loLoop, socklen_t(MemoryLayout<UInt8>.size))
                        _ = unsafe setsockopt(candidateLo, Int32(IPPROTO_IP), IP_MULTICAST_TTL, &loTTL, socklen_t(MemoryLayout<UInt8>.size))
                        #elseif canImport(Glibc)
                        var loLoop: Int32 = 1
                        var loTTL: Int32 = 1
                        _ = unsafe setsockopt(candidateLo, Int32(IPPROTO_IP), IP_MULTICAST_LOOP, &loLoop, socklen_t(MemoryLayout<Int32>.size))
                        _ = unsafe setsockopt(candidateLo, Int32(IPPROTO_IP), IP_MULTICAST_TTL, &loTTL, socklen_t(MemoryLayout<Int32>.size))
                        #endif
                        let loFlags = fcntl(candidateLo, F_GETFL, 0)
                        if loFlags >= 0 {
                            _ = fcntl(candidateLo, F_SETFL, loFlags | O_NONBLOCK)
                        }
                        loFD = candidateLo
                    } else {
                        #if canImport(Darwin)
                        Darwin.close(candidateLo)
                        #elseif canImport(Glibc)
                        Glibc.close(candidateLo)
                        #endif
                    }
                }
            }

            guard DatagramDestination.request(on: sockFD) else {
                throw LToUDPError.socketFailed(operation: "destination address option", errno: errno)
            }

            // Set non-blocking mode for DispatchSourceRead
            let currentFlags = fcntl(sockFD, F_GETFL, 0)
            guard currentFlags >= 0, fcntl(sockFD, F_SETFL, currentFlags | O_NONBLOCK) == 0 else {
                throw LToUDPError.socketFailed(operation: "fcntl(O_NONBLOCK)", errno: errno)
            }

            var dest = sockaddr_in()
            #if canImport(Darwin)
            dest.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            #endif
            dest.sin_family = sa_family_t(AF_INET)
            dest.sin_port = port.bigEndian
            dest.sin_addr = mcastAddr

            let loopbackIPBigEndian = in_addr_t(INADDR_LOOPBACK).bigEndian
            let source = DispatchSource.makeReadSource(fileDescriptor: sockFD, queue: readQueue)
            source.setEventHandler { [weak self] in
                var buf = [UInt8](repeating: 0, count: 2048)
                var control = DatagramDestination.controlBuffer()
                while true {
                    var peer = sockaddr_in()
                    var destination: in_addr?
                    let received = DatagramDestination.receive(
                        from: sockFD, into: &buf, control: &control, peer: &peer, destination: &destination
                    )
                    // LToUDP is multicast only. One sent to this computer's own address can come from
                    // any network that reaches it, past the multicast TTL of 1.
                    if received > 0, destination?.s_addr != mcastAddr.s_addr { continue }
                    if received > 0 {
                        // If our own multicast packet bounced back from a non-loopback interface,
                        // the host's default LAN interface loops multicast natively — disable the
                        // redundant loopback sender so local peers never see duplicate frames.
                        if received >= 4, peer.sin_addr.s_addr != loopbackIPBigEndian, let self {
                            let rxPrefix = (UInt32(buf[0]) << 24)
                                | (UInt32(buf[1]) << 16)
                                | (UInt32(buf[2]) << 8)
                                | UInt32(buf[3])
                            self.lock.withLock {
                                if self.ownSenderIDPrefix == rxPrefix {
                                    self.defaultInterfaceLoopbackVerified = true
                                }
                            }
                        }
                        onPacket(Data(buf.prefix(received)))
                    } else if received == 0 {
                        // Zero-byte UDP datagram: discard and keep draining.
                        continue
                    } else {
                        if errno == EINTR { continue }
                        break
                    }
                }
            }
            let capturedLoFD = loFD
            source.setCancelHandler {
                #if canImport(Darwin)
                Darwin.close(sockFD)
                if capturedLoFD >= 0 { Darwin.close(capturedLoFD) }
                #elseif canImport(Glibc)
                Glibc.close(sockFD)
                if capturedLoFD >= 0 { Glibc.close(capturedLoFD) }
                #endif
            }

            let timer = DispatchSource.makeTimerSource(queue: readQueue)
            timer.schedule(
                deadline: .now() + MulticastInterfaces.checkInterval,
                repeating: MulticastInterfaces.checkInterval, leeway: .milliseconds(500)
            )
            timer.setEventHandler { [weak self] in self?.refreshInterfaces() }

            lock.withLock {
                self.fd = sockFD
                self.loopbackSendFD = loFD
                self.ownSenderIDPrefix = nil
                self.defaultInterfaceLoopbackVerified = false
                self.groupAddr = dest
                self.membership = membership
                self.readSource = source
                self.interfaceTimer = timer
            }
            source.resume()
            timer.resume()
        } catch {
            #if canImport(Darwin)
            Darwin.close(sockFD)
            #elseif canImport(Glibc)
            Glibc.close(sockFD)
            #endif
            throw error
        }
    }

    /// Joins the group on the interfaces that packets go out on now, and leaves it on the others.
    func refreshInterfaces() {
        guard let group = lock.withLock({ membership?.group }) else { return }
        let wanted = wantedInterfaces(group)
        lock.withLock {
            guard fd >= 0, membership?.update(on: fd, wanted: wanted) == true else { return }
            // Whether the new interface hands our own packets back is not known.
            defaultInterfaceLoopbackVerified = false
            ltoUDPLogger.debug("LToUDP now listens on interfaces \(membership?.interfaces.sorted() ?? [])")
        }
    }

    /// Transmit an LToUDP datagram to the configured multicast group, using the `lo0` fallback
    /// sender when the default LAN interface has not been observed looping back multicast.
    public func send(_ data: Data) throws {
        let (sockFD, loFD, sendOnLoopback, dest) = lock.withLock { () -> (Int32, Int32, Bool, sockaddr_in) in
            if ownSenderIDPrefix == nil, data.count >= 4 {
                let b = data.startIndex
                ownSenderIDPrefix = (UInt32(data[b]) << 24)
                    | (UInt32(data[b + 1]) << 16)
                    | (UInt32(data[b + 2]) << 8)
                    | UInt32(data[b + 3])
            }
            return (fd, loopbackSendFD, !defaultInterfaceLoopbackVerified, groupAddr)
        }
        guard sockFD >= 0 else {
            throw AppleTalkIOError.deviceNotOpen
        }

        func sendOn(_ descriptor: Int32) -> (Int, Int32) {
            var target = dest
            while true {
                let n = unsafe data.withUnsafeBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return 0 }
                    return unsafe withSockAddr(&target) { sa in
                        #if canImport(Darwin)
                        return unsafe Darwin.sendto(descriptor, base, raw.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                        #elseif canImport(Glibc)
                        return unsafe Glibc.sendto(descriptor, base, raw.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                        #endif
                    }
                }
                if n >= 0 { return (n, 0) }
                let err = errno
                if err == EINTR { continue }
                return (n, err)
            }
        }

        let (sentMain, errMain) = sendOn(sockFD)
        var sentLo = -1
        var errLo: Int32 = 0
        if sendOnLoopback, loFD >= 0 {
            (sentLo, errLo) = sendOn(loFD)
        }
        // Transient send-buffer exhaustion on non-blocking multicast sockets behaves like a link drop.
        let isTransientMain = (errMain == EAGAIN || errMain == EWOULDBLOCK || errMain == ENOBUFS)
        if sentMain < 0, !isTransientMain, !sendOnLoopback, loFD >= 0 {
            // The LAN interface is gone, and with it the copies that programs on this computer got.
            lock.withLock { defaultInterfaceLoopbackVerified = false }
            (sentLo, errLo) = sendOn(loFD)
        }
        if sentMain < 0 && sentLo < 0 {
            let isTransientLo = (!sendOnLoopback || loFD < 0 || errLo == EAGAIN || errLo == EWOULDBLOCK || errLo == ENOBUFS)
            if !(isTransientMain && isTransientLo) {
                throw LToUDPError.socketFailed(operation: "sendto", errno: errMain)
            }
        }
    }

    deinit {
        close()
    }

    /// Close the multicast socket and cancel its read dispatch source.
    public func close() {
        let (sourceToCancel, timerToCancel) = lock.withLock {
            defer {
                readSource = nil
                interfaceTimer = nil
                membership = nil
                fd = -1
                loopbackSendFD = -1
            }
            return (readSource, interfaceTimer)
        }
        timerToCancel?.cancel()
        sourceToCancel?.cancel()
    }
}

/// Zero-privilege LocalTalk over UDP (`239.192.76.84:1954`) AppleTalk datagram service.
///
/// Conforms to `AppleTalkDatagramIO`, `AppleTalkSelfAddressingIO`, and
/// `AppleTalkRouterConfigurable` so `AFPClient`, `AFPServerCore`, `NBPBrowseService`,
/// and `AppleTalkZoneDiscovery` work out of the box with no root/BPF/Helper privileges.
public actor LToUDPService: AppleTalkDatagramIO, AppleTalkSelfAddressingIO, AppleTalkRouterConfigurable, LocalTalkEndNode {
    /// LocalTalk over UDP emulates a non-extended Phase 1/2 LocalTalk link (*Inside AppleTalk*, Ch. 4 p. 4-7).
    public nonisolated var isNonExtendedLocalTalk: Bool { true }
    public private(set) var group: String
    public private(set) var port: UInt16
    public let senderID: UInt32
    public let isServerNode: Bool
    private let prober: LLAPNodeProber
    private let preferShortDDP: Bool
    private var autoRespondToAEP: Bool
    private let bus: LToUDPPacketBus?

    private var socket: LToUDPMulticastSocket?
    private var busSubscriptionID: UUID?
    private var rxTask: Task<Void, Never>?
    private var socketStreamContinuation: AsyncStream<Data>.Continuation?

    private var isOpen = false

    /// Our address and router, and what we do with packets, as on TashTalk.
    private(set) var station = LocalTalkStation()

    // Newest dropped when full, like a full receive ring.
    private let received = DatagramQueue(capacity: DatagramQueue.serviceCapacity, whenFull: .dropNewest)

    /// Create an LToUDP transport service.
    ///
    /// - Parameters:
    ///   - group: Multicast group IPv4 address (default `239.192.76.84`).
    ///   - port: Multicast UDP port (default `1954`).
    ///   - isServerNode: If true, acquires dynamic node IDs in `128...254`; otherwise `1...127`.
    ///   - preferredNode: Optional initial node ID hint to probe first (`1...254`).
    ///   - senderID: Optional 32-bit Sender ID (defaults to random non-zero ID).
    ///   - probeCount: Number of `lapENQ` probes per candidate node (default 10).
    ///   - probeInterval: Delay between `lapENQ` probes (default 20ms).
    ///   - preferShortDDP: When true, uses short DDP (`lapType = 1`) for unrouted same-network packets.
    ///   - bus: Optional in-process `LToUDPPacketBus` for deterministic tests without real sockets.
    public init(
        group: String = LToUDPConstants.defaultMulticastGroup,
        port: UInt16 = LToUDPConstants.defaultPort,
        isServerNode: Bool = false,
        preferredNode: UInt8? = nil,
        senderID: UInt32? = nil,
        probeCount: Int = LToUDPConstants.defaultProbeCount,
        probeInterval: Duration = LToUDPConstants.defaultProbeInterval,
        preferShortDDP: Bool = true,
        autoRespondToAEP: Bool = true,
        bus: LToUDPPacketBus? = nil
    ) {
        self.group = group
        self.port = port
        self.isServerNode = isServerNode
        self.senderID = senderID ?? {
            var id: UInt32 = 0
            while id == 0 { id = UInt32.random(in: 1...UInt32.max) }
            return id
        }()
        self.prober = LLAPNodeProber(
            nodes: isServerNode ? LLAPNodeProber.serverNodes : LLAPNodeProber.userNodes,
            preferredNode: preferredNode,
            probeCount: probeCount,
            probeInterval: probeInterval
        )
        self.preferShortDDP = preferShortDDP
        self.autoRespondToAEP = autoRespondToAEP
        self.bus = bus
    }

    /// Enable or disable the built-in AEP Echoer responder on DDP socket 4.
    public func setAutoRespondToAEP(_ enabled: Bool) {
        self.autoRespondToAEP = enabled
    }

    // MARK: - AppleTalkSelfAddressingIO

    public func acquiredLocalAddress() async -> AppleTalkAddress? {
        station.address
    }

    // MARK: - AppleTalkRouterConfigurable

    public func setRouter(_ router: AppleTalkRouterInfo?) async {
        station.setRouter(router, lifetime: nil)
    }

    /// The router that packets for other networks go to, unless it has been silent for too long.
    public var activeRouter: AppleTalkRouterInfo? { station.activeRouter }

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

        // Allow interface string like "ltoudp://239.192.76.84:1954" to override defaults
        if bus == nil, let parsed = LToUDPConstants.parseSpec(interface) {
            self.group = parsed.group
            self.port = parsed.port
        }

        let stream: AsyncStream<Data>
        if let bus {
            let sub = await bus.subscribe()
            guard openGeneration == gen else {
                await bus.unsubscribe(sub.id)
                throw CancellationError()
            }
            self.busSubscriptionID = sub.id
            stream = sub.stream
        } else {
            // Past this the newest are dropped, like a full receive ring.
            let (s, continuation) = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .bufferingOldest(1024))
            self.socketStreamContinuation = continuation

            let sock = LToUDPMulticastSocket()
            do {
                try sock.open(group: group, port: port) { data in
                    continuation.yield(data)
                }
            } catch {
                continuation.finish()
                self.socketStreamContinuation = nil
                throw error
            }
            self.socket = sock
            stream = s
        }

        self.isOpen = true
        station.interface = interface.isEmpty
            ? LToUDPConstants.interfaceString(group: group, port: port)
            : interface

        // Start background receive task so ENQ probes and passive RTMP are handled immediately
        self.rxTask = Task { [weak self] in
            for await raw in stream {
                guard let self else { break }
                await self.handleIncomingWirePacket(raw)
            }
        }

        do {
            let acquired = try await prober.acquire { [weak self] node in
                try await self?.transmit(LLAPFrame.enq(node: node))
            }
            guard isOpen, openGeneration == gen else { throw CancellationError() }
            station.claim(node: acquired)
            await askForRouter()
            guard isOpen, openGeneration == gen else { throw CancellationError() }
            station.claim(node: acquired)
            ltoUDPLogger.info("LToUDP opened on \(group):\(port) — acquired node \(station.network).\(acquired) (senderID=0x\(String(senderID, radix: 16)))")
        } catch {
            if openGeneration == gen {
                await close()
            }
            throw error
        }
    }

    public func close() async {
        openGeneration &+= 1
        isOpening = false
        isOpen = false
        prober.cancel()
        received.reset()

        rxTask?.cancel()
        rxTask = nil

        if let subID = busSubscriptionID, let bus {
            busSubscriptionID = nil
            await bus.unsubscribe(subID)
        }

        socketStreamContinuation?.finish()
        socketStreamContinuation = nil

        socket?.close()
        socket = nil

        station = LocalTalkStation()
    }

    public func setLocalAddress(network: UInt16, node: UInt8) async throws {
        guard isOpen else { throw AppleTalkIOError.deviceNotOpen }
        station.address = AppleTalkAddress(network: network, node: node, socket: 0)
    }

    public func sendDDP(
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payload: Data
    ) async throws {
        guard isOpen else { throw AppleTalkIOError.deviceNotOpen }
        try await transmit(station.frame(
            to: destination, sourceSocket: sourceSocket, protocolType: protocolType, payload: payload,
            preferShortDDP: preferShortDDP
        ))
        station.recordSent(to: destination)
    }

    /// Read the next incoming DDP datagram, waiting up to ~20ms if none is queued.
    public func readDDP() async throws -> AppleTalkDatagram? {
        guard isOpen else { throw AppleTalkIOError.deviceNotOpen }
        guard let datagram = await received.popForService() else { return nil }
        station.recordDelivered(datagram)
        return datagram
    }

    /// The node that a frame for `destination` goes to: the router for another network, or else the
    /// destination itself (*Inside AppleTalk, 2nd Ed.*, Ch. 4 pp. 4-18–4-19).
    public func nextHopNode(for destination: AppleTalkAddress) -> UInt8 {
        station.nextHopNode(for: destination)
    }

    // MARK: - Incoming Packet Handling

    private func handleIncomingWirePacket(_ raw: Data) async {
        guard isOpen, let packet = LToUDPPacket.decode(raw) else { return }

        // Silently drop our own multicast loopbacks
        if packet.senderID == senderID {
            return
        }

        let frame = packet.frame

        // 1. Dynamic node ID probing & collision handling (Inside AppleTalk Ch. 1)
        if prober.isCollision(lapType: frame.lapType, destination: frame.destinationNode, source: frame.sourceNode) {
            return
        }

        if frame.lapType == LToUDPConstants.lapENQ {
            if let myNode = station.address?.node, frame.destinationNode == myNode {
                // Defend our acquired node ID immediately with lapACK. No firmware does it for us, as
                // with TashTalk.
                try? await transmit(LLAPFrame(
                    destinationNode: frame.sourceNode, sourceNode: myNode, lapType: LToUDPConstants.lapACK
                ))
            }
            return
        }

        // 2. DDP data frames. Other control frames need no answer and carry no data.
        guard let datagram = station.receive(frame) else { return }

        // Always-on AEP Echoer on DDP socket 4 (Inside AppleTalk Ch. 6)
        if autoRespondToAEP,
           let reply = AEPResponder.makeReply(
               for: datagram,
               localAddress: station.address,
               networkRange: station.activeRouter?.networkRange
           ) {
            try? await sendDDP(
                destination: reply.destination,
                sourceSocket: reply.sourceSocket,
                protocolType: reply.protocolType,
                payload: reply.payload
            )
            return
        }

        received.push(datagram)
    }

    private func transmit(_ frame: LLAPFrame) async throws {
        try await transmitRaw(LToUDPPacket(senderID: senderID, frame: frame).encode())
    }

    private func transmitRaw(_ data: Data) async throws {
        if let bus {
            await bus.broadcast(data)
        } else if let socket {
            try socket.send(data)
        } else {
            throw AppleTalkIOError.deviceNotOpen
        }
    }
}

#endif // !os(WASI)
