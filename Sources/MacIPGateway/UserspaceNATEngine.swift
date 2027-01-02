// UserspaceNATEngine.swift
// MacIPGateway
//
// Zero-root, pure-userspace slirp-style NAT engine bridging IPv4 traffic
// (ICMP Echo, UDP/DNS, and TCP) from Classic Macs directly to normal host
// userspace sockets via SwiftNIO (NIOPosix) — no utun, pfctl, or iptables.

#if !os(WASI)
public import Foundation
#else
import Foundation
#endif
import Logging
import Utilities
#if !os(WASI)
import Dispatch
import NIOCore
import NIOPosix
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

private let natLogger = Logger(label: "com.codebutler.aftertalk.macip.nat")

// MARK: - System Hostname Resolution (IPNAME)

/// Looks up host names with the system's DNS for the gateway's `IPNAME` requests.
public enum HostnameResolver {
    /// Resolve a hostname (or literal IPv4 string) to its first IPv4 address using system DNS (`getaddrinfo`).
    public static func resolveIPv4(_ hostname: String) async -> IPv4Address? {
        let trimmed = hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let literal = IPv4Address(trimmed) {
            return literal
        }
        #if os(WASI)
        return nil
        #else
        // Dispatch blocking POSIX `getaddrinfo(3)` onto a non-cooperative GCD queue so slow
        // DNS lookups never occupy a Swift cooperative executor thread.
        return await withCheckedContinuation { (continuation: CheckedContinuation<IPv4Address?, Never>) in
            DispatchQueue.global(qos: .utility).async {
                var hints = unsafe addrinfo()
                unsafe hints.ai_family = AF_INET
                #if canImport(Glibc)
                unsafe hints.ai_socktype = Int32(SOCK_STREAM.rawValue)
                #else
                unsafe hints.ai_socktype = SOCK_STREAM
                #endif
                var result: UnsafeMutablePointer<addrinfo>?
                let rc = unsafe getaddrinfo(trimmed, nil, &hints, &result)
                guard rc == 0, let first = unsafe result else {
                    continuation.resume(returning: nil)
                    return
                }
                defer { unsafe freeaddrinfo(first) }

                var cursor: UnsafeMutablePointer<addrinfo>? = unsafe first
                while let current = unsafe cursor {
                    if unsafe current.pointee.ai_family == AF_INET, let sa = unsafe current.pointee.ai_addr {
                        let sin = unsafe sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { unsafe $0.pointee }
                        let hostOrder = UInt32(bigEndian: sin.sin_addr.s_addr)
                        continuation.resume(returning: IPv4Address(rawValue: hostOrder))
                        return
                    }
                    unsafe cursor = current.pointee.ai_next
                }
                continuation.resume(returning: nil)
            }
        }
        #endif
    }
}

// MARK: - NAT Flow Keys & Statistics

/// Addresses and ports that identify one connection through the gateway.
public struct NATFlowKey: Hashable, Sendable {
    public let clientIP: IPv4Address
    public let clientPort: UInt16
    public let remoteIP: IPv4Address
    public let remotePort: UInt16

    public init(clientIP: IPv4Address, clientPort: UInt16, remoteIP: IPv4Address, remotePort: UInt16) {
        self.clientIP = clientIP
        self.clientPort = clientPort
        self.remoteIP = remoteIP
        self.remotePort = remotePort
    }
}

/// The services on this host that a NAT client may reach through the virtual gateway address.
///
/// The gateway address maps to IPv4 loopback, where programs listen that expect only local users.
/// Clients are not authenticated, so only ports AfterTalk itself serves are open to them.
public struct NATHostServices: Sendable, Equatable {
    public var tcpPorts: Set<UInt16>
    public var udpPorts: Set<UInt16>

    public init(tcpPorts: Set<UInt16>, udpPorts: Set<UInt16>) {
        self.tcpPorts = tcpPorts
        self.udpPorts = udpPorts
    }

    /// The default ports of the services AfterTalk offers to classic Macs: LPR 515 (RFC 1179), AFP
    /// over TCP 548, Program Linking 3031, Retro Proxy 1984, the TLS bridge presets, SNTP 123
    /// (RFC 4330) and SLP 427 (RFC 2608). DNS on UDP 53 goes to the configured DNS server instead.
    public static let standard = NATHostServices(
        tcpPorts: [515, 548, 1984, 3031, 1110, 1119, 1143, 1465, 1587, 6667],
        udpPorts: [123, 427]
    )

    /// ``standard`` and more.
    ///
    /// - Parameters:
    ///   - ports: Ports that the user opened, over both TCP and UDP.
    ///   - serviceTCPPorts: Ports on which AfterTalk itself serves over TCP. The same port over UDP
    ///     may belong to another program, so it stays closed.
    public static func standard(
        adding ports: some Sequence<UInt16>, serviceTCPPorts: some Sequence<UInt16> = []
    ) -> NATHostServices {
        NATHostServices(
            tcpPorts: standard.tcpPorts.union(ports).union(serviceTCPPorts),
            udpPorts: standard.udpPorts.union(ports)
        )
    }
}

/// Connection and packet counters of the gateway's address translation at one moment.
public struct NATStatsSnapshot: Sendable, Equatable {
    public let activeTCPConnections: Int
    public let activeUDPFlows: Int
    public let icmpEchoReplies: UInt64
    public let udpPacketsForwarded: UInt64
    public let tcpSegmentsForwarded: UInt64

    public init(
        activeTCPConnections: Int = 0,
        activeUDPFlows: Int = 0,
        icmpEchoReplies: UInt64 = 0,
        udpPacketsForwarded: UInt64 = 0,
        tcpSegmentsForwarded: UInt64 = 0
    ) {
        self.activeTCPConnections = activeTCPConnections
        self.activeUDPFlows = activeUDPFlows
        self.icmpEchoReplies = icmpEchoReplies
        self.udpPacketsForwarded = udpPacketsForwarded
        self.tcpSegmentsForwarded = tcpSegmentsForwarded
    }
}

#if !os(WASI)

// MARK: - NIO Channel Handlers

/// Passes on the UDP packets that the server of one connection sends back.
private final class NATUDPInboundHandler: ChannelInboundHandler, Sendable {
    typealias InboundIn = AddressedEnvelope<ByteBuffer>

    private let key: NATFlowKey
    private let remote: SocketAddress
    private let onDatagram: @Sendable (Data) -> Void

    init(key: NATFlowKey, remote: SocketAddress, onDatagram: @escaping @Sendable (Data) -> Void) {
        self.key = key
        self.remote = remote
        self.onDatagram = onDatagram
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var envelope = unwrapInboundIn(data)
        // The socket is open to anyone, and the client sees every reply as coming from the server
        // it asked (RFC 4787 section 5, address and port-dependent filtering).
        guard envelope.remoteAddress == remote else { return }
        if let bytes = envelope.data.readBytes(length: envelope.data.readableBytes) {
            onDatagram(Data(bytes))
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        natLogger.debug("NAT UDP channel error for \(key.remoteIP):\(key.remotePort): \(error)")
        context.close(promise: nil)
    }
}

/// Passes on what arrives on one TCP connection, its end and its errors.
private final class NATTCPInboundHandler: ChannelInboundHandler, Sendable {
    typealias InboundIn = ByteBuffer

    private let onData: @Sendable (Data) -> Void
    private let onEOF: @Sendable () -> Void
    private let onError: @Sendable () -> Void

