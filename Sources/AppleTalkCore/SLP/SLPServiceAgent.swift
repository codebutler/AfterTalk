// SLPServiceAgent.swift
// AppleTalkCore
//
// Server-side SLPv1 (RFC 2165, 224.0.1.22:427) + SLPv2 (RFC 2608, 239.255.255.253:427)
// Service Agent (SA) listening on UDP port 427 with graceful fallback if port 427 is
// privileged or already in use. Also includes `SLPPacketBus` for deterministic in-process
// SA <-> UA testing without touching live network sockets.

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
import Dispatch
#endif
import Logging

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// MARK: - Deterministic In-Process Bus (WASI-Safe Test Harness)

/// IPv4/port endpoint identifier for packets routed across `SLPPacketBus`.
public struct SLPBusEndpoint: Sendable, Equatable, Hashable {
    /// IPv4 address string (or `"0.0.0.0"` wildcard for SA listeners).
    public let host: String
    /// UDP port number (e.g. `427` for an SA or an ephemeral port for a UA).
    public let port: UInt16

    public init(host: String, port: UInt16) {
        self.host = host
        self.port = port
    }
}

/// Single SLP datagram delivered over the in-memory `SLPPacketBus`.
public struct SLPBusDatagram: Sendable, Equatable {
    /// Raw encoded SLPv1 or SLPv2 wire bytes.
    public let data: Data
    /// Sender endpoint (used by SAs to unicast replies back to the requesting UA).
    public let source: SLPBusEndpoint
    /// Destination unicast or multicast group endpoint.
    public let destination: SLPBusEndpoint
    /// True if sent to an SLP multicast group (`224.0.1.22` or `239.255.255.253`), enabling RFC 2165/2608 silence rules.
    public let isMulticast: Bool

    public init(data: Data, source: SLPBusEndpoint, destination: SLPBusEndpoint, isMulticast: Bool) {
        self.data = data
        self.source = source
        self.destination = destination
        self.isMulticast = isMulticast
    }
}

/// In-memory UDP multicast/unicast packet bus for deterministic SLPv1 & SLPv2 SA ↔ UA tests
/// without requiring root privileges or binding system UDP port 427.
public actor SLPPacketBus {
    /// Asynchronous datagram delivery callback awaited directly by `send(_:)` so in-process
    /// request → reply round-trips execute causally without intermediate background task hops
    /// or wall-clock timing races under heavy parallel test load.
    public typealias DatagramHandler = @Sendable (SLPBusDatagram) async -> Void

    private enum Delivery {
        case stream(AsyncStream<SLPBusDatagram>.Continuation)
        case handler(DatagramHandler)
    }

    private struct Subscriber {
        let endpoint: SLPBusEndpoint
        let multicastGroups: Set<String>
        let delivery: Delivery
    }

    private var subscribers: [UUID: Subscriber] = [:]
    private var nextEphemeralPort: UInt16 = 40000

    public init() {}

    /// Allocate a collision-free ephemeral port for simulated UA endpoints on this bus.
    public func allocateEphemeralPort() -> UInt16 {
        let port = nextEphemeralPort
        nextEphemeralPort = (nextEphemeralPort >= 60000) ? 40000 : (nextEphemeralPort + 1)
        return port
    }

    /// True if any registered subscriber uses the legacy `AsyncStream` delivery path rather than
    /// direct `DatagramHandler` callbacks.
    public var hasStreamSubscribers: Bool {
        subscribers.values.contains {
            if case .stream = $0.delivery { return true }
            return false
        }
    }

    /// Attach a simulated SA or UA endpoint with a direct async delivery callback.
    ///
    /// Matching handlers are awaited directly during `send(_:)`, guaranteeing deterministic
    /// causal delivery regardless of cooperative thread-pool load.
    public func subscribe(
        endpoint: SLPBusEndpoint,
        multicastGroups: Set<String> = [],
        handler: @escaping DatagramHandler
    ) -> UUID {
        let id = UUID()
        subscribers[id] = Subscriber(
            endpoint: endpoint,
            multicastGroups: multicastGroups,
            delivery: .handler(handler)
        )
        return id
    }

    /// Attach a simulated SA or UA endpoint, optionally subscribing to IPv4 multicast groups.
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
            delivery: .stream(captured)
        )
        return (id, stream)
    }

    /// Update the set of multicast groups subscribed to by an existing bus participant.
    public func updateMulticastGroups(for id: UUID, groups: Set<String>) {
        guard let existing = subscribers[id] else { return }
        subscribers[id] = Subscriber(
            endpoint: existing.endpoint,
            multicastGroups: groups,
            delivery: existing.delivery
        )
    }

    /// Detach a subscriber and finish its datagram stream (if stream-backed).
    public func unsubscribe(_ id: UUID) {
        if let sub = subscribers.removeValue(forKey: id) {
            if case .stream(let continuation) = sub.delivery {
                continuation.finish()
            }
        }
    }

    /// Deliver `datagram` to all matching multicast group members or the matching unicast subscriber.
    ///
    /// Matching handler-backed subscribers are snapshotted before awaiting so actor re-entrancy
    /// allows handlers (such as an SA) to send replies back onto the bus without deadlocking.
    public func send(_ datagram: SLPBusDatagram) async {
        var matchedHandlers: [DatagramHandler] = []
        for sub in subscribers.values {
            let matches: Bool
            if datagram.isMulticast {
                matches = sub.endpoint.port == datagram.destination.port
                    && sub.multicastGroups.contains(datagram.destination.host)
            } else {
                matches = sub.endpoint == datagram.destination
                    || (sub.endpoint.host == "0.0.0.0" && sub.endpoint.port == datagram.destination.port)
            }
            guard matches else { continue }
            switch sub.delivery {
            case .stream(let continuation):
                continuation.yield(datagram)
            case .handler(let handler):
                matchedHandlers.append(handler)
            }
        }
        for handler in matchedHandlers {
            await handler(datagram)
        }
    }
}

// MARK: - POSIX UDP Socket & SLPServiceAgent (non-WASI)

#if !os(WASI)

private let slpSALogger = Logger(label: "com.codebutler.aftertalk.slp.sa")

/// Socket and address errors raised by `SLPServiceAgent` and `SLPUserAgent`.
public enum SLPAgentError: Error, LocalizedError, Sendable {
    /// A POSIX socket syscall failed with the reported `errno`.
    case socketFailed(operation: String, errno: Int32)
    /// An IPv4 unicast or multicast address string could not be parsed via `inet_pton`.
    case invalidAddress(String)

    public var errorDescription: String? {
        switch self {
        case .socketFailed(let op, let code):
            let msg = unsafe String(cString: strerror(code))
            return "SLP \(op) failed (errno \(code): \(msg))"
        case .invalidAddress(let msg):
            return "SLP invalid address: \(msg)"
        }
    }
}

/// An active IPv4 address and subnet mask pair belonging to a local network interface,
/// used by `SLPServiceAgent` to select peer-reachable URLs on multi-homed hosts
/// (RFC 2608 §6.1 & Mac OS 9.2.2 `SLPPlugin 1.1.5` / `NSL UI Library 1.1.3` `MakeURLListNameFromURL`,
/// `docs/reverse-engineering/07-netboot-slp.md` §3).
public struct SLPIPv4Subnet: Sendable, Equatable, Hashable {
    /// Dotted-quad IPv4 address of the local interface (e.g. `"192.168.105.1"`).
    public let address: String
    /// Host-byte-order IPv4 address.
    public let addressValue: UInt32
    /// Host-byte-order IPv4 subnet mask (e.g. `0xFFFF_FF00` for `/24`).
    public let netmask: UInt32

    public init?(address: String, netmask: String) {
        guard let addrVal = SLPNetworkInterfaceHelper.parseIPv4HostOrder(address),
              let maskVal = SLPNetworkInterfaceHelper.parseIPv4HostOrder(netmask) else {
            return nil
        }
        self.address = address
        self.addressValue = addrVal
        self.netmask = maskVal
    }

    public init(address: String, addressValue: UInt32, netmask: UInt32) {
        self.address = address
        self.addressValue = addressValue
        self.netmask = netmask
    }

    /// True if `peerAddress` (host byte order) lies on this interface's directly connected subnet.
    public func contains(peerAddress: UInt32) -> Bool {
        guard netmask != 0 else { return false }
        return (peerAddress & netmask) == (addressValue & netmask)
    }
}

/// Active non-loopback IPv4 interface enumeration and address formatting helpers for
/// SLP multicast group membership (RFC 2165 §3.6.2, RFC 2608 §6.1) and PRList matching (RFC 2608 §6.3).
public enum SLPNetworkInterfaceHelper {
    /// Parse a dotted-quad IPv4 address into host byte order without relying on POSIX `inet_pton`
    /// so subnet filtering can be tested identically on all platforms.
    public static func parseIPv4HostOrder(_ ip: String) -> UInt32? {
        let parts = ip.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var result: UInt32 = 0
        for part in parts {
            guard !part.isEmpty, part.count <= 3, let octet = UInt8(part) else { return nil }
            result = (result << 8) | UInt32(octet)
        }
        return result
    }

    /// Whether `address` is self-assigned (`169.254.x.x`, RFC 3927 §2.1). Only computers on the same cable
    /// can reach it, but without a DHCP server it is the only address there is.
    static func isLinkLocal(_ address: String) -> Bool { address.hasPrefix("169.254.") }