    init(
        onData: @escaping @Sendable (Data) -> Void,
        onEOF: @escaping @Sendable () -> Void,
        onError: @escaping @Sendable () -> Void
    ) {
        self.onData = onData
        self.onEOF = onEOF
        self.onError = onError
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buf = unwrapInboundIn(data)
        if let bytes = buf.readBytes(length: buf.readableBytes), !bytes.isEmpty {
            onData(Data(bytes))
        }
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let evt = event as? ChannelEvent, evt == .inputClosed {
            onEOF()
        } else {
            context.fireUserInboundEventTriggered(event)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        onEOF()
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        onError()
        context.close(promise: nil)
    }
}

// MARK: - Userspace NAT Engine

/// Pure-userspace NAT actor translating IPv4 ICMP/UDP/TCP packets to host sockets.
public actor UserspaceNATEngine: MacIPUplink {
    private struct UDPFlow {
        let key: NATFlowKey
        let id: UInt64
        let targetIP: IPv4Address
        let targetPort: UInt16
        let channel: any Channel
        var lastActivity: Date
    }

    private enum TCPState {
        case connecting
        case synReceived
        case established
        case closeWait      // Host sent EOF -> we sent FIN to Mac, waiting for Mac ACK/FIN
        case finWait        // Mac sent FIN -> waiting for Host EOF
        case lastAck        // Both sides sent FIN -> waiting for final ACK
        case closed
    }

    private struct UnackedSegment {
        let sequence: UInt32
        let flags: TCPFlags
        let options: Data
        let payload: Data
        let sentAt: Date
        var retries: Int
        /// Sent more than once, so its acknowledgment does not tell the round-trip time.
        var wasResent = false

        var sequenceLength: UInt32 {
            var len = UInt32(payload.count)
            if flags.contains(.syn) { len &+= 1 }
            if flags.contains(.fin) { len &+= 1 }
            return len
        }

        var endSequence: UInt32 {
            sequence &+ sequenceLength
        }
    }

    private struct TCPFlow {
        let key: NATFlowKey
        /// Tells this flow from earlier ones of the same addresses and ports, whose host sockets may
        /// still have events on the way.
        let id: UInt64
        var state: TCPState
        var channel: (any Channel)?
        var effectiveMSS: UInt16
        var clientNextSeq: UInt32
        var serverNextSeq: UInt32
        var serverUnackedSeq: UInt32
        var peerWindow: UInt16
        var sendBuffer: Data
        var unacked: [UnackedSegment]
        var outOfOrder: [UInt32: Data]
        var hostEOF: Bool
        var finSentToMac: Bool
        var macFinReceived: Bool
        var lastActivity: Date
        var readPaused: Bool
        /// The host's data waits because too much for this flow is still in the queue to the Mac.
        var waitsForQueue = false
        /// Bytes from the Mac that the host socket has not taken yet.
        var hostPendingBytes = 0
        /// When to probe a peer that closed its window, while it is closed.
        var nextProbeAt: Date?
        var probeInterval = UserspaceNATEngine.tcpProbeBase
        var unansweredProbes = 0

        // Retransmission timer (RFC 6298). A Mac may be behind a modem that needs half a second for
        // one packet, so the timer follows the round-trip time that the connection really has.
        var smoothedRTT: TimeInterval?
        var rttVariation: TimeInterval = 0
        /// How long the oldest segment may stay unacknowledged; one second until something was
        /// measured, and never less (RFC 6298 rules 2.1 and 2.4).
        var retransmitTimeout: TimeInterval = 1
        /// When the timer last started.
        var timerStart = Date()

        /// Takes one measured round-trip time (RFC 6298 rules 2.2 and 2.3).
        mutating func noteRoundTrip(_ measured: TimeInterval) {
            let rtt = max(0, measured)
            if let smoothed = smoothedRTT {
                rttVariation = 0.75 * rttVariation + 0.25 * abs(smoothed - rtt)
                smoothedRTT = 0.875 * smoothed + 0.125 * rtt
            } else {
                smoothedRTT = rtt
                rttVariation = rtt / 2
            }
            let margin = max(UserspaceNATEngine.maintenanceInterval, 4 * rttVariation)
            retransmitTimeout = min(max(1, (smoothedRTT ?? rtt) + margin), UserspaceNATEngine.tcpRetransmitMax)
        }

        /// The timer ran out: wait twice as long, until a new measurement (RFC 6298 rule 5.5, and
        /// Karn's algorithm in section 3).
        mutating func backOffRetransmitTimeout() {
            retransmitTimeout = min(2 * retransmitTimeout, UserspaceNATEngine.tcpRetransmitMax)
        }

        // Congestion control (RFC 5681, RFC 6582). A Mac offers a window of many segments and then
        // drops part of a burst that fills it, so what it takes has to be found out.
        /// Bytes that may be unacknowledged at once, however large the Mac's window is.
        var congestionWindow = 0
        /// Below this, the congestion window grows by a segment for every acknowledgment.
        var slowStartThreshold = Int.max
        var duplicateAcks = 0
        /// While lost data is being sent again: the end of all data sent when the loss was noticed.
        var recoverySeq: UInt32?

        var bytesInFlight: Int { Int(serverNextSeq &- serverUnackedSeq) }

        /// At most four segments to begin with (RFC 5681 section 3.1).
        var initialCongestionWindow: Int { min(4 * Int(effectiveMSS), max(2 * Int(effectiveMSS), 4380)) }

        /// Data was lost: send at half the speed once it has arrived (RFC 5681 section 3.1, equation 4).
        mutating func noteLoss(window: Int) {
            if recoverySeq == nil {
                slowStartThreshold = max(bytesInFlight / 2, 2 * Int(effectiveMSS))
            }
            congestionWindow = window
            recoverySeq = serverNextSeq
        }

        /// Counts an acknowledgment. Returns whether the oldest unacknowledged segment is lost and
        /// has to go out again now rather than when its timer runs out.
        mutating func noteAcknowledgment(from old: UInt32, to new: UInt32, isDuplicate: Bool) -> Bool {
            let mss = Int(effectiveMSS)
            if congestionWindow == 0 { congestionWindow = initialCongestionWindow }
            guard new != old else {
                guard isDuplicate, recoverySeq == nil else { return false }
                duplicateAcks += 1
                // Fast retransmit (RFC 5681 section 3.2).
                guard duplicateAcks == 3 else { return false }
                noteLoss(window: max(bytesInFlight / 2, 2 * mss))
                return true
            }
            duplicateAcks = 0
            if let end = recoverySeq {
                if Int32(bitPattern: new &- end) >= 0 {
                    recoverySeq = nil
                    congestionWindow = slowStartThreshold
                    return false
                }
                // A partial acknowledgment: the next segment was lost too (RFC 6582 section 3.2, step 3).
                return !unacked.isEmpty
            }
            let acknowledged = Int(new &- old)
            congestionWindow += congestionWindow < slowStartThreshold
                ? min(acknowledged, mss)
                : max(1, mss * mss / max(congestionWindow, 1))
            congestionWindow = min(congestionWindow, Int(UInt16.max))
            return false
        }

        /// Room left for data from the Mac. Unsent bytes count against it so that a slow server
        /// slows the Mac down instead of filling memory (RFC 9293 section 3.8.6).
        var receiveWindow: UInt16 {
            UInt16(max(0, Int(UserspaceNATEngine.localReceiveWindow) - hostPendingBytes))
        }
    }

    private let gatewayIP: IPv4Address
    /// The DNS server that the user chose. `nil`: this computer's, whichever it is at the moment.
    private let dnsServer: IPv4Address?
    private let systemDNSServer: @Sendable () -> IPv4Address
    private var systemDNS: (server: IPv4Address, readAt: ContinuousClock.Instant)?
    private let maxTCPMSS: UInt16
    private let enableICMPProxy: Bool
    private let hostServices: NATHostServices
    private let emitIPv4: @Sendable (Data) async -> Void

    private let eventLoopGroup: MultiThreadedEventLoopGroup
    private let icmpQueue = DispatchQueue(label: "com.codebutler.aftertalk.macip.icmp", qos: .utility)
    private var udpFlows: [NATFlowKey: UDPFlow] = [:]
    private var tcpFlows: [NATFlowKey: TCPFlow] = [:]
    private var nextIPID: UInt16 = 1
    private var nextFlowID: UInt64 = 0
    /// Host connections being opened, by client. They outlive a flow the client has reset.
    private var pendingConnects: [IPv4Address: Int] = [:]
    private var pingsInFlight = 0

    private var icmpEchoReplies: UInt64 = 0
    private var udpPacketsForwarded: UInt64 = 0
    private var tcpSegmentsForwarded: UInt64 = 0

    private enum TCPHostEvent: Sendable {
        case data(NATFlowKey, id: UInt64, Data)
        case written(NATFlowKey, id: UInt64, count: Int)
        case eof(NATFlowKey, id: UInt64)
        case error(NATFlowKey, id: UInt64)
    }

    private struct OutboundTCPPacket: Sendable {
        var key: NATFlowKey
        var payloadCount: Int
        var data: Data
    }

    private var maintenanceTask: Task<Void, Never>?
    private var tcpEventContinuation: AsyncStream<TCPHostEvent>.Continuation?
    private var tcpEventTask: Task<Void, Never>?
    private var outboundContinuation: AsyncStream<OutboundTCPPacket>.Continuation?
    /// Payload bytes in the queue to the Macs, by flow.
    private var queuedBytes: [NATFlowKey: Int] = [:]
    private var outboundTask: Task<Void, Never>?
    private var isStopped = false

    private static let udpIdleTimeout: TimeInterval = 60
    /// Silence after which a TCP connection is dropped and reset. A variable for tests only.
    /// At least 2 hours 4 minutes, so that TCP keep-alives, which come every 2 hours, arrive in time (RFC 5382
    /// REQ-5).
    private var tcpIdleTimeout: TimeInterval = 7_500
    /// When a client is at its limit, connections silent for this long make room for new ones. A Mac that was
    /// switched off never closes its own.
    private var tcpEvictableAfter: TimeInterval = 300
    func setTCPEvictableAfter(_ seconds: TimeInterval) { tcpEvictableAfter = seconds }
    func setTCPIdleTimeout(_ seconds: TimeInterval) { tcpIdleTimeout = seconds }
    private static let tcpRetransmitMax: TimeInterval = 60
    /// How often timers are looked at.
    private static let maintenanceInterval: TimeInterval = 0.2
    private static let tcpMaxRetries = 8
    private static let maxSendBufferBytes = 65_536
    /// Most payload of one flow in the queue to the Macs. As much as the largest window, so a Mac that acknowledges
    /// what it received never waits for this. One that acknowledges early can't fill the queue.
    static let maxQueuedTCPBytes = 65_536
    private static let localReceiveWindow: UInt16 = 32_768
    private static let tcpProbeBase: TimeInterval = 0.5
    private static let tcpProbeMax: TimeInterval = 60

    // Every flow holds a file descriptor of this process, so clients get a limited share.
    static let maxTCPFlowsPerClient = 64
    static let maxUDPFlowsPerClient = 64
    private static let maxTCPFlows = 256
    private static let maxUDPFlows = 256
    private static let maxPingsInFlight = 64
    static let maxQueuedUDPReplies = 64

    /// - Parameters:
    ///   - dnsServer: Where to send DNS questions for the gateway's own address. `nil`: to this computer's DNS server,
    ///     which changes when the computer moves to another network.
    ///   - systemDNSServer: Finds out this computer's DNS server.
    public init(
        gatewayIP: IPv4Address,
        dnsServer: IPv4Address?,
        systemDNSServer: @escaping @Sendable () -> IPv4Address = { SystemDNSResolver.defaultDNSServer() },
        maxTCPMSS: UInt16 = MacIPMTU.clampedTCPMSS,
        enableICMPProxy: Bool = true,
        hostServices: NATHostServices = .standard,
        emitIPv4: @escaping @Sendable (Data) async -> Void
    ) {
        self.hostServices = hostServices
        self.gatewayIP = gatewayIP
        self.dnsServer = dnsServer
        self.systemDNSServer = systemDNSServer
        // Clamp to valid IPv4 TCP MSS bounds (536 default for MacIP DDP, up to 1460 for PPP MTU 1500).
        self.maxTCPMSS = max(64, min(maxTCPMSS, 1460))
        self.enableICMPProxy = enableICMPProxy
        self.emitIPv4 = emitIPv4
        self.eventLoopGroup = MultiThreadedEventLoopGroup(numberOfThreads: 2)
    }

    public func start() {
        guard maintenanceTask == nil else { return }
        isStopped = false
        ensureStreamsStarted()
        maintenanceTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.maintenanceInterval))
                guard !Task.isCancelled, let self else { break }
                await self.runMaintenanceTick()
            }
        }
    }

    /// Lazily initializes the FIFO TCP host event loop and FIFO outbound IPv4 emitter so
    /// NIO `channelRead`/`EOF` callbacks and multi-segment TCP bursts never reorder under load.
    private func ensureStreamsStarted() {
        if tcpEventTask == nil {
            var cont: AsyncStream<TCPHostEvent>.Continuation!
            let stream = AsyncStream<TCPHostEvent> { cont = $0 }
            tcpEventContinuation = cont
            tcpEventTask = Task { [weak self] in
                for await event in stream {
                    guard let self else { break }
                    switch event {
                    case .data(let key, let id, let data):
                        await self.handleTCPHostData(key: key, id: id, data: data)
                    case .written(let key, let id, let count):
                        await self.handleTCPHostWritten(key: key, id: id, count: count)
                    case .eof(let key, let id):
                        await self.handleTCPHostEOF(key: key, id: id)
                    case .error(let key, let id):
                        await self.handleTCPHostError(key: key, id: id)
                    }
                }
            }
        }
        if outboundTask == nil {
            let (stream, continuation) = AsyncStream.makeStream(of: OutboundTCPPacket.self)
            outboundContinuation = continuation
            let emit = self.emitIPv4
            outboundTask = Task { [weak self] in
                for await packet in stream {
                    await emit(packet.data)
                    if packet.payloadCount > 0 { await self?.leftQueue(packet.payloadCount, of: packet.key) }
                }
            }
        }
    }

    /// Enqueues an IPv4 packet synchronously onto the FIFO outbound emitter without suspending
    /// the actor, preventing reentrant `flushTCPSendQueue` calls from interleaving TCP segments.
    private func enqueueOutbound(_ data: Data, payloadCount: Int, key: NATFlowKey) {
        guard !isStopped else { return }
        // Only what is sent again can come this far. It is dropped like by a router with a full queue.
        guard payloadCount == 0 || queuedBytes[key, default: 0] + payloadCount <= 2 * Self.maxQueuedTCPBytes else { return }
        if payloadCount > 0 { queuedBytes[key, default: 0] += payloadCount }
        ensureStreamsStarted()
        outboundContinuation?.yield(OutboundTCPPacket(key: key, payloadCount: payloadCount, data: data))
    }

    /// What a connection has in the queue, and its next sequence number. For tests.
    func queueState(ofClientPort port: UInt16) -> (bytes: Int, nextSequence: UInt32)? {
        tcpFlows.first { $0.key.clientPort == port }.map { (queuedBytes[$0.key, default: 0], $0.value.serverNextSeq) }
    }

    /// The link to the Mac took a packet, so there is room for more.
    private func leftQueue(_ count: Int, of key: NATFlowKey) async {
        let remaining = queuedBytes[key, default: 0] - count
        queuedBytes[key] = remaining > 0 ? remaining : nil
        guard !isStopped, remaining <= Self.maxQueuedTCPBytes / 2, tcpFlows[key]?.waitsForQueue == true else { return }
        await flushTCPSendQueue(key: key)
        resumeReading(key: key)
    }

    public func stop() async {
        guard !isStopped else { return }
        isStopped = true
        maintenanceTask?.cancel()
        maintenanceTask = nil
        tcpEventContinuation?.finish()
        tcpEventContinuation = nil
        tcpEventTask?.cancel()
        tcpEventTask = nil
        outboundContinuation?.finish()
        outboundContinuation = nil
        outboundTask?.cancel()
        outboundTask = nil

        let udpChannels = udpFlows.values.map(\.channel)
        udpFlows.removeAll()
        for ch in udpChannels {
            try? await ch.close().get()
        }

        let tcpChannels = tcpFlows.values.compactMap(\.channel)
        tcpFlows.removeAll()
        for ch in tcpChannels {
            try? await ch.close().get()
        }

        try? await eventLoopGroup.shutdownGracefully()
    }

    public func snapshot() -> NATStatsSnapshot {
        NATStatsSnapshot(
            activeTCPConnections: tcpFlows.count,
            activeUDPFlows: udpFlows.count,
            icmpEchoReplies: icmpEchoReplies,
            udpPacketsForwarded: udpPacketsForwarded,
            tcpSegmentsForwarded: tcpSegmentsForwarded
        )
    }

    // MARK: - Inbound IPv4 Packet Dispatch (From Classic Mac)

    public func handleInboundPacket(_ packet: IPv4Packet) async {
        guard !isStopped else { return }
        guard let proto = IPProtocol(rawValue: packet.protocolNumber) else { return }

        switch proto {
        case .icmp:
            await handleICMP(packet)
        case .udp:
            await handleUDP(packet)
        case .tcp:
            await handleTCP(packet)
        }
    }

    // MARK: - ICMP Echo (Direct Gateway Reply + Unprivileged Proxy)

    private func handleICMP(_ packet: IPv4Packet) async {
        guard let icmp = ICMPPacket.parse(packet.payload, validateChecksum: true) else { return }
        guard icmp.type == ICMPPacket.typeEchoRequest, icmp.code == 0 else { return }

        // Direct reply when pinging the gateway IP itself.
        if packet.destination == gatewayIP {
            let replyICMP = ICMPPacket(
                type: ICMPPacket.typeEchoReply,
                code: 0,
                identifier: icmp.identifier,
                sequence: icmp.sequence,
                payload: icmp.payload
            )
            let replyIP = IPv4Packet(
                identification: allocateIPID(),
                ttl: 64,
                protocolNumber: IPProtocol.icmp.rawValue,
                source: packet.destination,
                destination: packet.source,
                payload: replyICMP.serialize()
            )
            icmpEchoReplies &+= 1
            await emitIPv4(replyIP.serialize())
            return
        }

        // Unprivileged ICMP Echo proxy (works rootless on macOS via SOCK_DGRAM + IPPROTO_ICMP).
        // Uses O_NONBLOCK + DispatchSourceRead + timer on `icmpQueue` so unanswered pings never
        // occupy a Swift cooperative executor thread or block a GCD worker thread.
        guard enableICMPProxy,
              !Self.isHostOnlyAddress(packet.destination),
              pingsInFlight < Self.maxPingsInFlight else { return }
        pingsInFlight += 1
        let srcIP = packet.source
        let dstIP = packet.destination
        let queue = icmpQueue
        Task { [weak self] in
            let reply = await Self.performUnprivilegedPingAsync(
                target: dstIP,
                identifier: icmp.identifier,
                sequence: icmp.sequence,
                payload: icmp.payload,
                queue: queue
            )
            await self?.pingFinished()
            guard let reply else { return }
            await self?.emitProxiedICMPReply(
                from: dstIP,
                to: srcIP,
                identifier: icmp.identifier,
                sequence: icmp.sequence,
                payload: reply
            )
        }
    }

    private func pingFinished() {
        pingsInFlight -= 1
    }

    private func emitProxiedICMPReply(
        from remoteIP: IPv4Address,
        to clientIP: IPv4Address,
        identifier: UInt16,
        sequence: UInt16,
        payload: Data
    ) async {
        guard !isStopped else { return }
        let replyICMP = ICMPPacket(
            type: ICMPPacket.typeEchoReply,
            code: 0,
            identifier: identifier,
            sequence: sequence,
            payload: payload
        )
        let replyIP = IPv4Packet(
            identification: allocateIPID(),
            ttl: 64,
            protocolNumber: IPProtocol.icmp.rawValue,
            source: remoteIP,
            destination: clientIP,
            payload: replyICMP.serialize()
        )
        icmpEchoReplies &+= 1
        await emitIPv4(replyIP.serialize())
    }

    /// Best-effort rootless ICMP echo using non-blocking `SOCK_DGRAM` + `IPPROTO_ICMP`
    /// monitored by `DispatchSource.makeReadSource` and a 1.5s timeout timer on `queue`.
    /// Silently returns `nil` on platforms/configs where unprivileged ICMP sockets are disabled.
    private static func performUnprivilegedPingAsync(
        target: IPv4Address,
        identifier: UInt16,
        sequence: UInt16,
        payload: Data,
        queue: DispatchQueue
    ) async -> Data? {
        #if canImport(Glibc)
        let sockType = Int32(SOCK_DGRAM.rawValue)
        #else
        let sockType = SOCK_DGRAM
        #endif
        let fd = socket(AF_INET, sockType, Int32(IPPROTO_ICMP))
        guard fd >= 0 else { return nil }

        // Configure non-blocking mode so `recv()` inside the DispatchSourceRead handler never blocks.
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        let reqPacket = ICMPPacket(
            type: ICMPPacket.typeEchoRequest,
            code: 0,
            identifier: identifier,
            sequence: sequence,
            payload: payload
        ).serialize()

        var addr = sockaddr_in()
        #if canImport(Darwin)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: target.rawValue.bigEndian)

        let sent = unsafe reqPacket.withUnsafeBytes { ptr -> Int in
            #if compiler(>=6.4)
            withUnsafePointer(to: &addr) { saPtr in
                unsafe saPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    unsafe sendto(fd, ptr.baseAddress, ptr.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            #else
            unsafe withUnsafePointer(to: &addr) { saPtr in
                unsafe saPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    unsafe sendto(fd, ptr.baseAddress, ptr.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            #endif
        }
        guard sent == reqPacket.count else {
            _ = close(fd)
            return nil
        }

        return await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
            /// `@unchecked` because only the queue of both sources touches `finished`.
            final class PingCompletionState: @unchecked Sendable {
                var finished = false
                let readSource: any DispatchSourceRead
                let timer: any DispatchSourceTimer

                init(readSource: any DispatchSourceRead, timer: any DispatchSourceTimer) {
                    self.readSource = readSource
                    self.timer = timer
                }

                func cancelSources() {
                    timer.cancel()
                    readSource.cancel()
                }
            }
            let readSource = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            let timer = DispatchSource.makeTimerSource(queue: queue)
            let state = PingCompletionState(readSource: readSource, timer: timer)

            let complete: @Sendable (Data?) -> Void = { result in
                guard !state.finished else { return }
                state.finished = true
                state.cancelSources()
                continuation.resume(returning: result)
            }

            readSource.setEventHandler {
                guard !state.finished else { return }
                // The largest IPv4 packet (RFC 791 §3.1). The system cuts off what does not fit.
                var recvBuf = [UInt8](repeating: 0, count: Int(UInt16.max))
                var sender = sockaddr_in()
                var senderLength = socklen_t(MemoryLayout<sockaddr_in>.size)
                #if compiler(>=6.4)
                let n = withUnsafeMutablePointer(to: &sender) { pointer in
                    unsafe pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        unsafe recvfrom(fd, &recvBuf, recvBuf.count, 0, $0, &senderLength)
                    }
                }
                #else
                let n = unsafe withUnsafeMutablePointer(to: &sender) { pointer in
                    unsafe pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        unsafe recvfrom(fd, &recvBuf, recvBuf.count, 0, $0, &senderLength)
                    }
                }
                #endif
                if n < 0 {
                    let err = errno
                    if err == EAGAIN || err == EWOULDBLOCK || err == EINTR {
                        return
                    }
                    complete(nil)
                    return
                }
                let sent = ICMPPacket(
                    type: ICMPPacket.typeEchoRequest, code: 0, identifier: identifier, sequence: sequence, payload: payload
                )
                let from = IPv4Address(rawValue: UInt32(bigEndian: sender.sin_addr.s_addr))
                guard n > 0, from == target, let answer = Self.echoAnswer(in: Data(recvBuf[..<n]), to: sent) else { return }
                complete(answer)
            }

            // Close the FD strictly inside the cancel handler after GCD deregisters it.
            readSource.setCancelHandler {
                _ = close(fd)
            }

            timer.schedule(deadline: .now() + .milliseconds(1500))
            timer.setEventHandler {
                complete(nil)
            }

            readSource.resume()
            timer.resume()
        }
    }

    /// The data of a ping answer, or `nil` if `received` is something else. Anyone can send to the socket, and the
    /// wait for the right answer goes on then.
    static func echoAnswer(in received: Data, to request: ICMPPacket) -> Data? {
        let bytes = [UInt8](received)
        // On macOS, SOCK_DGRAM IPPROTO_ICMP returns the IPv4 header + ICMP header; on Linux just ICMP.
        var offset = 0
        if bytes.count >= 28, bytes[0] >> 4 == 4 {
            let headerLength = Int(bytes[0] & 0x0F) * 4
            if headerLength >= 20, headerLength + 8 <= bytes.count { offset = headerLength }
        }
        guard bytes.count >= offset + 8,
              let answer = ICMPPacket.parse(Data(bytes[offset...]), validateChecksum: false),
              answer.type == ICMPPacket.typeEchoReply, answer.code == 0,
              answer.sequence == request.sequence,
              // Some hosts shorten the data.
              request.payload.starts(with: answer.payload) else { return nil }
        // macOS gives every such socket all answers. Linux sorts them by an identifier of its own, which it puts in
        // place of ours.
        #if canImport(Darwin)
        guard answer.identifier == request.identifier else { return nil }
        #endif
        return answer.payload
    }

    // MARK: - Virtual Gateway-to-Loopback Target Resolution

    /// Resolves the host-side IPv4 connect target for an outbound TCP connection initiated
    /// by a Classic Mac client (RFC 793 / RFC 3022 userspace NAT).
    ///
    /// When a Classic Mac connected over MacIP (KIP/DDP type 22) or PPP Dial-In (RFC 1661 /
    /// RFC 1332) connects to the virtual `gatewayIP` (e.g., `192.168.199.1:1984` or
    /// `192.168.200.1:1984`), this maps the host-side socket connect target to IPv4 loopback
    /// (`127.0.0.1`, RFC 1122 §3.2.1.3) while keeping `NATFlowKey.remoteIP` set to `gatewayIP`
    /// on every Mac-facing IPv4/TCP packet header and pseudo-header checksum (RFC 793 §3.1).
    /// This keeps host-local AfterTalk services (Retro Web Proxy, AFP TCP `:548`, LPR `:515`,
    /// TLS Bridge) reachable at a stable address even when the host is offline or its LAN/Wi-Fi
    /// IP changes. Only the ports in ``NATHostServices`` are reachable this way.
    ///
    /// - Parameters:
    ///   - remoteIP: Destination IPv4 address from the Classic Mac's inbound IPv4 header.
    ///   - gatewayIP: Virtual gateway IPv4 address configured on this NAT engine.
    /// - Returns: `IPv4Address.loopback` (`127.0.0.1`) when `remoteIP == gatewayIP`; otherwise `remoteIP`.
    public static func resolveTCPTargetIP(
        remoteIP: IPv4Address,
        gatewayIP: IPv4Address
    ) -> IPv4Address {
        // Redirect virtual gateway TCP connections to host loopback (RFC 1122 §3.2.1.3)
        // so host-local services bound to 0.0.0.0 or 127.0.0.1 answer without needing a routable LAN IP.
        remoteIP == gatewayIP ? .loopback : remoteIP
    }

    /// Resolves the host-side IPv4 destination for an outbound UDP datagram sent by a
    /// Classic Mac client (RFC 768 / RFC 3022 userspace NAT).
    ///
    /// Preserves transparent DNS forwarding (RFC 1035 §4.2.1): datagrams addressed to
    /// `gatewayIP:53` forward to the configured upstream `dnsServer`. All other UDP ports
    /// addressed to `gatewayIP` (such as RFC 4330 SNTP/NTP on port `123` or other host-local
    /// UDP services) map to IPv4 loopback (`127.0.0.1`, RFC 1122 §3.2.1.3), while preserving
    /// `NATFlowKey.remoteIP` (`gatewayIP`) on reply headers sent back to the Classic Mac.
    ///
    /// - Parameters:
    ///   - destinationIP: Destination IPv4 address from the Classic Mac's inbound IPv4 header.
    ///   - destinationPort: Destination UDP port from the Classic Mac's inbound UDP header.
    ///   - gatewayIP: Virtual gateway IPv4 address configured on this NAT engine.
    ///   - dnsServer: Upstream DNS resolver IPv4 address for transparent `gatewayIP:53` forwarding.
    /// - Returns: `dnsServer` for `gatewayIP:53`, `IPv4Address.loopback` for other `gatewayIP`
    ///   ports, or `destinationIP` unchanged for all external hosts.
    public static func resolveUDPTargetIP(
        destinationIP: IPv4Address,
        destinationPort: UInt16,
        gatewayIP: IPv4Address,
        dnsServer: IPv4Address
    ) -> IPv4Address {
        guard destinationIP == gatewayIP else { return destinationIP }
        // Preserve transparent DNS forwarding (RFC 1035) on gatewayIP:53; map all other
        // gatewayIP UDP ports to host loopback (RFC 1122 §3.2.1.3) for host-local services.
        return destinationPort == 53 ? dnsServer : .loopback
    }

    /// Whether `address` only has a meaning on this host or its links: "this network" and loopback
    /// (RFC 1122 section 3.2.1.3) and link-local (RFC 3927), where cloud hosts serve credentials.
    /// Such destinations must not leave the client (RFC 3927 section 2.7), so none is translated.
    static func isHostOnlyAddress(_ address: IPv4Address) -> Bool {
        let (a, b, _, _) = address.octets
        return a == 0 || a == 127 || (a == 169 && b == 254)
    }

    /// Whether clients may reach `port` at `destination`.
    private func isAllowed(_ destination: IPv4Address, port: UInt16, over proto: IPProtocol) -> Bool {
        // The operator chose this DNS server and it is handed out to clients, wherever it is. Long answers come over
        // TCP (RFC 7766 section 5).
        if port == 53, destination == gatewayIP || destination == dnsServer { return true }
        if destination == gatewayIP {
            return (proto == .tcp ? hostServices.tcpPorts : hostServices.udpPorts).contains(port)
        }
        return !Self.isHostOnlyAddress(destination)
    }

    func currentDNSServer() -> IPv4Address {
        if let dnsServer { return dnsServer }
        if let systemDNS, systemDNS.readAt + .seconds(5) > .now { return systemDNS.server }
        let server = systemDNSServer()
        systemDNS = (server, .now)
        return server
    }

    private func allocateFlowID() -> UInt64 {
        nextFlowID += 1
        return nextFlowID
    }

    // MARK: - UDP NAT

    private func handleUDP(_ packet: IPv4Packet) async {
        guard let udp = UDPPacket.parse(
            packet.payload,
            sourceIP: packet.source,
            destinationIP: packet.destination,
            validateChecksum: true
        ) else {
            return
        }

        let key = NATFlowKey(
            clientIP: packet.source,
            clientPort: udp.sourcePort,
            remoteIP: packet.destination,
            remotePort: udp.destinationPort
        )

        guard isAllowed(packet.destination, port: udp.destinationPort, over: .udp) else {
            natLogger.debug("NAT refused UDP from \(packet.source) to \(packet.destination):\(udp.destinationPort)")
            return
        }

        // Forward gatewayIP:53 to upstream DNS (RFC 1035), and map non-53 gatewayIP UDP
        // ports to 127.0.0.1 (RFC 1122 §3.2.1.3) while keeping `key.remoteIP == gatewayIP`
        // intact for Mac-facing reply IPv4/UDP headers.
        let targetIP = Self.resolveUDPTargetIP(
            destinationIP: packet.destination,
            destinationPort: udp.destinationPort,
            gatewayIP: gatewayIP,
            dnsServer: currentDNSServer()
        )
        let targetPort = udp.destinationPort

        // A Mac asks all its DNS questions from one port, so its flow has to follow a change of the server.
        if let old = udpFlows[key], old.targetIP != targetIP || !old.channel.isActive {
            udpFlows.removeValue(forKey: key)
            old.channel.close(promise: nil)
        }
        let flow: UDPFlow
        if var existing = udpFlows[key] {
            existing.lastActivity = Date()
            udpFlows[key] = existing
            flow = existing
        } else {
            guard let created = await createUDPFlow(key: key, targetIP: targetIP, targetPort: targetPort) else {
                return
            }
            flow = created
        }

        do {
            let remoteAddr = try SocketAddress(ipAddress: flow.targetIP.description, port: Int(flow.targetPort))
            var buf = flow.channel.allocator.buffer(capacity: udp.payload.count)
            buf.writeBytes(udp.payload)
            let envelope = AddressedEnvelope(remoteAddress: remoteAddr, data: buf)
            flow.channel.writeAndFlush(envelope, promise: nil)
            udpPacketsForwarded &+= 1
        } catch {
            natLogger.debug("NAT UDP send error to \(flow.targetIP):\(flow.targetPort): \(error)")
        }
    }

    private func createUDPFlow(key: NATFlowKey, targetIP: IPv4Address, targetPort: UInt16) async -> UDPFlow? {
        guard !isStopped else { return nil }
        makeRoomForUDPFlow(from: key.clientIP)
        let id = allocateFlowID()
        do {
            let remote = try SocketAddress(ipAddress: targetIP.description, port: Int(targetPort))
            // One reader per flow keeps the datagrams in order, and drops the oldest when a server sends faster
            // than the link to the Mac takes them, as a router with a full queue does.
            let (replies, queue) = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .bufferingNewest(Self.maxQueuedUDPReplies))
            let handler = NATUDPInboundHandler(key: key, remote: remote) { queue.yield($0) }
            // Leave SO_REUSEADDR disabled when binding ephemeral port `0` so concurrent NAT UDP
            // flows never collide on the same Linux ephemeral port (`udp_lib_get_port()`).
            let channel = try await DatagramBootstrap(group: eventLoopGroup)
                // SwiftNIO reads 2048 bytes by default, and the rest of a longer datagram would be lost.
                .channelOption(
                    ChannelOptions.recvAllocator, value: FixedSizeRecvByteBufferAllocator(capacity: 65_535)
                )
                .channelInitializer { ch in
                    ch.pipeline.addHandler(handler)
                }
                .bind(host: "0.0.0.0", port: 0)
                .get()
            channel.closeFuture.whenComplete { _ in queue.finish() }
            Task { [weak self] in
                for await payload in replies {
                    await self?.handleUDPHostResponse(key: key, id: id, payload: payload)
                }
            }

            // Re-check stop state and concurrent flow creation after suspension so we never
            // leak a newly bound UDP socket onto a stopped engine or overwrite an existing flow.
            guard !isStopped else {
                try? await channel.close().get()
                return nil
            }
            if var existing = udpFlows[key] {
                try? await channel.close().get()
                existing.lastActivity = Date()
                udpFlows[key] = existing
                return existing
            }

            let flow = UDPFlow(
                key: key,
                id: id,
                targetIP: targetIP,
                targetPort: targetPort,
                channel: channel,
                lastActivity: Date()
            )
            udpFlows[key] = flow
            // SwiftNIO closes the socket when the system refuses to send a packet, as it does without a network.
            channel.closeFuture.whenComplete { [weak self] _ in
                Task { [weak self] in await self?.removeUDPFlow(key, id: id) }
            }
            return flow
        } catch {
            natLogger.debug("NAT UDP bind failed: \(error)")
            return nil
        }
    }

    private func removeUDPFlow(_ key: NATFlowKey, id: UInt64) {
        if udpFlows[key]?.id == id { udpFlows.removeValue(forKey: key) }
    }

    /// Close the longest idle TCP flow if `client`, or all clients together, are at the limit and it has been
    /// silent long enough.
    private func makeRoomForTCPFlow(from client: IPv4Address) async {
        let own = tcpFlows.values.filter { $0.key.clientIP == client }
        let candidates: [TCPFlow]
        if own.count >= Self.maxTCPFlowsPerClient {
            candidates = own
        } else if tcpFlows.count >= Self.maxTCPFlows {
            candidates = Array(tcpFlows.values)
        } else {
            return
        }
        guard let oldest = candidates.min(by: { $0.lastActivity < $1.lastActivity }),
              Date().timeIntervalSince(oldest.lastActivity) > tcpEvictableAfter else { return }
        await teardownTCPFlow(key: oldest.key, sendRSTToMac: true)
    }

    /// Close the longest idle flow if `client`, or all clients together, are at the limit.
    private func makeRoomForUDPFlow(from client: IPv4Address) {
        let own = udpFlows.values.filter { $0.key.clientIP == client }
        let candidates: [UDPFlow]
        if own.count >= Self.maxUDPFlowsPerClient {
            candidates = own
        } else if udpFlows.count >= Self.maxUDPFlows {
            candidates = Array(udpFlows.values)
        } else {
            return
        }
        guard let oldest = candidates.min(by: { $0.lastActivity < $1.lastActivity }) else { return }
        udpFlows.removeValue(forKey: oldest.key)
        oldest.channel.close(promise: nil)
    }

    private func handleUDPHostResponse(key: NATFlowKey, id: UInt64, payload: Data) async {
        guard !isStopped, var flow = udpFlows[key], flow.id == id else { return }
        flow.lastActivity = Date()
        udpFlows[key] = flow

        let udp = UDPPacket(
            sourcePort: key.remotePort,
            destinationPort: key.clientPort,
            payload: payload
        )
        let udpData = udp.serialize(sourceIP: key.remoteIP, destinationIP: key.clientIP)
        let ipPacket = IPv4Packet(
            identification: allocateIPID(),
            ttl: 64,
            protocolNumber: IPProtocol.udp.rawValue,
            source: key.remoteIP,
            destination: key.clientIP,
            payload: udpData
        )
        udpPacketsForwarded &+= 1
        await emitIPv4(ipPacket.serialize())
    }

    // MARK: - TCP Userspace Proxy

    private func handleTCP(_ packet: IPv4Packet) async {
        guard let tcp = TCPPacket.parse(
            packet.payload,
            sourceIP: packet.source,
            destinationIP: packet.destination,
            validateChecksum: true
        ) else {
            return
        }

        let key = NATFlowKey(
            clientIP: packet.source,
            clientPort: tcp.sourcePort,
            remoteIP: packet.destination,
            remotePort: tcp.destinationPort
        )

        // RST tears down immediately.
        if tcp.flags.contains(.rst) {
            await teardownTCPFlow(key: key, sendRSTToMac: false)
            return
        }

        // New SYN initiates a host TCP socket connection.
        if tcp.flags.contains(.syn) && !tcp.flags.contains(.ack) {
            await handleTCPSYN(key: key, tcp: tcp)
            return
        }

        guard var flow = tcpFlows[key] else {
            // Unknown connection: send RST so Classic Mac recovers cleanly.
            if !tcp.flags.contains(.rst) {
                let rstSeq = tcp.flags.contains(.ack) ? tcp.acknowledgmentNumber : 0
                let rstAck = tcp.sequenceNumber &+ UInt32(tcp.payload.count) &+ (tcp.flags.contains(.fin) ? 1 : 0)
                await emitTCPPacket(
                    key: key,
                    sequence: rstSeq,
                    acknowledgment: rstAck,
                    flags: [.rst, .ack],
                    window: 0
                )
            }
            return
        }

        flow.lastActivity = Date()
        var lostSegment: UnackedSegment?

        // Process ACK number (handles 32-bit modular wraparound).
        if tcp.flags.contains(.ack) {
            lostSegment = acknowledge(tcp, on: &flow)
            if flow.state == .synReceived && flow.unacked.isEmpty {
                flow.state = .established
            } else if flow.state == .lastAck && flow.unacked.isEmpty {
                tcpFlows[key] = flow
                await teardownTCPFlow(key: key, sendRSTToMac: false)
                return
            }
        }

        if let lostSegment {
            emitTCPPacketSync(
                key: key,
                sequence: lostSegment.sequence,
                acknowledgment: flow.clientNextSeq,
                flags: lostSegment.flags,
                window: flow.receiveWindow,
                options: lostSegment.options,
                payload: lostSegment.payload
            )
        }

        var needAck = receivePayload(of: tcp, on: &flow)

        // RFC 9293 section 3.10.7.4: anything from before the window gets an acknowledgment. That
        // answers keep-alive probes (RFC 1122 section 4.2.3.6) and a FIN whose answer was lost.
        if tcp.payload.isEmpty, flow.state != .connecting, seqLess(tcp.sequenceNumber, flow.clientNextSeq) {
            needAck = true
        }

        if tcp.flags.contains(.fin), receiveFIN(of: tcp, on: &flow) {
            needAck = true
        }

        tcpFlows[key] = flow

        if flow.state == .closed {
            await emitTCPPacket(
                key: key,
                sequence: flow.serverNextSeq,
                acknowledgment: flow.clientNextSeq,
                flags: [.ack],
                window: flow.receiveWindow
            )
            await teardownTCPFlow(key: key, sendRSTToMac: false)
            return
        }

        // Flush queued host -> Mac data if window opened up; piggyback ACK if data was sent.
        let sentData = await flushTCPSendQueue(key: key)
        if needAck && !sentData {
            if let current = tcpFlows[key] {
                await emitTCPPacket(
                    key: key,
                    sequence: current.serverNextSeq,
                    acknowledgment: current.clientNextSeq,
                    flags: [.ack],
                    window: current.receiveWindow
                )
            }
        }

        resumeReading(key: key)
    }

    /// Takes the acknowledgment of `tcp` into account (32-bit sequence numbers wrap around).
    /// Returns the segment to send again when it shows that one was lost.
    private func acknowledge(_ tcp: TCPPacket, on flow: inout TCPFlow) -> UnackedSegment? {
        let ackNum = tcp.acknowledgmentNumber
        guard seqLessOrEqual(flow.serverUnackedSeq, ackNum), seqLessOrEqual(ackNum, flow.serverNextSeq) else {
            return nil
        }
        var lostSegment: UnackedSegment?
        // RFC 5681 section 2: a duplicate carries no data and leaves the window as it was.
        let isDuplicate = tcp.payload.isEmpty && !tcp.flags.contains(.fin)
            && tcp.windowSize == flow.peerWindow && !flow.unacked.isEmpty
        let previous = flow.serverUnackedSeq
        flow.serverUnackedSeq = ackNum
        let acknowledged = flow.unacked.prefix { seqLessOrEqual($0.endSequence, ackNum) }
        if let newest = acknowledged.last {
            // After a loss, the acknowledgment also waited for data that was sent again.
            if flow.recoverySeq == nil, !acknowledged.contains(where: \.wasResent) {
                flow.noteRoundTrip(Date().timeIntervalSince(newest.sentAt))
            }
            flow.timerStart = Date() // RFC 6298 rule 5.3
        }
        flow.unacked.removeFirst(acknowledged.count)
        flow.peerWindow = tcp.windowSize
        if flow.noteAcknowledgment(from: previous, to: ackNum, isDuplicate: isDuplicate), flow.peerWindow > 0 {
            flow.unacked[0].wasResent = true
            flow.timerStart = Date()
            lostSegment = flow.unacked[0]
        }

        // The Mac answers, so nothing sent so far counts towards giving up on it. It may
        // keep its window closed for as long as it likes (RFC 1122 section 4.2.2.17).
        flow.unansweredProbes = 0
        if !flow.unacked.isEmpty {
            flow.unacked[0].retries = 0
        }
        if flow.peerWindow > 0, flow.nextProbeAt != nil {
            flow.nextProbeAt = nil
            flow.probeInterval = Self.tcpProbeBase
            flow.timerStart = .distantPast
        }
        return lostSegment
    }

    /// Passes the payload of `tcp` on to the host. Returns whether it needs an acknowledgment.
    private func receivePayload(of tcp: TCPPacket, on flow: inout TCPFlow) -> Bool {
        guard !tcp.payload.isEmpty else { return false }
        if tcp.payload.count > Int(flow.receiveWindow) {
            // Beyond the window we offered; the Mac sends it again once there is room.
        } else if tcp.sequenceNumber == flow.clientNextSeq {
            flow.clientNextSeq &+= UInt32(tcp.payload.count)
            writeToHostChannel(&flow, data: tcp.payload)
            tcpSegmentsForwarded &+= 1

            deliverOutOfOrderSegments(&flow)
        } else if seqLess(tcp.sequenceNumber, flow.clientNextSeq) {
            // Retransmission / overlap: handle partial new tail if any, then re-ACK.
            let overlap = Int(flow.clientNextSeq &- tcp.sequenceNumber)
            if overlap < tcp.payload.count {
                let fresh = Data(tcp.payload.dropFirst(overlap))
                flow.clientNextSeq &+= UInt32(fresh.count)
                writeToHostChannel(&flow, data: fresh)
                tcpSegmentsForwarded &+= 1
                deliverOutOfOrderSegments(&flow)
            }
        } else {
            // Future out-of-order segment: buffer up to 16 segments and send dup-ACK.
            if flow.outOfOrder.count < 16 {
                flow.outOfOrder[tcp.sequenceNumber] = tcp.payload
            }
        }
        return true
    }

    /// Ends the Mac's side once all bytes before its FIN have arrived. Returns whether they have.
    private func receiveFIN(of tcp: TCPPacket, on flow: inout TCPFlow) -> Bool {
        guard tcp.sequenceNumber &+ UInt32(tcp.payload.count) == flow.clientNextSeq else { return false }
        flow.clientNextSeq &+= 1
        flow.macFinReceived = true
        if flow.hostPendingBytes == 0 {
            flow.channel?.close(mode: .output, promise: nil)
        } // Otherwise `handleTCPHostWritten` does, once the data is out.

        switch flow.state {
        case .established, .synReceived:
            flow.state = .finWait
        case .closeWait:
            flow.state = flow.unacked.isEmpty ? .closed : .lastAck
        default:
            break
        }
        return true
    }

    /// Reads from the host's socket again once half of the send buffer is free.
    private func resumeReading(key: NATFlowKey) {
        if var updated = tcpFlows[key], updated.readPaused, updated.sendBuffer.count < Self.maxSendBufferBytes / 2 {
            updated.readPaused = false
            tcpFlows[key] = updated
            updated.channel?.setOption(ChannelOptions.autoRead, value: true).whenFailure { _ in }
        }
    }

    private func handleTCPSYN(key: NATFlowKey, tcp: TCPPacket) async {
        // Duplicate SYN while connecting or synReceived: re-send SYN-ACK if already connected.
        if let existing = tcpFlows[key] {
            if existing.state == .synReceived, let synAckSeg = existing.unacked.first {
                tcpFlows[key]?.unacked[0].wasResent = true
                await emitTCPPacket(
                    key: key,
                    sequence: synAckSeg.sequence,
                    acknowledgment: existing.clientNextSeq,
                    flags: synAckSeg.flags,
                    window: Self.localReceiveWindow,
                    options: synAckSeg.options
                )
                return
            } else if existing.state == .connecting {
                return
            } else {
                await teardownTCPFlow(key: key, sendRSTToMac: false)
            }
        }

        await makeRoomForTCPFlow(from: key.clientIP)
        let ownFlows = tcpFlows.values.count { $0.key.clientIP == key.clientIP && $0.state != .connecting }
        guard isAllowed(key.remoteIP, port: key.remotePort, over: .tcp),
              ownFlows + pendingConnects[key.clientIP, default: 0] < Self.maxTCPFlowsPerClient,
              tcpFlows.count < Self.maxTCPFlows,
              pendingConnects.values.reduce(0, +) < Self.maxTCPFlows else {
            natLogger.debug("NAT refused TCP from \(key.clientIP) to \(key.remoteIP):\(key.remotePort)")
            emitTCPPacketSync(
                key: key,
                sequence: 0,
                acknowledgment: tcp.sequenceNumber &+ 1,
                flags: [.rst, .ack],
                window: 0
            )
            return
        }

        let clientMSS = tcp.mssOption ?? maxTCPMSS
        let clampedMSS = max(128, min(clientMSS, maxTCPMSS))
        let serverISN = UInt32.random(in: 1...0x7FFF_FFFF)

        let id = allocateFlowID()
        let flow = TCPFlow(
            key: key,
            id: id,
            state: .connecting,
            channel: nil,
            effectiveMSS: clampedMSS,
            clientNextSeq: tcp.sequenceNumber &+ 1,
            serverNextSeq: serverISN,
            serverUnackedSeq: serverISN,
            peerWindow: tcp.windowSize,
            sendBuffer: Data(),
            unacked: [],
            outOfOrder: [:],
            hostEOF: false,
            finSentToMac: false,
            macFinReceived: false,
            lastActivity: Date(),
            readPaused: false
        )
        tcpFlows[key] = flow

        ensureStreamsStarted()
        let eventCont = tcpEventContinuation
        let handler = NATTCPInboundHandler(
            onData: { data in
                eventCont?.yield(.data(key, id: id, data))
            },
            onEOF: {
                eventCont?.yield(.eof(key, id: id))
            },
            onError: {
                eventCont?.yield(.error(key, id: id))
            }
        )

        let bootstrap = ClientBootstrap(group: eventLoopGroup)
            .connectTimeout(.seconds(10))
            .channelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .channelOption(ChannelOptions.tcpOption(.tcp_nodelay), value: 1)
            .channelOption(ChannelOptions.allowRemoteHalfClosure, value: true)
            .channelInitializer { ch in
                ch.pipeline.addHandler(handler)
            }

        // Map virtual gatewayIP TCP connections to host loopback (127.0.0.1, RFC 1122 §3.2.1.3)
        // while preserving `key.remoteIP` (`gatewayIP`) on all Mac-facing IPv4/TCP headers.
        let targetIP = key.remoteIP == gatewayIP && key.remotePort == 53
            ? currentDNSServer()
            : Self.resolveTCPTargetIP(remoteIP: key.remoteIP, gatewayIP: gatewayIP)

        pendingConnects[key.clientIP, default: 0] += 1
        Task { [weak self] in
            do {
                let channel = try await bootstrap.connect(host: targetIP.description, port: Int(key.remotePort)).get()
                await self?.handleTCPHostConnected(key: key, id: id, channel: channel)
            } catch {
                natLogger.debug("NAT TCP connect to \(targetIP):\(key.remotePort) (for \(key.remoteIP):\(key.remotePort)) failed: \(error)")
                await self?.handleTCPHostConnectFailed(key: key, id: id)
            }
        }
    }

    private func connectFinished(for client: IPv4Address) {
        let remaining = pendingConnects[client, default: 0] - 1
        pendingConnects[client] = remaining > 0 ? remaining : nil
    }

    private func handleTCPHostConnected(key: NATFlowKey, id: UInt64, channel: any Channel) async {
        connectFinished(for: key.clientIP)
        guard !isStopped, var flow = tcpFlows[key], flow.id == id, flow.state == .connecting else {
            channel.close(promise: nil)
            return
        }

        flow.channel = channel
        flow.state = .synReceived
        let synSeq = flow.serverNextSeq
        let mssOpt = TCPPacket.mssOptionData(flow.effectiveMSS)
        let seg = UnackedSegment(
            sequence: synSeq,
            flags: [.syn, .ack],
            options: mssOpt,
            payload: Data(),
            sentAt: Date(),
            retries: 0
        )
        flow.serverNextSeq = synSeq &+ 1
        flow.unacked.append(seg)
        flow.timerStart = Date()
        flow.lastActivity = Date()
        tcpFlows[key] = flow

        await emitTCPPacket(
            key: key,
            sequence: synSeq,
            acknowledgment: flow.clientNextSeq,
            flags: [.syn, .ack],
            window: flow.receiveWindow,
            options: mssOpt
        )
    }

    private func handleTCPHostConnectFailed(key: NATFlowKey, id: UInt64) async {
        connectFinished(for: key.clientIP)
        guard let flow = tcpFlows[key], flow.id == id else { return }
        tcpFlows.removeValue(forKey: key)
        await emitTCPPacket(
            key: key,
            sequence: 0,
            acknowledgment: flow.clientNextSeq,
            flags: [.rst, .ack],
            window: 0
        )
    }

    private func handleTCPHostError(key: NATFlowKey, id: UInt64) async {
        guard tcpFlows[key]?.id == id else { return }
        await teardownTCPFlow(key: key, sendRSTToMac: true)
    }

    /// The host socket took `count` bytes from the Mac.
    private func handleTCPHostWritten(key: NATFlowKey, id: UInt64, count: Int) {
        guard !isStopped, var flow = tcpFlows[key], flow.id == id else { return }
        let wasTight = flow.receiveWindow < Self.localReceiveWindow / 2
        flow.hostPendingBytes -= count
        tcpFlows[key] = flow
        if flow.macFinReceived {
            if flow.hostPendingBytes == 0 {
                flow.channel?.close(mode: .output, promise: nil)
            }
        } else if wasTight, flow.receiveWindow >= Self.localReceiveWindow / 2 {
            // The Mac may be waiting for the window to open.
            emitTCPPacketSync(
                key: key,
                sequence: flow.serverNextSeq,
                acknowledgment: flow.clientNextSeq,
                flags: [.ack],
                window: flow.receiveWindow
            )
        }
    }

    private func handleTCPHostData(key: NATFlowKey, id: UInt64, data: Data) async {
        guard !isStopped, var flow = tcpFlows[key], flow.id == id else { return }
        flow.sendBuffer.append(data)
        flow.lastActivity = Date()
        if flow.sendBuffer.count >= Self.maxSendBufferBytes && !flow.readPaused {
            flow.readPaused = true
            flow.channel?.setOption(ChannelOptions.autoRead, value: false).whenFailure { _ in }
        }
        tcpFlows[key] = flow

        _ = await flushTCPSendQueue(key: key)
    }

    private func handleTCPHostEOF(key: NATFlowKey, id: UInt64) async {
        guard !isStopped, var flow = tcpFlows[key], flow.id == id else { return }
        flow.hostEOF = true
        flow.lastActivity = Date()
        tcpFlows[key] = flow

        _ = await flushTCPSendQueue(key: key)
    }

    @discardableResult
    private func flushTCPSendQueue(key: NATFlowKey) async -> Bool {
        guard var flow = tcpFlows[key] else { return false }
        guard flow.state == .established || flow.state == .finWait || flow.state == .closeWait else {
            return false
        }

        var packetsToEmit: [(seq: UInt32, ack: UInt32, flags: TCPFlags, payload: Data)] = []
        if flow.congestionWindow == 0 { flow.congestionWindow = flow.initialCongestionWindow }
        if flow.unacked.isEmpty { flow.timerStart = Date() } // RFC 6298 rule 5.1
        let window = max(0, min(Int(flow.peerWindow), flow.congestionWindow) - flow.bytesInFlight)
        let room = max(0, Self.maxQueuedTCPBytes - queuedBytes[key, default: 0])
        var availableWindow = min(window, room)

        while !flow.sendBuffer.isEmpty && availableWindow > 0 {
            let wanted = min(flow.sendBuffer.count, Int(flow.effectiveMSS))
            let chunkLen = min(wanted, availableWindow)
            // Do not cut segments to a sliver of window while the Mac still has data to
            // acknowledge (RFC 1122 section 4.2.3.4).
            if chunkLen < wanted && !flow.unacked.isEmpty { break }
            let chunk = Data(flow.sendBuffer.prefix(chunkLen))
            flow.sendBuffer.discardFirst(chunkLen)

            let seq = flow.serverNextSeq
            let isLastBuffered = flow.sendBuffer.isEmpty
            let flags: TCPFlags = isLastBuffered ? [.ack, .psh] : [.ack]
            flow.serverNextSeq &+= UInt32(chunk.count)
            availableWindow -= chunk.count

            let seg = UnackedSegment(
                sequence: seq,
                flags: flags,
                options: Data(),
                payload: chunk,
                sentAt: Date(),
                retries: 0
            )
            flow.unacked.append(seg)
            packetsToEmit.append((seq, flow.clientNextSeq, flags, chunk))
        }

        flow.waitsForQueue = !flow.sendBuffer.isEmpty && room < window

        // Once all host bytes are flushed and host closed, send FIN|ACK to Mac.
        if flow.hostEOF && flow.sendBuffer.isEmpty && !flow.finSentToMac {
            flow.finSentToMac = true
            let finSeq = flow.serverNextSeq
            flow.serverNextSeq &+= 1
            let finSeg = UnackedSegment(
                sequence: finSeq,
                flags: [.fin, .ack],
                options: Data(),
                payload: Data(),
                sentAt: Date(),
                retries: 0
            )
            flow.unacked.append(finSeg)
            flow.state = flow.macFinReceived ? .lastAck : .closeWait
            packetsToEmit.append((finSeq, flow.clientNextSeq, [.fin, .ack], Data()))
        }

        tcpFlows[key] = flow

        for pkt in packetsToEmit {
            tcpSegmentsForwarded &+= 1
            emitTCPPacketSync(
                key: key,
                sequence: pkt.seq,
                acknowledgment: pkt.ack,
                flags: pkt.flags,
                window: flow.receiveWindow,
                payload: pkt.payload
            )
        }
        return !packetsToEmit.isEmpty
    }

    private func teardownTCPFlow(key: NATFlowKey, sendRSTToMac: Bool) async {
        guard let flow = tcpFlows.removeValue(forKey: key) else { return }
        flow.channel?.close(promise: nil)
        if sendRSTToMac && !isStopped {
            await emitTCPPacket(
                key: key,
                sequence: flow.serverNextSeq,
                acknowledgment: flow.clientNextSeq,
                flags: [.rst, .ack],
                window: 0
            )
        }
    }

    /// Pass on the segments that arrived early and are due now. A segment that the Mac cut differently when it sent
    /// the data again can start before the next expected byte; the part that is new is used and the rest dropped,
    /// so that no old segment keeps its place in the buffer.
    private func deliverOutOfOrderSegments(_ flow: inout TCPFlow) {
        while let sequence = flow.outOfOrder.keys.first(where: { seqLessOrEqual($0, flow.clientNextSeq) }),
              let segment = flow.outOfOrder.removeValue(forKey: sequence) {
            let known = Int(flow.clientNextSeq &- sequence)
            guard known < segment.count else { continue }
            let fresh = Data(segment.dropFirst(known))
            flow.clientNextSeq &+= UInt32(fresh.count)
            writeToHostChannel(&flow, data: fresh)
            tcpSegmentsForwarded &+= 1
        }
    }

    private func writeToHostChannel(_ flow: inout TCPFlow, data: Data) {
        guard let channel = flow.channel else { return }
        var buf = channel.allocator.buffer(capacity: data.count)
        buf.writeBytes(data)
        flow.hostPendingBytes += data.count
        let (key, id, count) = (flow.key, flow.id, data.count)
        let eventCont = tcpEventContinuation
        channel.writeAndFlush(buf).whenComplete { _ in
            eventCont?.yield(.written(key, id: id, count: count))
        }
    }

    private func emitTCPPacketSync(
        key: NATFlowKey,
        sequence: UInt32,
        acknowledgment: UInt32,
        flags: TCPFlags,
        window: UInt16,
        options: Data = Data(),
        payload: Data = Data()
    ) {
        let tcp = TCPPacket(
            sourcePort: key.remotePort,
            destinationPort: key.clientPort,
            sequenceNumber: sequence,
            acknowledgmentNumber: acknowledgment,
            flags: flags,
            windowSize: window,
            options: options,
            payload: payload
        )
        let tcpData = tcp.serialize(sourceIP: key.remoteIP, destinationIP: key.clientIP)
        let ipPacket = IPv4Packet(
            identification: allocateIPID(),
            ttl: 64,
            protocolNumber: IPProtocol.tcp.rawValue,
            source: key.remoteIP,
            destination: key.clientIP,
            payload: tcpData
        )
        enqueueOutbound(ipPacket.serialize(), payloadCount: payload.count, key: key)
    }

    private func emitTCPPacket(
        key: NATFlowKey,
        sequence: UInt32,
        acknowledgment: UInt32,
        flags: TCPFlags,
        window: UInt16,
        options: Data = Data(),
        payload: Data = Data()
    ) async {
        emitTCPPacketSync(
            key: key,
            sequence: sequence,
            acknowledgment: acknowledgment,
            flags: flags,
            window: window,
            options: options,
            payload: payload
        )
    }

    // MARK: - Maintenance (UDP Idle Expiry + TCP Retransmission)

    private func runMaintenanceTick() async {
        guard !isStopped else { return }
        let now = Date()

        // 1. Clean up idle UDP flows.
        var expiredUDP: [UDPFlow] = []
        for (key, flow) in udpFlows where now.timeIntervalSince(flow.lastActivity) > Self.udpIdleTimeout {
            expiredUDP.append(flow)
            udpFlows.removeValue(forKey: key)
        }
        for flow in expiredUDP {
            flow.channel.close(promise: nil)
        }

        // 2. TCP retransmission & idle cleanup.
        var toTeardown: [(NATFlowKey, Bool)] = []
        var toRetransmit: [(NATFlowKey, UnackedSegment, UInt32)] = []

        for (key, var flow) in tcpFlows {
            if now.timeIntervalSince(flow.lastActivity) > tcpIdleTimeout {
                // Tell the Mac, or it waits for data on a connection that is gone.
                toTeardown.append((key, true))
                continue
            }
            if flow.peerWindow == 0, flow.state != .connecting, flow.state != .synReceived {
                // Closed window: probe it, ever more slowly, for as long as the Mac answers
                // (RFC 1122 section 4.2.2.17).
                guard !flow.unacked.isEmpty || !flow.sendBuffer.isEmpty else { continue }
                guard let probeAt = flow.nextProbeAt else {
                    flow.nextProbeAt = now + flow.probeInterval
                    tcpFlows[key] = flow
                    continue
                }
                guard now >= probeAt else { continue }
                if flow.unansweredProbes >= Self.tcpMaxRetries {
                    toTeardown.append((key, true))
                    continue
                }
                if flow.unacked.isEmpty {
                    let byte = Data(flow.sendBuffer.prefix(1))
                    flow.sendBuffer.removeFirst()
                    flow.unacked.append(UnackedSegment(
                        sequence: flow.serverNextSeq,
                        flags: [.ack],
                        options: Data(),
                        payload: byte,
                        sentAt: now,
                        retries: 0
                    ))
                    flow.serverNextSeq &+= 1
                }
                flow.unacked[0].wasResent = true
                flow.timerStart = now
                flow.unansweredProbes += 1
                flow.probeInterval = min(flow.probeInterval * 2, Self.tcpProbeMax)
                flow.nextProbeAt = now + flow.probeInterval
                tcpFlows[key] = flow
                toRetransmit.append((key, flow.unacked[0], flow.clientNextSeq))
                continue
            }
            if !flow.unacked.isEmpty {
                var oldest = flow.unacked[0]
                if now.timeIntervalSince(flow.timerStart) >= flow.retransmitTimeout {
                    if oldest.retries >= Self.tcpMaxRetries {
                        toTeardown.append((key, true))
                        continue
                    }
                    oldest.retries += 1
                    oldest.wasResent = true
                    flow.unacked[0] = oldest
                    flow.timerStart = now
                    flow.backOffRetransmitTimeout()
                    flow.noteLoss(window: Int(flow.effectiveMSS)) // RFC 5681 section 3.1
                    tcpFlows[key] = flow
                    toRetransmit.append((key, oldest, flow.clientNextSeq))
                }
            }
        }

        for (key, sendRST) in toTeardown {
            await teardownTCPFlow(key: key, sendRSTToMac: sendRST)
        }
        for (key, seg, ackNum) in toRetransmit {
            await emitTCPPacket(
                key: key,
                sequence: seg.sequence,
                acknowledgment: ackNum,
                flags: seg.flags,
                window: tcpFlows[key]?.receiveWindow ?? Self.localReceiveWindow,
                options: seg.options,
                payload: seg.payload
            )
        }
    }

    private func allocateIPID() -> UInt16 {
        let id = nextIPID
        nextIPID &+= 1
        if nextIPID == 0 { nextIPID = 1 }
        return id
    }

    private func seqLess(_ a: UInt32, _ b: UInt32) -> Bool {
        Int32(bitPattern: a &- b) < 0
    }

    private func seqLessOrEqual(_ a: UInt32, _ b: UInt32) -> Bool {
        Int32(bitPattern: a &- b) <= 0
    }

}

#endif