    /// Return all active, non-loopback IPv4 interface address/netmask pairs, self-assigned ones last.
    public static func localIPv4Subnets() -> [SLPIPv4Subnet] {
        var addrs: UnsafeMutablePointer<ifaddrs>?
        guard unsafe getifaddrs(&addrs) == 0, let first = unsafe addrs else { return [] }
        defer { unsafe freeifaddrs(addrs) }

        var results: [SLPIPv4Subnet] = []
        var seen = Set<String>()
        var ptr: UnsafeMutablePointer<ifaddrs>? = unsafe first
        while let current = unsafe ptr {
            defer { unsafe ptr = current.pointee.ifa_next }
            let flags = Int(unsafe current.pointee.ifa_flags)
            guard (flags & Int(IFF_UP)) != 0, (flags & Int(IFF_LOOPBACK)) == 0 else { continue }
            guard let sa = unsafe current.pointee.ifa_addr, unsafe sa.pointee.sa_family == sa_family_t(AF_INET) else {
                continue
            }
            var sin = unsafe sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { unsafe $0.pointee }
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard unsafe inet_ntop(AF_INET, &sin.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil else {
                continue
            }
            let ip = decodeCStringBuffer(buf)
            guard seen.insert(ip).inserted else { continue }

            let maskVal: UInt32
            if let nm = unsafe current.pointee.ifa_netmask, unsafe nm.pointee.sa_family == sa_family_t(AF_INET) {
                let nmSin = unsafe nm.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { unsafe $0.pointee }
                maskVal = UInt32(bigEndian: nmSin.sin_addr.s_addr)
            } else {
                // Fallback to /24 if the OS does not provide a netmask sockaddr.
                maskVal = 0xFFFF_FF00
            }
            results.append(SLPIPv4Subnet(
                address: ip,
                addressValue: UInt32(bigEndian: sin.sin_addr.s_addr),
                netmask: maskVal
            ))
        }
        // Callers that need one address take the first.
        return results.filter { !isLinkLocal($0.address) } + results.filter { isLinkLocal($0.address) }
    }

    /// Return all active, non-loopback IPv4 addresses on this host, self-assigned ones last.
    public static func localIPv4Addresses() -> [String] {
        localIPv4Subnets().map(\.address)
    }

    /// Return `in_addr` values for every active, multicast-capable IPv4 interface.
    ///
    /// - Parameter includeLoopback: When `true`, also includes an active multicast-capable loopback
    ///   interface (`lo0` / `127.0.0.1` on macOS, `lo` / `127.0.0.1` on Linux). Including loopback
    ///   is critical on macOS where the Application Firewall (ALF) can silently drop inbound UDP on
    ///   `en0` for unsigned local builds while always permitting loopback multicast (`lo0`), and on
    ///   offline/air-gapped hosts where no non-loopback multicast interface is active.
    static func activeMulticastInterfaceAddresses(includeLoopback: Bool = false) -> [in_addr] {
        var addrs: UnsafeMutablePointer<ifaddrs>?
        guard unsafe getifaddrs(&addrs) == 0, let first = unsafe addrs else { return [] }
        defer { unsafe freeifaddrs(addrs) }

        var results: [in_addr] = []
        var loopbackAddrs: [in_addr] = []
        var seen = Set<UInt32>()
        var ptr: UnsafeMutablePointer<ifaddrs>? = unsafe first
        while let current = unsafe ptr {
            defer { unsafe ptr = current.pointee.ifa_next }
            let flags = Int(unsafe current.pointee.ifa_flags)
            guard (flags & Int(IFF_UP)) != 0,
                  (flags & Int(IFF_MULTICAST)) != 0 else { continue }
            let isLoopback = (flags & Int(IFF_LOOPBACK)) != 0
            if isLoopback && !includeLoopback { continue }
            guard let sa = unsafe current.pointee.ifa_addr, unsafe sa.pointee.sa_family == sa_family_t(AF_INET) else {
                continue
            }
            let sin = unsafe sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { unsafe $0.pointee }
            if seen.insert(sin.sin_addr.s_addr).inserted {
                if isLoopback {
                    loopbackAddrs.append(sin.sin_addr)
                } else {
                    results.append(sin.sin_addr)
                }
            }
        }
        // Keep physical/virtual LAN interfaces first, followed by loopback (`127.0.0.1`) so
        // same-host discovery succeeds even when non-loopback interfaces are firewalled or offline.
        results.append(contentsOf: loopbackAddrs)
        return results
    }

    /// Convert a raw IPv4 `in_addr` to dotted-quad text without using deprecated `String(cString:)` on `[CChar]`.
    static func formatIPv4(_ addr: in_addr) -> String {
        var copy = addr
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard unsafe inet_ntop(AF_INET, &copy, &buf, socklen_t(INET_ADDRSTRLEN)) != nil else {
            return "0.0.0.0"
        }
        return decodeCStringBuffer(buf)
    }

    private static func decodeCStringBuffer(_ buf: [CChar]) -> String {
        let bytes = buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// True if `addr` lies in the IPv4 multicast range `224.0.0.0/4` or is limited broadcast `255.255.255.255`.
    static func isMulticastIPv4(_ addr: in_addr) -> Bool {
        let hostOrder = UInt32(bigEndian: addr.s_addr)
        // Class D multicast has top 4 bits == 0b1110 (`0xE000_0000`); broadcast is all-ones.
        return (hostOrder & 0xF000_0000) == 0xE000_0000 || hostOrder == 0xFFFF_FFFF
    }
}

/// Low-level non-blocking POSIX UDP socket for `SLPServiceAgent` driven by `DispatchSourceRead`.
///
/// Joins both SLPv1 (`224.0.1.22`) and SLPv2 (`239.255.255.253`) multicast groups on UDP port 427
/// across all active IPv4 interfaces, enables `SO_BROADCAST` (RFC 2165 §3.6.1.1, RFC 2608 §6.1),
/// and requests ancillary destination IP metadata (`IP_RECVDSTADDR` on macOS, `IP_PKTINFO` on Linux)
/// so SLPv1 multicast requests are accurately identified despite RFC 2165 having no header multicast flag.
final class SLPServiceAgentSocket: @unchecked Sendable {
    /// A received UDP datagram along with its peer socket address and multicast-delivery flag.
    struct ReceivedPacket: Sendable {
        let data: Data
        let peerHost: String
        let peerPort: UInt16
        let peerAddress: sockaddr_in
        let receivedViaMulticast: Bool
    }

    private let lock = NSLock()
    private var fd: Int32 = -1
    private var readSource: (any DispatchSourceRead)?
    private let readQueue = DispatchQueue(label: "com.codebutler.aftertalk.slp.sa.rx", qos: .userInitiated)
    private var memberships: [String: MulticastMembership] = [:]
    private var interfaceTimer: (any DispatchSourceTimer)?
    private let wantedInterfaces: @Sendable () -> Set<UInt32>
    /// Actual bound UDP port (non-zero once `open` succeeds; resolves ephemeral port `0`).
    private(set) var boundPort: UInt16 = 0

    /// - Parameter wantedInterfaces: The indexes of the interfaces to listen on now. Tests pass their own.
    init(wantedInterfaces: @escaping @Sendable () -> Set<UInt32> = { MulticastInterfaces.all() }) {
        self.wantedInterfaces = wantedInterfaces
    }

    deinit {
        closeSocket()
    }

    /// Bind UDP `port`, join `multicastGroups`, and begin event-driven delivery to `onPacket`.
    ///
    /// Enables `SO_REUSEADDR` and `SO_REUSEPORT` only when binding an explicit static port
    /// (such as well-known UDP `427` per RFC 2165 §3.6 / RFC 2608 §6.1) so multiple SLP
    /// listeners can share multicast reception. When `port == 0`, both options remain off so
    /// Linux (`net/ipv4/udp.c` `udp_lib_get_port()`) guarantees an exclusively owned ephemeral port.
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
            // Only enable SO_REUSEADDR + SO_REUSEPORT for explicit non-zero ports (e.g. UDP 427
            // multicast sharing); leave both off for ephemeral `port == 0` so Linux's
            // `udp_lib_get_port()` never assigns the same ephemeral UDP port to concurrent sockets.
            // SO_BROADCAST satisfies RFC 2165 §3.6.1.1 / RFC 2608 §6.1 broadcast reception.
            var one: Int32 = 1
            if port != 0 {
                guard unsafe setsockopt(sockFD, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                    throw SLPAgentError.socketFailed(operation: "SO_REUSEADDR", errno: errno)
                }
                _ = unsafe setsockopt(sockFD, SOL_SOCKET, SO_REUSEPORT, &one, socklen_t(MemoryLayout<Int32>.size))
            }
            _ = unsafe setsockopt(sockFD, SOL_SOCKET, SO_BROADCAST, &one, socklen_t(MemoryLayout<Int32>.size))
            // Enable multicast loopback on the SA socket as well (Darwin `ip(4)` uses `u_char`,
            // Linux `ip(7)` uses `int`) for consistent same-host multicast delivery.
            #if canImport(Darwin)
            var mcastLoop: UInt8 = 1
            _ = unsafe setsockopt(sockFD, IPPROTO_IP, IP_MULTICAST_LOOP, &mcastLoop, socklen_t(MemoryLayout<UInt8>.size))
            #elseif canImport(Glibc)
            var mcastLoop: Int32 = 1
            _ = unsafe setsockopt(sockFD, Int32(IPPROTO_IP), IP_MULTICAST_LOOP, &mcastLoop, socklen_t(MemoryLayout<Int32>.size))
            #endif

            // Request packet destination IPv4 via recvmsg() cmsg so SLPv1 (which has no header
            // REQUEST_MCAST flag unlike SLPv2) can still distinguish multicast vs unicast requests.
            #if canImport(Darwin)
            _ = unsafe setsockopt(sockFD, IPPROTO_IP, IP_RECVDSTADDR, &one, socklen_t(MemoryLayout<Int32>.size))
            #elseif canImport(Glibc)
            _ = unsafe setsockopt(sockFD, Int32(IPPROTO_IP), IP_PKTINFO, &one, socklen_t(MemoryLayout<Int32>.size))
            #endif

            var bindAddr = sockaddr_in()
            #if canImport(Darwin)
            bindAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            #endif
            bindAddr.sin_family = sa_family_t(AF_INET)
            bindAddr.sin_port = port.bigEndian
            bindAddr.sin_addr = in_addr(s_addr: INADDR_ANY)

            let bindRes = unsafe withSockAddr(&bindAddr) { sa in
                unsafe bind(sockFD, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
            guard bindRes == 0 else {
                throw SLPAgentError.socketFailed(operation: "bind(:\(port))", errno: errno)
            }

            // Query kernel-assigned port when `port == 0` (ephemeral test binding).
            var actualAddr = sockaddr_in()
            var actualLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let nameRes = unsafe withMutableSockAddr(&actualAddr) { sa in
                unsafe getsockname(sockFD, sa, &actualLen)
            }
            let resolvedPort = (nameRes == 0) ? UInt16(bigEndian: actualAddr.sin_port) : port

            // SLPv1 general (224.0.1.22), SLPv2 (239.255.255.253), and any RFC 2165 §3.6.2
            // service-specific multicast groups.
            let memberships = try Self.join(multicastGroups, on: sockFD, interfaces: wantedInterfaces())

            // Configure non-blocking mode so `drainReadable` can drain all queued packets per kqueue/epoll wakeup.
            let flags = fcntl(sockFD, F_GETFL, 0)
            guard flags >= 0, fcntl(sockFD, F_SETFL, flags | O_NONBLOCK) == 0 else {
                throw SLPAgentError.socketFailed(operation: "fcntl(O_NONBLOCK)", errno: errno)
            }

            let source = DispatchSource.makeReadSource(fileDescriptor: sockFD, queue: readQueue)
            source.setEventHandler { [weak self] in
                self?.drainReadable(sockFD: sockFD, onPacket: onPacket)
            }
            // Close the FD strictly inside the cancel handler after DispatchSource unregisters it.
            source.setCancelHandler {
                _ = close(sockFD)
            }

            let timer = DispatchSource.makeTimerSource(queue: readQueue)
            timer.schedule(
                deadline: .now() + MulticastInterfaces.checkInterval,
                repeating: MulticastInterfaces.checkInterval, leeway: .milliseconds(500)
            )
            timer.setEventHandler { [weak self] in self?.refreshInterfaces() }

            lock.withLock {
                self.fd = sockFD
                self.memberships = memberships
                self.boundPort = resolvedPort
                self.readSource = source
                self.interfaceTimer = timer
            }
            source.resume()
            timer.resume()
        } catch {
            _ = close(sockFD)
            throw error
        }
    }

    /// Joins `groups`, and returns those that are not empty strings.
    ///
    /// Groups are joined on all LAN interfaces and on loopback (`lo0` / `127.0.0.1`), so that same-host SLP
    /// User Agents (e.g. `aft talk discover --slp`) receive multicast replies even when macOS Application
    /// Firewall blocks inbound `en0` UDP or no LAN interface is up.
    private static func join(
        _ groups: some Collection<String>, on fd: Int32, interfaces: Set<UInt32>
    ) throws -> [String: MulticastMembership] {
        var result: [String: MulticastMembership] = [:]
        for group in groups where !group.isEmpty && result[group] == nil {
            guard var membership = MulticastMembership(group: group) else {
                throw SLPAgentError.invalidAddress(group)
            }
            membership.update(on: fd, wanted: interfaces)
            if membership.interfaces.isEmpty {
                slpSALogger.debug("SLP could not join multicast group \(group) yet; unicast still active")
            }
            result[group] = membership
        }
        return result
    }

    /// Joins the groups that are new in `desiredGroups` and leaves those that are not in it (used when
    /// services are registered or unregistered while the Service Agent is already running).
    func syncMulticastGroups(_ desiredGroups: Set<String>) throws {
        let wanted = wantedInterfaces()
        try lock.withLock {
            guard fd >= 0 else { return }
            for group in Set(memberships.keys).subtracting(desiredGroups) {
                var left = memberships.removeValue(forKey: group)
                left?.update(on: fd, wanted: [])
            }
            let new = desiredGroups.subtracting(memberships.keys)
            memberships.merge(try Self.join(new, on: fd, interfaces: wanted)) { $1 }
        }
    }

    /// Joins the groups on interfaces that came up, and leaves them on those that are gone.
    func refreshInterfaces() {
        let wanted = wantedInterfaces()
        lock.withLock {
            guard fd >= 0 else { return }
            for group in memberships.keys { memberships[group]?.update(on: fd, wanted: wanted) }
        }
    }

    /// Unicast an encoded SLP reply back to the requesting UA's source address and port (RFC 2165 §3.6, RFC 2608 §6.1).
    func send(_ data: Data, to address: sockaddr_in) {
        let sockFD = lock.withLock { fd }
        guard sockFD >= 0 else { return }
        var dst = address
        unsafe data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            while true {
                let sent = unsafe withSockAddr(&dst) { sa in
                    unsafe sendto(sockFD, base, data.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
                if sent >= 0 || errno != EINTR { break }
            }
        }
    }

    /// Cancel the read source and close the socket, which also leaves its multicast groups.
    func closeSocket() {
        let (source, timer) = lock.withLock {
            defer {
                fd = -1
                readSource = nil
                interfaceTimer = nil
                memberships = [:]
                boundPort = 0
            }
            return (readSource, interfaceTimer)
        }
        timer?.cancel()
        source?.cancel()
    }

    /// Drain all currently readable datagrams using `recvmsg` to extract both peer address and destination IP.
    private func drainReadable(sockFD: Int32, onPacket: @Sendable (ReceivedPacket) -> Void) {
        var payloadBuf = [UInt8](repeating: 0, count: 4096)
        var controlBuf = [UInt8](repeating: 0, count: 128)

        while true {
            var peerAddr = sockaddr_in()
            var receivedMulticast = false

            // Keep `iovPtr`, `peerPtr`, `dataRaw`, and `ctrlRaw` strictly scoped inside nested closures
            // across `recvmsg` so no temporary pointer can ever dangle under optimization.
            let bytesRead: Int = unsafe withMutableByteBuffer(&payloadBuf) { dataRaw in
                unsafe withMutableByteBuffer(&controlBuf) { ctrlRaw in
                    unsafe withMutablePointerCompat(to: &peerAddr) { peerPtr in
                        var iov = unsafe iovec(iov_base: dataRaw.baseAddress, iov_len: dataRaw.count)
                        return unsafe withMutablePointerCompat(to: &iov) { iovPtr in
                            var msg = unsafe msghdr()
                            unsafe msg.msg_name = UnsafeMutableRawPointer(peerPtr)
                            unsafe msg.msg_namelen = socklen_t(MemoryLayout<sockaddr_in>.size)
                            unsafe msg.msg_iov = iovPtr
                            unsafe msg.msg_iovlen = 1
                            unsafe msg.msg_control = ctrlRaw.baseAddress
                            unsafe msg.msg_controllen = .init(ctrlRaw.count)
                            let n = unsafe recvmsg(sockFD, &msg, 0)
                            if n > 0 {
                                receivedMulticast = unsafe Self.detectMulticastDestination(in: &msg)
                            }
                            return n
                        }
                    }
                }
            }

            if bytesRead < 0 {
                let err = errno
                if err == EINTR {
                    continue
                }
                if err == EAGAIN || err == EWOULDBLOCK {
                    break
                }
                break
            }
            if bytesRead == 0 {
                continue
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

    /// Walk `msghdr.msg_control` ancillary headers to determine whether the packet's IPv4 destination
    /// was a multicast (`224.0.0.0/4`) or broadcast (`255.255.255.255`) address.
    private static func detectMulticastDestination(in msg: inout msghdr) -> Bool {
        guard let base = unsafe msg.msg_control, unsafe msg.msg_controllen >= MemoryLayout<cmsghdr>.size else {
            return false
        }
        let end = unsafe base.advanced(by: Int(msg.msg_controllen))
        var ptr = unsafe base
        let hdrSize = MemoryLayout<cmsghdr>.size
        #if canImport(Darwin)
        // Darwin `CMSG_ALIGN` uses 4-byte (`__darwin_size_t` / `UInt32`) alignment even on 64-bit macOS:
        // `cmsghdr` is 12 bytes + 4-byte `in_addr` = `cmsg_len` 16 (8-byte alignment would misalign to 16!).
        let align = MemoryLayout<UInt32>.size
        #else
        // Linux/glibc `CMSG_ALIGN` uses native `size_t` alignment.
        let align = MemoryLayout<Int>.size
        #endif

        func alignUp(_ n: Int) -> Int {
            (n + align - 1) & ~(align - 1)
        }

        while unsafe ptr.advanced(by: hdrSize) <= end {
            let hdr = unsafe ptr.loadUnaligned(as: cmsghdr.self)
            let cmsgLen = Int(hdr.cmsg_len)
            guard cmsgLen >= hdrSize, unsafe ptr.advanced(by: cmsgLen) <= end else { break }
            let dataPtr = unsafe ptr.advanced(by: alignUp(hdrSize))
            let dataLen = cmsgLen - alignUp(hdrSize)

            #if canImport(Darwin)
            if hdr.cmsg_level == IPPROTO_IP && hdr.cmsg_type == IP_RECVDSTADDR && dataLen >= MemoryLayout<in_addr>.size {
                let dstAddr = unsafe dataPtr.loadUnaligned(as: in_addr.self)
                return SLPNetworkInterfaceHelper.isMulticastIPv4(dstAddr)
            }
            #elseif canImport(Glibc)
            if hdr.cmsg_level == Int32(IPPROTO_IP) && hdr.cmsg_type == IP_PKTINFO && dataLen >= MemoryLayout<in_pktinfo>.size {
                let pktInfo = unsafe dataPtr.loadUnaligned(as: in_pktinfo.self)
                return SLPNetworkInterfaceHelper.isMulticastIPv4(pktInfo.ipi_addr)
            }
            #endif

            let step = alignUp(cmsgLen)
            guard step > 0 else { break }
            unsafe ptr = ptr.advanced(by: step)
        }
        return false
    }
}

/// Server-side SLPv1 (RFC 2165) and SLPv2 (RFC 2608) Service Agent (SA).
///
/// Binds UDP port 427 (configurable for testing), joins both the SLPv1 (`224.0.1.22`) and
/// SLPv2 (`239.255.255.253`) multicast groups, maintains an extensible `SLPServiceRegistration`
/// registry (supporting `service:afpovertcp`, `service:lpr`, and custom service types), and
/// dispatches incoming `SrvRqst`, `SrvTypeRqst`, `AttrRqst`, and `SAAdvert` queries through
/// `SLPServiceResponder`.
///
/// Call `startGracefully()` when embedding inside `AFPServerCore` / `DSIServer` so privileged-port
/// (`EACCES`) or port-conflict (`EADDRINUSE`) errors log a warning and degrade gracefully without
/// disrupting TCP/DSI file serving.
public actor SLPServiceAgent {
    /// Requested UDP listening port (defaults to `427`; `0` selects an ephemeral port).
    public let requestedPort: UInt16
    /// SLPv1 general multicast group joined on startup (defaults to `224.0.1.22`, RFC 2165 §23).
    public let v1MulticastGroup: String
    /// SLPv1 service-specific multicast base address (defaults to `224.0.1.35`, RFC 2165 §3.6.2).
    /// Hash-derived groups (`base + v1ServiceHash(type)`) are joined for all registered types and aliases.
    public let v1ServiceSpecificMulticastBase: String
    /// SLPv2 multicast group joined on startup (defaults to `239.255.255.253`, RFC 2608 §6.1).
    public let v2MulticastGroup: String
    /// Maximum UDP reply payload size in bytes before truncating entries and setting `OVERFLOW`
    /// (defaults to `SLPConstants.defaultMTU` = 1400 bytes per RFC 2608 §6.1 & RFC 2165 §18.1).
    public let maxUDPPayloadBytes: Int
    private let explicitLocalAddresses: [String]
    private let bus: SLPPacketBus?

    private var registrations: [String: SLPServiceRegistration] = [:]
    private var perAddress: [@Sendable (String) -> SLPServiceRegistration] = []
    private var socket: SLPServiceAgentSocket?
    private var receiveTask: Task<Void, Never>?
    private var busSubscriptionID: UUID?

    /// True while the SA is actively listening on UDP or the injected test bus.
    public private(set) var isRunning: Bool = false

    /// Actual bound UDP port once listening (equals `requestedPort` unless `0` was requested).
    public private(set) var boundPort: UInt16 = 0

    /// Error message captured if `startGracefully()` failed to bind (e.g. `EACCES` or `EADDRINUSE` on port 427).
    public private(set) var lastStartError: String?

    public init(
        port: UInt16 = SLPConstants.port,
        v1MulticastGroup: String = SLPConstants.v1MulticastAddress,
        v1ServiceSpecificMulticastBase: String = SLPConstants.v1ServiceSpecificMulticastBase,
        v2MulticastGroup: String = SLPConstants.v2MulticastAddress,
        maxUDPPayloadBytes: Int = SLPConstants.defaultMTU,
        localAddresses: [String] = [],
        bus: SLPPacketBus? = nil
    ) {
        self.requestedPort = port
        self.v1MulticastGroup = v1MulticastGroup
        self.v1ServiceSpecificMulticastBase = v1ServiceSpecificMulticastBase
        self.v2MulticastGroup = v2MulticastGroup
        self.maxUDPPayloadBytes = max(64, maxUDPPayloadBytes)
        self.explicitLocalAddresses = localAddresses
        self.bus = bus
    }

    // MARK: - Extensible Service Registry

    /// Register or replace a service advertisement in this Service Agent's registry,
    /// dynamically joining its RFC 2165 §3.6.2 service-specific multicast groups if running.
    public func register(_ service: SLPServiceRegistration) async {
        registrations[service.id] = service
        await syncActiveMulticastGroups()
    }

    /// Advertises a service once for each address of this computer. The addresses are looked up for every
    /// request, because they change with the network. Without any, the service is at 127.0.0.1, which
    /// only this computer is told (``selectRegistrationsForPeer(peerHost:registrations:localSubnets:fallbackLocalAddresses:)``).
    public func registerOnEveryAddress(_ service: @escaping @Sendable (String) -> SLPServiceRegistration) async {
        perAddress.append(service)
        await syncActiveMulticastGroups()
    }

    /// Everything that is advertised now.
    private func currentRegistrations() -> [SLPServiceRegistration] {
        guard !perAddress.isEmpty else { return Array(registrations.values) }
        let known = effectiveLocalAddresses()
        let addresses = known.isEmpty ? ["127.0.0.1"] : known
        return registrations.values + perAddress.flatMap { service in addresses.map(service) }
    }

    /// Remove a previously registered service by its `id`, updating multicast memberships if running.
    public func unregister(id: String) async {
        registrations.removeValue(forKey: id)
        await syncActiveMulticastGroups()
    }

    /// Compute all IPv4 multicast groups this SA should belong to: SLPv1 general (`224.0.1.22`),
    /// SLPv2 (`239.255.255.253`), and RFC 2165 §3.6.2 hash-derived service-specific groups for every
    /// registered service type and alias.
    public func desiredMulticastGroups() -> Set<String> {
        var groups = Set<String>()
        if !v1MulticastGroup.isEmpty { groups.insert(v1MulticastGroup) }
        if !v2MulticastGroup.isEmpty { groups.insert(v2MulticastGroup) }
        if !v1ServiceSpecificMulticastBase.isEmpty {
            for reg in currentRegistrations() {
                for typeName in reg.v1MulticastServiceTypeNames {
                    if let derived = SLPCodec.v1ServiceSpecificMulticastAddress(
                        for: typeName,
                        base: v1ServiceSpecificMulticastBase
                    ) {
                        groups.insert(derived)
                    }
                }
            }
        }
        return groups
    }

    private func syncActiveMulticastGroups() async {
        guard isRunning else { return }
        let desired = desiredMulticastGroups()
        if let bus, let subID = busSubscriptionID {
            await bus.updateMulticastGroups(for: subID, groups: desired)
        }
        if let sock = socket {
            do {
                try sock.syncMulticastGroups(desired)
            } catch {
                slpSALogger.debug("SLP multicast groups: \(error)")
            }
        }
    }

    // MARK: - Lifecycle

    /// Start the Service Agent, throwing `SLPAgentError` if socket creation, bind, or multicast join fails.
    public func start() async throws {
        guard !isRunning else { return }
        lastStartError = nil

        let groups = desiredMulticastGroups()

        if let bus {
            let effectivePort = requestedPort == 0 ? SLPConstants.port : requestedPort
            let host = explicitLocalAddresses.first ?? "0.0.0.0"
            let endpoint = SLPBusEndpoint(host: host, port: effectivePort)
            // Mark running before subscribing so a datagram delivered immediately upon
            // subscription is never dropped by `guard isRunning` in `handleBusDatagram`.
            self.boundPort = effectivePort
            self.isRunning = true
            let subID = await bus.subscribe(endpoint: endpoint, multicastGroups: groups) { [weak self] dgram in
                guard let self else { return }
                await self.handleBusDatagram(dgram, bus: bus, localEndpoint: endpoint)
            }
            guard self.isRunning else {
                await bus.unsubscribe(subID)
                return
            }
            self.busSubscriptionID = subID
            return
        }

        let sock = SLPServiceAgentSocket()
        // One consumer behind a bounded queue: a flood of requests must not pile up tasks.
        let (received, continuation) = AsyncStream.makeStream(
            of: SLPServiceAgentSocket.ReceivedPacket.self,
            bufferingPolicy: .bufferingOldest(256)
        )
        do {
            try sock.open(
                port: requestedPort,
                multicastGroups: Array(groups)
            ) { packet in
                continuation.yield(packet)
            }
        } catch {
            continuation.finish()
            throw error
        }
        receiveTask = Task { [weak self] in
            for await packet in received {
                guard let self else { return }
                await self.handleSocketPacket(packet, socket: sock)
            }
        }
        self.socket = sock
        self.boundPort = sock.boundPort
        self.isRunning = true
        slpSALogger.info("SLP Service Agent listening on UDP port \(boundPort) (SLPv1 \(v1MulticastGroup), SLPv2 \(v2MulticastGroup))")
    }

    /// Start the Service Agent with graceful fallback: if UDP port 427 is unavailable
    /// (e.g. `EACCES` on unprivileged Linux or `EADDRINUSE` when `slpd` is already running),
    /// logs a warning, records `lastStartError`, and returns `false` without throwing.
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

    /// Stop the Service Agent, dropping multicast memberships and closing the underlying socket.
    public func stop() async {
        guard isRunning || socket != nil || busSubscriptionID != nil else { return }
        isRunning = false
        boundPort = 0

        if let sock = socket {
            socket = nil
            receiveTask?.cancel()
            receiveTask = nil
            sock.closeSocket()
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

    /// Filter and deterministically order service registrations for a specific querying peer on a
    /// multi-homed host.
    ///
    /// Verified live against Mac OS 9.2.2 `Network Browser 2.0` (`SLPPlugin 1.1.5` + `NSL UI Library 1.1.3`,
    /// `docs/reverse-engineering/07-netboot-slp.md` §3): when a multi-homed AfterTalk host
    /// registers the same AFP server across every local IPv4 interface (Wi-Fi, VPN/utun, VM bridge),
    /// returning URLs from unreachable subnets in arbitrary dictionary order causes Mac OS 9 Network Browser
    /// to deduplicate by `NAME=` and retain an unreachable interface IP, failing with
    /// `"The server '<name>' cannot be found."` upon double-click.
    ///
    /// When `peerHost` belongs to one or more local interface subnets (`(peer & mask) == (local & mask)`),
    /// registrations whose URL host belongs to a *different* local interface are excluded so only
    /// peer-subnet local registrations (plus any non-local third-party registrations) are returned,
    /// and `preferredLocalAddresses` is narrowed to the peer's subnet so `SAAdvert` also advertises a
    /// reachable SA URL (RFC 2608 §8.6).
    ///
    /// `127.0.0.1` is only for this computer, and a self-assigned `169.254.x.x` address only for it and
    /// for peers with such an address (RFC 3927 §2.7: they are not routed).
    public static func selectRegistrationsForPeer(
        peerHost: String,
        registrations: [SLPServiceRegistration],
        localSubnets: [SLPIPv4Subnet],
        fallbackLocalAddresses: Set<String>
    ) -> (registrations: [SLPServiceRegistration], localAddresses: Set<String>) {
        let isThisComputer = peerHost.hasPrefix("127.") || localSubnets.contains { $0.address == peerHost }
        func canReach(_ host: String) -> Bool {
            if isThisComputer { return true }
            if host.hasPrefix("127.") || host == "localhost" { return false }
            return !SLPNetworkInterfaceHelper.isLinkLocal(host) || SLPNetworkInterfaceHelper.isLinkLocal(peerHost)
        }
        let sorted = registrations.sorted { $0.id < $1.id }.filter { registration in
            SLPServiceURL.parse(registration.url)?.host.map { canReach($0.lowercased()) } ?? true
        }
        let fallbackLocalAddresses = fallbackLocalAddresses.filter(canReach)
        guard let peerVal = SLPNetworkInterfaceHelper.parseIPv4HostOrder(peerHost) else {
            return (sorted, fallbackLocalAddresses)
        }
        let matchingSubnets = localSubnets.filter { $0.contains(peerAddress: peerVal) }
        guard !matchingSubnets.isEmpty else {
            return (sorted, fallbackLocalAddresses)
        }
        let matchingIPs = Set(matchingSubnets.map { $0.address.lowercased() })
        let allLocalIPs = Set(localSubnets.map { $0.address.lowercased() }).union(
            fallbackLocalAddresses.map { $0.lowercased() }
        )

        // Exclude registrations bound to *other* local interfaces while keeping registrations on the
        // peer's directly connected subnet (and any explicitly registered non-local hosts).
        let filtered = sorted.filter { reg in
            guard let host = SLPServiceURL.parse(reg.url)?.host?.lowercased(), !host.isEmpty else {
                return true
            }
            if matchingIPs.contains(host) {
                return true
            }
            return !allLocalIPs.contains(host)
        }
        // Only apply filtering if at least one registration remains (prevents silencing explicit single-IP overrides).
        let effectiveRegs = filtered.isEmpty ? sorted : filtered
        return (effectiveRegs, matchingIPs)
    }

    /// Decode an incoming UDP datagram, evaluate it via `SLPServiceResponder`, and unicast any reply.
    private func handleSocketPacket(_ received: SLPServiceAgentSocket.ReceivedPacket, socket: SLPServiceAgentSocket) {
        guard isRunning else { return }
        guard let packet = try? SLPCodec.decode(received.data) else {
            slpSALogger.debug("Ignoring malformed SLP packet (\(received.data.count) bytes) from \(received.peerHost):\(received.peerPort)")
            return
        }
        let selection = Self.selectRegistrationsForPeer(
            peerHost: received.peerHost,
            registrations: currentRegistrations(),
            localSubnets: SLPNetworkInterfaceHelper.localIPv4Subnets(),
            fallbackLocalAddresses: effectiveLocalAddresses()
        )
        guard let reply = SLPServiceResponder.handleRequest(
            packet,
            registrations: selection.registrations,
            localAddresses: selection.localAddresses,
            receivedViaMulticast: received.receivedViaMulticast
        ) else {
            return
        }
        guard let encoded = try? SLPCodec.encodeForUDP(reply, maxBytes: maxUDPPayloadBytes) else { return }
        socket.send(encoded, to: received.peerAddress)
    }

    /// Decode an incoming `SLPPacketBus` datagram and unicast any reply back to the sender endpoint.
    private func handleBusDatagram(
        _ datagram: SLPBusDatagram,
        bus: SLPPacketBus,
        localEndpoint: SLPBusEndpoint
    ) async {
        guard isRunning else { return }
        guard let packet = try? SLPCodec.decode(datagram.data) else { return }
        let regs = currentRegistrations()
        guard let reply = SLPServiceResponder.handleRequest(
            packet,
            registrations: regs,
            localAddresses: effectiveLocalAddresses(),
            receivedViaMulticast: datagram.isMulticast
        ) else {
            return
        }
        guard let encoded = try? SLPCodec.encodeForUDP(reply, maxBytes: maxUDPPayloadBytes) else { return }
        await bus.send(SLPBusDatagram(
            data: encoded,
            source: localEndpoint,
            destination: datagram.source,
            isMulticast: false
        ))
    }
}

#endif // !os(WASI)
