// AppleTalkNode.swift
// AppleTalkCore
//
// One AppleTalk node on one frame device, multiplexed by DDP socket the way a
// Mac's .MPP driver is: one hardware address, one node address acquired once,
// one reader of the device, and any number of sockets each read by its own
// client (an ASP server's listening socket, one socket per ASP workstation
// session, ...). The node runs the names information socket (NBP, socket 2)
// and the echoer (AEP, socket 4) itself.
//
// Why: a LocalAppleTalkService drains its device, so two of them on one
// device steal each other's frames, and each acquired its own address. Here
// exactly one service reads the device and the node routes every datagram to
// the socket it is addressed to.
//
//   device ─▶ LocalAppleTalkService ─▶ pump ─▶ route ─┬─▶ socket 2, 4 ─▶ services task (NBP, AEP)
//                                                    ├─▶ bound socket N ─▶ its queue ─▶ its reader
//                                                    └─▶ unbound: dropped, counted
//
// Every queue is bounded and drops its oldest datagram when full, so a slow
// or dead reader costs at most its queue and never stalls the others.

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
import Logging

private let logger = Logger(label: "com.codebutler.aftertalk.node")

public enum AppleTalkNodeError: Error, Sendable, Equatable, CustomStringConvertible {
    /// The node was closed.
    case closed
    /// That socket number is bound already.
    case socketInUse(UInt8)
    /// Every dynamic socket (128–254) is bound.
    case noFreeSocket
    /// 0, 255 and the node's own sockets (2, 4) cannot be bound.
    case invalidSocket(UInt8)
    /// An NBP name field is empty or longer than 32 bytes.
    case invalidName
    /// Too many names registered, or too many lookups pending.
    case limitReached

    public var description: String {
        switch self {
        case .closed: "the node is closed"
        case .socketInUse(let socket): "socket \(socket) is in use"
        case .noFreeSocket: "no free dynamic socket"
        case .invalidSocket(let socket): "socket \(socket) cannot be bound"
        case .invalidName: "NBP names are 1 to 32 bytes"
        case .limitReached: "too many names or lookups"
        }
    }
}

/// A socket that knows its full internet address. A client that runs over
/// one (`AppleTalkTransport`) takes the address from it instead of acquiring
/// its own.
public protocol AppleTalkBoundSocketIO: AppleTalkDatagramIO {
    var boundAddress: AppleTalkAddress { get }
}

/// An IO that wants to hear when nothing answered a datagram sent to an
/// address, so its address mapping is verified before the next send.
public protocol AppleTalkDeliveryFeedback: Sendable {
    func deliveryFailed(to address: AppleTalkAddress) async
}

/// An IO that can send the reply to one received datagram straight to the
/// hardware address that datagram came from (its `linkSource`), without
/// consulting or changing the address mapping table. Only for the reply to
/// THAT request: the requester proved its hardware address with that frame.
public protocol AppleTalkDirectReplying: Sendable {
    func sendDDPReplies(
        destination: AppleTalkAddress, protocolType: UInt8, payloads: [Data], replyingTo hardwareAddress: [UInt8]?
    ) async throws
}

/// An IO that can do the same as ``AppleTalkDirectReplying`` from any of its sockets.
public protocol AppleTalkSocketDirectReplying: Sendable {
    func sendDDP(
        destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payload: Data,
        replyingTo hardwareAddress: [UInt8]
    ) async throws
}

extension AppleTalkDatagramIO {
    /// Send the reply to one received datagram: straight to the hardware address that it came from
    /// (its `linkSource`) if this IO can, and else as any other datagram.
    public func sendReply(
        _ payloads: [Data],
        to destination: AppleTalkAddress,
        from sourceSocket: UInt8,
        protocolType: UInt8,
        replyingTo linkSource: [UInt8]?
    ) async throws {
        if let linkSource, let direct = self as? any AppleTalkDirectReplying {
            try await direct.sendDDPReplies(
                destination: destination, protocolType: protocolType, payloads: payloads, replyingTo: linkSource
            )
        } else if let linkSource, let direct = self as? any AppleTalkSocketDirectReplying {
            for payload in payloads {
                try await direct.sendDDP(
                    destination: destination, sourceSocket: sourceSocket, protocolType: protocolType,
                    payload: payload, replyingTo: linkSource
                )
            }
        } else if payloads.count == 1 {
            try await sendDDP(
                destination: destination, sourceSocket: sourceSocket, protocolType: protocolType, payload: payloads[0]
            )
        } else {
            try await sendDDPBatch(
                destination: destination, sourceSocket: sourceSocket, protocolType: protocolType, payloads: payloads
            )
        }
    }
}

/// Where datagrams to an address go on the link.
public enum AppleTalkLinkTarget: Sendable, Equatable {
    /// This node (intranode delivery: no hardware address).
    case local
    case hardware([UInt8])
    /// Not resolvable now.
    case unresolved
}

/// An IO that can tie protocol addresses to hardware addresses: verify a
/// claimed binding (fails closed) and say where a send to an address goes.
public protocol AppleTalkLinkVerifying: Sendable {
    func verifyBinding(_ address: AppleTalkAddress, expected: [UInt8]) async -> Bool
    /// Whether an entry trusted as an answer already binds them (no request).
    func isTrustedBinding(_ address: AppleTalkAddress, expected: [UInt8]) async -> Bool
    /// A session bound to `address` at `mac` was accepted (false: another
    /// MAC is bound) / ended.
    func pinBinding(_ address: AppleTalkAddress, mac: [UInt8]) async -> Bool
    func unpinBinding(_ address: AppleTalkAddress) async
    func linkTarget(for address: AppleTalkAddress) async -> AppleTalkLinkTarget
}

/// A socket whose names the node's NBP process advertises.
public protocol AppleTalkNameRegistering: Sendable {
    func registerNBPName(object: String, type: String, zone: String) throws
}

public final class AppleTalkNode: @unchecked Sendable {
    public struct Limits: Sendable {
        /// Datagrams a bound socket holds while its reader is busy.
        public var socketQueue = 64
        /// NBP and AEP datagrams held for the node's own services. A burst of
        /// lookups must fit: the device itself holds 512 frames.
        public var servicesQueue = 512
        /// Names the node advertises.
        public var names = 32
        /// Lookups in flight at once (each needs its own NBP id).
        public var lookups = 32
        /// How long a hardware address verified for a protocol address stays
        /// bound after its owner was last heard (floor 30 s). Until then no
        /// other hardware address can open a session with that protocol
        /// address: give stations (emulated ones included) stable MACs.
        public var trustLifetime: Duration = .seconds(300)
        /// Interval between AARP Probes during node address acquisition
        /// (defaults to `0.2 s` per *Inside AppleTalk* Ch. 2 p. 2-15 and
        /// `EtherTalk Phase 2` `atlk:10` `0x7d8..0x816`; unit tests may lower this).
        public var aarpProbeIntervalSeconds: Double = AppleTalkAddressAcquirer.defaultProbeIntervalSeconds
        public init() {}
    }

    public struct Statistics: Sendable, Equatable {
        /// Datagrams handed to a socket or to the node's services.
        public var routed = 0
        /// Addressed to a socket nobody has bound.
        public var unbound = 0
        /// Not for this node (another node, or our own echo).
        public var filtered = 0
        /// Dropped because a queue was full.
        public var overflowed = 0
    }

    /// DDP's dynamically assigned socket numbers.
    public static let dynamicSockets: ClosedRange<UInt8> = 128...254
    public static let echoerSocket: UInt8 = 4
    static let protocolAEP: UInt8 = 4

    public let limits: Limits
    let service: LocalAppleTalkService
    private let lock = FrameDeviceLock()
    private let servicesQueue: DatagramQueue

    private var sockets: [UInt8: AppleTalkSocket] = [:]
    /// Registered NBP entity names on this node, each carrying a per-socket
    /// 8-bit enumerator (`0...255`) per *Inside AppleTalk*, 2nd Ed., Ch. 7 p. 7-9 & Fig. 7-2 (p. 7-15).
    private var names: [NBPRegisteredName] = []
    private var lookups: [UInt8: LookupCollector] = [:]
    private var nextDynamic = dynamicSockets.lowerBound
    private var acquisition: Task<AppleTalkAddress, any Error>?
    private var currentAddress: AppleTalkAddress?
    private var routerInfo: AppleTalkRouterInfo?
    private var routerExpiresAt: ContinuousClock.Instant?
    private var tasks: [Task<Void, Never>] = []
    private var isClosed = false
    private var stats = Statistics()
    private let trafficTracker = AppleTalkTrafficTracker()

    /// - Parameters:
    ///   - device: the node's port. The caller owns it; `close()` leaves it open.
    ///   - mac: the port's hardware address.
    public init(
        device: any RawFrameDevice, mac: [UInt8], limits: Limits = Limits(),
        isDirectNetwork: @escaping @Sendable (UInt16) -> Bool = { _ in false }
    ) {
        self.limits = limits
        // AppleTalkNode runs its own Echoer in `runServices()` (supporting intranode echoes and stats).
        self.service = LocalAppleTalkService(
            device: device, mac: mac, autoRespondToAEP: false, isDirectNetwork: isDirectNetwork
        )
        let service = self.service, lifetime = limits.trustLifetime
        Task { await service.setTrustLifetime(lifetime) }
        self.servicesQueue = DatagramQueue(capacity: limits.servicesQueue)
    }

    /// The node address, once acquired.
    public var address: AppleTalkAddress? { lock.withLock { currentAddress } }

    /// The discovered local AppleTalk router (`A-ROUTER`), if any (nil if aged out).
    public var router: AppleTalkRouterInfo? {
        lock.withLock {
            if let expiresAt = routerExpiresAt, ContinuousClock.now >= expiresAt {
                routerInfo = nil
                routerExpiresAt = nil
            }
            return routerInfo
        }
    }

    /// Configure the local AppleTalk router (`A-ROUTER`) for NBP `BrRq` and off-network DDP routing.
    /// Pass `expiresAfter` for dynamically learned routers (e.g., 50s RTMP aging) or `nil` to pin.
    public func setRouter(_ router: AppleTalkRouterInfo?, expiresAfter: Duration? = nil) async {
        lock.withLock {
            routerInfo = router
            routerExpiresAt = (router != nil) ? expiresAfter.map { ContinuousClock.now + $0 } : nil
        }
        await service.setRouter(router, expiresAfter: expiresAfter)
    }

    /// Probe the local network for an AppleTalk router (ZIP `GetNetInfo` / RTMP) and zone list,
    /// updating this node's `router` state if found.
    public func discoverRouterAndZones(
        preferredZone: String = "",
        probeTimeout: Duration = .milliseconds(450),
        queryTimeout: Duration = .milliseconds(1200)
    ) async throws -> AppleTalkZoneDiscoveryResult {
        let socket = try await openSocket()
        defer { socket.closeNow() }
        guard let probed = await AppleTalkZoneDiscovery.probeRouter(
            io: socket,
            replySocket: socket.number,
            preferredZone: preferredZone,
            timeout: probeTimeout
        ) else {
            return .noRouter
        }
        await setRouter(probed)
        let result = await AppleTalkZoneDiscovery.fetchZones(
            from: probed,
            io: socket,
            replySocket: socket.number,
            timeout: queryTimeout
        )
        if let finalRouter = result.router {
            await setRouter(finalRouter)
        }
        return result
    }

    public var statistics: Statistics {
        lock.withLock {
            var stats = stats
            stats.overflowed += servicesQueue.dropped + sockets.values.reduce(0) { $0 + $1.queue.dropped }
            return stats
        }
    }

    /// Snapshot of interface-total and per-peer `(network, node)` DDP RX/TX packet counters
    /// recorded on this node's wire send/receive paths (*Inside AppleTalk, 2nd Ed.*, Ch. 4).
    public var trafficSnapshot: AppleTalkTrafficSnapshot {
        trafficTracker.snapshot()
    }

    /// Installs or clears an optional lightweight callback fired whenever this node
    /// sends or receives a wire DDP datagram or observes a third-party peer flow
    /// (used by the Network Map to wake animation frames).
    public func setTrafficObserver(_ observer: (@Sendable () -> Void)?) {
        trafficTracker.setPacketObserver(observer)
    }

    /// Records an observed third-party unicast DDP flow `(source -> destination)` on this
    /// node's shared EtherTalk bus without touching this node's own Hub RX/TX counters
    /// (*Inside AppleTalk, 2nd Ed.*, Ch. 4 pp. 4-6–4-8).
    public func recordObservedPeerFlow(
        sourceNetwork: UInt16,
        sourceNode: UInt8,
        destinationNetwork: UInt16,
        destinationNode: UInt8,
        count: UInt64 = 1
    ) {
        trafficTracker.recordPeerFlow(
            sourceNetwork: sourceNetwork,
            sourceNode: sourceNode,
            destinationNetwork: destinationNetwork,
            destinationNode: destinationNode,
            count: count
        )
    }

    /// Inspects a raw Ethernet frame and extracts an ``AppleTalkFlowKey`` iff the frame is
    /// a third-party unicast EtherTalk DDP datagram (`0x809B`) whose L2 destination MAC is
    /// unicast and distinct from `localMAC`, and whose DDP source and destination are valid
    /// distinct unicast stations neither matching `localAddress`
    /// (*Inside AppleTalk, 2nd Ed.*, Ch. 3 pp. 3-4–3-5, Ch. 4 pp. 4-6–4-8).
    ///
    /// Returns `nil` for broadcasts, multicasts (`(dst[0] & 0x01) != 0`), AARP (`0x80F3`),
    /// non-AppleTalk frames, frames addressed to or originating from `localMAC`/`localAddress`,
    /// and malformed DDP headers — never interfering with AfterTalk's own DDP reception.
    public static func extractThirdPartyDDPFlow(
        fromEthernetFrame frame: Data,
        localMAC: [UInt8],
        localAddress: AppleTalkAddress?
    ) -> AppleTalkFlowKey? {
        guard frame.count >= 14 else { return nil }
        let base = frame.startIndex
        // Reject L2 broadcast and multicast frames (I/G bit 0 == 1 includes EtherTalk 09:00:07:xx:xx:xx).
        guard (frame[base] & 0x01) == 0 else { return nil }
        // Reject frames addressed to or sourced from our own Ethernet MAC.
        if localMAC.count == 6 {
            let dstMatchesLocal = (0..<6).allSatisfy { frame[base + $0] == localMAC[$0] }
            let srcMatchesLocal = (0..<6).allSatisfy { frame[base + 6 + $0] == localMAC[$0] }
            if dstMatchesLocal || srcMatchesLocal { return nil }
        }

        guard let parsed = EtherTalkFramer.parseDetailed(frame), parsed.isAppleTalk else {
            return nil
        }

        let srcNet: UInt16
        let srcNode: UInt8
        let dstNet: UInt16
        let dstNode: UInt8

        switch parsed.framing {
        case .phase2SNAP:
            // EtherTalk Phase 2 carries 13-byte Long DDP headers exclusively (Inside AppleTalk Ch. 3 p. 3-5).
            guard let ddp = DDPHelper.parse(parsed.payload, lapType: 2) else { return nil }
            srcNet = ddp.source.network
            srcNode = ddp.source.node
            dstNet = ddp.destination.network
            dstNode = ddp.destination.node

        case .phase1EthernetII:
            // EtherTalk Phase 1 prefixes DDP with a 3-byte LLAP header [dstNode, srcNode, lapType].
            guard let llap = EtherTalkFramer.parsePhase1LLAPPayload(parsed.payload),
                  let ddp = DDPHelper.parse(llap.ddpData, lapType: llap.lapType) else {
                return nil
            }
            if llap.lapType == 0x01 {
                let net = localAddress?.network ?? 0
                srcNet = net
                srcNode = llap.sourceNode
                dstNet = net
                dstNode = llap.destinationNode
            } else {
                srcNet = ddp.source.network
                srcNode = ddp.source.node
                dstNet = ddp.destination.network
                dstNode = ddp.destination.node
            }
        }

        // Unicast station IDs only (Inside AppleTalk Ch. 4 p. 4-8: 0x00 unknown, 0xFF broadcast).
        guard DDPWireDoctor.isValidSource(network: srcNet, node: srcNode),
              dstNode != 0 && dstNode != 0xFF else {
            return nil
        }

        // Exclude any frame where our own acquired AppleTalk address is either endpoint.
        if let local = localAddress, local.node != 0 {
            let srcIsLocal = (srcNode == local.node)
                && (local.network == 0 || srcNet == 0 || srcNet == local.network)
            let dstIsLocal = (dstNode == local.node)
                && (local.network == 0 || dstNet == 0 || dstNet == local.network)
            if srcIsLocal || dstIsLocal { return nil }
        }

        let src = AppleTalkPeerKey(network: srcNet, node: srcNode)
        let dst = AppleTalkPeerKey(network: dstNet, node: dstNode)
        guard src != dst else { return nil }
        return AppleTalkFlowKey(source: src, destination: dst)
    }

    /// Socket numbers bound now.
    public var boundSockets: [UInt8] { lock.withLock { sockets.keys.sorted() } }

    /// Acquire the node address (AARP probes, once; concurrent callers share
    /// the attempt) and start routing. A failed attempt may be retried.
    ///
    /// - Parameter networkRange: Optional AppleTalk Phase 2 cable range (`1...65279`)
    ///   to probe when a local seed router is already active on the cable (*Inside AppleTalk,
    ///   2nd Ed.*, Ch. 3 pp. 3-9–3-11). Defaults to `nil`, which probes the link-local startup
    ///   range `0xFF00...0xFFFE` (Ch. 2 p. 2-12).
    @discardableResult
    public func start(networkRange: ClosedRange<UInt16>? = nil) async throws -> AppleTalkAddress {
        let attempt: Task<AppleTalkAddress, any Error> = try lock.withLock {
            if isClosed { throw AppleTalkNodeError.closed }
            if let acquisition { return acquisition }
            let attempt = Task { try await self.acquire(networkRange: networkRange) }
            acquisition = attempt
            return attempt
        }
        do {
            return try await attempt.value
        } catch {
            lock.withLock { if currentAddress == nil { acquisition = nil } }
            throw error
        }
    }

    /// Acquires a conflict-free Phase 2 `(network, node)` address via AARP Probes in either
    /// the caller-supplied cable range (when a seed router is present) or the link-local
    /// startup range `0xFF00...0xFFFE` (*Inside AppleTalk, 2nd Ed.*, Ch. 2 pp. 2-12–2-16).
    private func acquire(networkRange: ClosedRange<UInt16>? = nil) async throws -> AppleTalkAddress {
        let acquired = try await AppleTalkAddressAcquirer.acquire(
            interface: "node",
            io: service,
            probeIntervalSeconds: limits.aarpProbeIntervalSeconds,
            networkRange: networkRange ?? AppleTalkAddressAcquirer.startupNetworkRange
        )
        try await service.setLocalAddress(network: acquired.network, node: acquired.node)
        try lock.withLock {
            if isClosed { throw AppleTalkNodeError.closed }
            currentAddress = acquired
            tasks = [Task { await self.pump() }, Task { await self.runServices() }]
        }
        logger.debug("node \(acquired.network).\(acquired.node) up")
        return acquired
    }

    /// Bind `number`, or the next free dynamic socket when nil.
    public func openSocket(_ number: UInt8? = nil, capacity: Int? = nil) async throws -> AppleTalkSocket {
        let address = try await start()
        return try lock.withLock {
            if isClosed { throw AppleTalkNodeError.closed }
            let chosen: UInt8
            if let number {
                guard number != 0, number != 255, number != RTMPConstants.socket,
                      number != NBPConstants.nisSocket, number != Self.echoerSocket else {
                    throw AppleTalkNodeError.invalidSocket(number)
                }
                guard sockets[number] == nil else { throw AppleTalkNodeError.socketInUse(number) }
                chosen = number
            } else {
                guard let free = nextFreeDynamicSocket() else { throw AppleTalkNodeError.noFreeSocket }
                chosen = free
            }
            let socket = AppleTalkSocket(
                node: self,
                address: AppleTalkAddress(network: address.network, node: address.node, socket: chosen),
                capacity: capacity ?? limits.socketQueue
            )
            sockets[chosen] = socket
            return socket
        }
    }

    /// Round-robin over the dynamic range, so a released number is not handed
    /// out again at once (late datagrams for an old session go nowhere).
    private func nextFreeDynamicSocket() -> UInt8? {
        let range = Self.dynamicSockets
        let count = Int(range.upperBound - range.lowerBound) + 1
        for step in 0..<count {
            let offset = (Int(nextDynamic - range.lowerBound) + step) % count
            let candidate = range.lowerBound + UInt8(offset)
            if sockets[candidate] == nil {
                let following = (offset + 1) % count
                nextDynamic = range.lowerBound + UInt8(following)
                return candidate
            }
        }
        return nil
    }

    func release(_ socket: AppleTalkSocket) {
        lock.withLock {
            if sockets[socket.address.socket] === socket {
                sockets[socket.address.socket] = nil
            }
            names.removeAll { $0.socket == socket.address.socket }
        }
        socket.queue.close()
    }

    func register(object: String, type: String, zone: String, socket: AppleTalkSocket) throws {
        for field in [object, type, zone] where field.utf8.isEmpty || field.utf8.count > 32 {
            throw AppleTalkNodeError.invalidName
        }
        try lock.withLock {
            guard sockets[socket.address.socket] === socket else { throw AppleTalkNodeError.closed }
            // Registering the same name on the same socket again is a no-op.
            if names.contains(where: { $0.object == object && $0.type == type && $0.zone == zone && $0.socket == socket.address.socket }) {
                return
            }
            guard names.count < limits.names else { throw AppleTalkNodeError.limitReached }
            let usedEnumerators = Set(names.filter { $0.socket == socket.address.socket }.map(\.enumerator))
            // Per Inside AppleTalk Ch. 7 p. 7-9 & Fig. 7-2 (p. 7-15), each alias registered
            // on the same socket carries a distinct 8-bit enumerator (0...255).
            guard let nextEnum = (UInt8(0)...UInt8.max).first(where: { !usedEnumerators.contains($0) }) else {
                throw AppleTalkNodeError.limitReached
            }
            names.append(NBPRegisteredName(
                object: object, type: type, zone: zone, socket: socket.address.socket, enumerator: nextEnum
            ))
        }
    }

    /// Close every socket, stop routing and fail pending lookups. The device
    /// stays open (its owner closes it).
    public func close() {
        let (open, running, attempt): ([AppleTalkSocket], [Task<Void, Never>], Task<AppleTalkAddress, any Error>?) = lock.withLock {
            isClosed = true
            defer {
                sockets.removeAll()
                names.removeAll()
                tasks.removeAll()
                acquisition = nil
            }
            return (Array(sockets.values), tasks, acquisition)
        }
        attempt?.cancel()
        running.forEach { $0.cancel() }
        open.forEach { $0.queue.close() }
        servicesQueue.close()
    }

    /// The mapping for `address` is suspect (a delivery failed, a session
    /// timed out): verify it before the next send.
    public func invalidateMapping(for address: AppleTalkAddress) async {
        await service.invalidateMapping(for: address)
    }

    // MARK: - Sending

    /// Send from `socket`. A datagram for this node goes straight to the
    /// destination socket (DDP intranode delivery); everything else, and
    /// every broadcast, goes on the wire.
    ///
    /// `replyingTo` is the hardware address the datagram being answered
    /// came from: this one reply goes there directly (the requester proved
    /// it with that frame), without consulting or changing the table.
    func send(
        from socket: UInt8, to destination: AppleTalkAddress, protocolType: UInt8, payload: Data,
        replyingTo hardwareAddress: [UInt8]? = nil
    ) async throws {
        let local: AppleTalkAddress = try lock.withLock {
            guard !isClosed, let currentAddress else { throw AppleTalkNodeError.closed }
            return currentAddress
        }
        if destination.node == local.node, destination.network == local.network || destination.network == 0 {
            route(AppleTalkDatagram(
                sourceNet: local.network, sourceNode: local.node, sourceSocket: socket,
                destinationNet: local.network, destinationNode: local.node, destinationSocket: destination.socket,
                protocolType: protocolType, payload: payload
            ), fromWire: false)
            return
        }
        if let hardwareAddress {
            try await service.sendDDP(
                destination: destination, sourceSocket: socket, protocolType: protocolType, payload: payload,
                replyingTo: hardwareAddress
            )
        } else {
            try await service.sendDDP(destination: destination, sourceSocket: socket, protocolType: protocolType, payload: payload)
        }
        // Record outgoing wire DDP frame for interface totals and unicast peer accounting
        // (Inside AppleTalk Ch. 4 p. 4-8: node 0xFF broadcast updates interface TX only).
        trafficTracker.recordTx(destinationNetwork: destination.network, destinationNode: destination.node)
    }

    // MARK: - Routing

    private func pump() async {
        while !Task.isCancelled {
            do {
                guard let datagram = try await service.readDDP() else { continue }
                route(datagram, fromWire: true)
            } catch {
                if !Task.isCancelled { logger.debug("node stopped reading: \(error)") }
                return
            }
        }
    }

    /// Hand one datagram to the socket it is addressed to. `fromWire` is
    /// decided by the caller, never inferred from addresses: the pump passes
    /// true for everything it reads, and only `send` (intranode delivery)
    /// passes false.
    func route(_ datagram: AppleTalkDatagram, fromWire: Bool) {
        let target: DatagramQueue? = lock.withLock {
            guard let local = currentAddress, !isClosed else { return nil }
            if let expiresAt = routerExpiresAt, ContinuousClock.now >= expiresAt {
                routerInfo = nil
                routerExpiresAt = nil
            }
            if fromWire && !AppleTalkNodeRouting.accepts(datagram, at: local, networkRange: routerInfo?.networkRange) {
                stats.filtered += 1
                return nil
            }
            switch AppleTalkNodeRouting.destination(of: datagram) {
            case .services:
                stats.routed += 1
                return servicesQueue
            case .socket(let number):
                guard let socket = sockets[number] else {
                    stats.unbound += 1
                    return nil
                }
                stats.routed += 1
                return socket.queue
            case .drop:
                stats.filtered += 1
                return nil
            }
        }
        if let target {
            if fromWire {
                // Record accepted wire DDP frame outside `lock` to avoid lock nesting.
                trafficTracker.recordRx(sourceNetwork: datagram.sourceNet, sourceNode: datagram.sourceNode)
            }
            target.push(datagram)
        }
    }

    // MARK: - RTMP, NBP, and AEP

    private func runServices() async {
        var pace = BurstPacer()
        while !Task.isCancelled {
            guard let datagram = try? await servicesQueue.pop() else { return }
            await pace.step()
            if datagram.protocolType == RTMPConstants.dataProtocolType && datagram.destinationSocket == RTMPConstants.socket {
                await handleRTMPData(datagram)
            } else if datagram.protocolType == DDPConstants.protocolNBP {
                await handleNBP(datagram)
            } else {
                await handleEcho(datagram)
            }
        }
    }

    /// End-node RTMP Stub (Inside AppleTalk Ch. 5 pp. 5-19–5-20):
    /// Learns or refreshes `A-ROUTER` from RTMP Data broadcasts and resets the 50s aging timer.
    /// Rejects RTMP Data whose cable range disagrees with an already-established `THIS-NET-RANGE`.
    private func handleRTMPData(_ datagram: AppleTalkDatagram) async {
        guard let rtmp = RTMPParser.parseData(datagram.payload) else { return }
        let aging = Duration.seconds(Int64(RTMPConstants.agingTimeout))
        let updated: AppleTalkRouterInfo? = lock.withLock {
            if let expiresAt = routerExpiresAt, ContinuousClock.now >= expiresAt {
                routerInfo = nil
                routerExpiresAt = nil
            }
            if let existing = routerInfo {
                guard rtmp.networkRange == existing.networkRange else { return nil }
                let refreshed = AppleTalkRouterInfo(
                    address: rtmp.routerAddress,
                    networkRange: existing.networkRange,
                    isExtended: existing.isExtended,
                    defaultZone: existing.defaultZone,
                    multicastAddress: existing.multicastAddress,
                    onlyOneZone: existing.onlyOneZone,
                    useBroadcast: existing.useBroadcast
                )
                routerInfo = refreshed
                if routerExpiresAt != nil {
                    routerExpiresAt = ContinuousClock.now + aging
                }
                return refreshed
            } else {
                let learned = AppleTalkRouterInfo(
                    address: rtmp.routerAddress,
                    networkRange: rtmp.networkRange,
                    isExtended: rtmp.isExtended
                )
                routerInfo = learned
                routerExpiresAt = ContinuousClock.now + aging
                return learned
            }
        }
        if let updated {
            let expires: Duration? = lock.withLock { routerExpiresAt != nil ? aging : nil }
            await service.setRouter(updated, expiresAfter: expires)
        }
    }

    private func handleNBP(_ datagram: AppleTalkDatagram) async {
        let payload = Data(datagram.payload)
        guard payload.count >= 2 else { return }
        switch payload[0] >> 4 {
        case NBPConstants.lookup, NBPConstants.fwdReq:
            guard let (address, localZone, names) = namesTable(),
                  let reply = NBPResponder.reply(
                      to: datagram, at: address, localZone: localZone,
                      isNonExtendedLink: service.isNonExtendedLocalTalk, names: names
                  ) else { return }
            for packet in reply.packets {
                do {
                    try await send(
                        from: NBPConstants.nisSocket, to: reply.destination,
                        protocolType: DDPConstants.protocolNBP, payload: packet,
                        replyingTo: reply.linkDestination
                    )
                } catch {
                    logger.debug("NBP reply failed: \(error)")
                }
            }
        case NBPConstants.lookupReply:
            let id = payload[1]
            let tuples = NBPParser.parseLookupReply(payload)
            lock.withLock { lookups[id]?.add(tuples) }
        default:
            return
        }
    }

    private func handleEcho(_ datagram: AppleTalkDatagram) async {
        guard let reply = AEPResponder.makeReply(
            for: datagram,
            localAddress: address,
            networkRange: router?.networkRange,
            allowIntranodeSelf: true
        ) else {
            return
        }
        try? await send(
            from: reply.sourceSocket,
            to: reply.destination,
            protocolType: reply.protocolType,
            payload: reply.payload,
            replyingTo: reply.replyHardwareAddress
        )
    }

    /// This node's address, the name of its zone if a router told it, and its names table. `nil`
    /// before the node has an address.
    private func namesTable() -> (address: AppleTalkAddress, localZone: String?, names: [NBPRegisteredName])? {
        lock.withLock {
            guard let local = currentAddress else { return nil }
            if let expiresAt = routerExpiresAt, ContinuousClock.now >= expiresAt {
                routerInfo = nil
                routerExpiresAt = nil
            }
            return (local, routerInfo?.defaultZone, names)
        }
    }

    /// Names registered on this node that match a lookup made by the node itself.
    func localMatches(object: String, type: String, zone: String) -> [NBPTuple] {
        guard let (address, localZone, names) = namesTable() else { return [] }
        return names
            .filter {
                $0.matches(object: object, type: type) && $0.isInZone(zone, localZone: localZone, scope: .link)
            }
            .map { $0.tuple(network: address.network, node: address.node) }
    }

    /// NBP lookup: this node's own names first (an NBP process checks its
    /// names table before asking the network), then a broadcast LkUp from
    /// the NIS every `interval` until `timeout`. Replies count only when
    /// they carry this lookup's NBP id; at most `limit` distinct entities are
    /// kept. Results are sorted by object name.
    public func lookup(
        object: String = "=", type: String, zone: String = "*",
        timeout: Duration, interval: Duration = .seconds(1), limit: Int = 64
    ) async throws -> [NBPTuple] {
        for field in [object, type, zone] where field.utf8.isEmpty || field.utf8.count > 32 {
            throw AppleTalkNodeError.invalidName
        }
        let local = try await start()
        let collector = LookupCollector(limit: limit)
        let id: UInt8 = try lock.withLock {
            guard !isClosed else { throw AppleTalkNodeError.closed }
            guard lookups.count < limits.lookups else { throw AppleTalkNodeError.limitReached }
            let start = UInt8.random(in: 1...255)
            for step in 0..<255 {
                let candidate = UInt8((Int(start) - 1 + step) % 255 + 1)
                if lookups[candidate] == nil {
                    lookups[candidate] = collector
                    return candidate
                }
            }
            throw AppleTalkNodeError.limitReached
        }
        defer { lock.withLock { _ = lookups.removeValue(forKey: id) } }

        let own = localMatches(object: object, type: type, zone: zone)
        lock.withLock { collector.add(own) }
        let activeRouter = lock.withLock { routerInfo }
        let replyAddr = AppleTalkAddress(network: local.network, node: local.node, socket: NBPConstants.nisSocket)
        let packet: Data
        let destination: AppleTalkAddress
        if let activeRouter {
            let effectiveZone = activeRouter.effectiveNBPZone(for: zone)
            packet = NBPBuilder.broadcastRequestPacket(
                object: object, type: type, zone: effectiveZone, id: id, address: replyAddr
            )
            destination = AppleTalkAddress(
                network: activeRouter.address.network,
                node: activeRouter.address.node,
                socket: NBPConstants.nisSocket
            )
        } else {
            packet = NBPBuilder.lookupPacket(
                object: object, type: type, zone: zone, id: id, address: replyAddr
            )
            destination = AppleTalkAddress(network: 0, node: 0xFF, socket: NBPConstants.nisSocket)
        }
        let end = ContinuousClock.now + timeout
        while ContinuousClock.now < end, address != nil, lock.withLock({ !isClosed }) {
            try await service.sendDDP(
                destination: destination,
                sourceSocket: NBPConstants.nisSocket, protocolType: DDPConstants.protocolNBP, payload: packet
            )
            // NBP LkUp / BrRq goes straight through `service.sendDDP`; record wire TX here too.
            trafficTracker.recordTx(destinationNetwork: destination.network, destinationNode: destination.node)
            try await Task.sleep(until: min(end, ContinuousClock.now + interval), clock: .continuous)
        }
        return lock.withLock { collector.results }
    }
}

/// The routing decisions, as pure functions.
public enum AppleTalkNodeRouting {
    public enum Destination: Equatable, Sendable {
        /// The node's NBP or AEP process.
        case services
        case socket(UInt8)
        case drop
    }

    /// Whether a datagram from the wire is for `local`: addressed to its node
    /// or to the broadcast node, on its network or network 0 ("this
    /// network"), and not claiming to come from `local`'s node.
    ///
    /// The source check ignores the network number. Network 0 means "the
    /// local network" (Inside AppleTalk ch. 4), and this node never learns a
    /// network range (no router, no RTMP/ZIP), so every network number on
    /// the cable is ours. Datagrams from our own node arrive only through
    /// intranode delivery, never from the wire: one that claims to is our
    /// echo or an impersonation, and is dropped.
    ///
    /// Source node 0 (unknown) and 255 (broadcast) are never a sender on
    /// EtherTalk: dropped too, so a forged datagram cannot use "unknown" to
    /// pass the session checks above that treat 0 as a wildcard.
    public static func accepts(
        _ datagram: AppleTalkDatagram,
        at local: AppleTalkAddress,
        networkRange: AppleTalkNetworkRange? = nil
    ) -> Bool {
        if datagram.sourceNode == 0 || datagram.sourceNode == 0xFF { return false }
        if datagram.sourceNode == local.node {
            // An extended-network Phase 2 AppleTalk address is the full 24-bit (network, node) pair
            // (Inside AppleTalk Ch. 2 p. 2-12, Ch. 4 p. 4-15; OTLib$ddp CD20:20 FUN_10007d44).
            // Two stations on a routerless Phase 2 cable legitimately pick distinct startup networks
            // across 0xFF00...0xFFFE and may share a node ID; drop only frames claiming our own
            // network or wildcard network 0.
            if local.network == 0 || datagram.sourceNet == local.network || datagram.sourceNet == 0 {
                return false
            }
        }
        guard datagram.destinationNode == local.node || datagram.destinationNode == 0xFF else { return false }
        if datagram.destinationNet == local.network || datagram.destinationNet == 0 {
            return true
        }
        if datagram.destinationNode == 0xFF, let networkRange, networkRange.contains(datagram.destinationNet) {
            return true
        }
        return false
    }

    public static func destination(of datagram: AppleTalkDatagram) -> Destination {
        switch datagram.destinationSocket {
        case 0, 255:
            return .drop
        case RTMPConstants.socket:
            // End-node RTMP Stub processes RTMP Data (type 1) and ignores RTMP Request (type 5).
            return datagram.protocolType == RTMPConstants.dataProtocolType ? .services : .drop
        case NBPConstants.nisSocket:
            return datagram.protocolType == DDPConstants.protocolNBP ? .services : .drop
        case AppleTalkNode.echoerSocket:
            return datagram.protocolType == AppleTalkNode.protocolAEP ? .services : .drop
        case let socket:
            return .socket(socket)
        }
    }
}

/// NBP name matching for lookups: `=` matches any object or type, `≈` partial
/// wildcard, `*` any zone (this one), anything else Table D-2 case-insensitively.
public enum NBPNameMatcher {
    public static func matches(_ pattern: String, _ value: String) -> Bool {
        if pattern == "=" || pattern == "*" { return true }
        return AppleTalkNameCodec.matchesNBPField(pattern: pattern, value: value)
    }

    /// The longest prefix of whole characters that fits an NBP name field
    /// (32 bytes as UTF-8).
    public static func fitted(_ value: String, maxBytes: Int = NBPConstants.maxNameLength) -> String {
        var result = ""
        var bytes = 0
        for character in value {
            let size = character.utf8.count
            guard bytes + size <= maxBytes else { break }
            result.append(character)
            bytes += size
        }
        return result
    }
}

/// Distinct entities a lookup has found, capped. Mutated under the node lock.
final class LookupCollector {
    let limit: Int
    private var found: [String: NBPTuple] = [:]

    init(limit: Int) { self.limit = max(0, limit) }

    func add(_ tuples: [NBPTuple]) {
        for tuple in tuples {
            let key = "\(tuple.object):\(tuple.type)@\(tuple.zone)"
            if found[key] != nil || found.count < limit { found[key] = tuple }
        }
    }

    var results: [NBPTuple] { found.values.sorted { $0.object < $1.object } }
}

/// One bound DDP socket on a node: reads return only datagrams addressed to
/// it; sends leave from it. `close()` releases the number; later reads and
/// sends throw `AppleTalkIOError.deviceClosed`.
public final class AppleTalkSocket: AppleTalkBoundSocketIO, AppleTalkNameRegistering, AppleTalkDeliveryFeedback,
    AppleTalkDirectReplying, AppleTalkLinkVerifying, @unchecked Sendable {
    public let address: AppleTalkAddress
    let queue: DatagramQueue
    private weak var node: AppleTalkNode?
    private let paceLock = FrameDeviceLock()
    private var pacer = BurstPacer()

    init(node: AppleTalkNode, address: AppleTalkAddress, capacity: Int) {
        self.node = node
        self.address = address
        self.queue = DatagramQueue(capacity: capacity)
    }

    public var boundAddress: AppleTalkAddress { address }
    public var number: UInt8 { address.socket }
    public var isClosed: Bool { queue.isClosed }
    /// Datagrams dropped because this socket's queue was full.
    public var droppedDatagrams: Int { queue.dropped }

    public func open(interface: String, promiscuous: Bool) async throws {}

    /// Release the socket. Safe to call more than once.
    public func close() async {
        closeNow()
    }

    public func closeNow() {
        if let node { node.release(self) } else { queue.close() }
    }

    public func setLocalAddress(network: UInt16, node: UInt8) async throws {}

    /// Send from this socket (the `sourceSocket` argument is ignored: a
    /// socket sends as itself).
    public func sendDDP(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payload: Data) async throws {
        guard !queue.isClosed, let node else { throw AppleTalkIOError.deviceClosed }
        try await node.send(from: address.socket, to: destination, protocolType: protocolType, payload: payload)
    }

    public func sendDDPBatch(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payloads: [Data]) async throws {
        for payload in payloads {
            try await sendDDP(destination: destination, sourceSocket: sourceSocket, protocolType: protocolType, payload: payload)
        }
    }

    /// Replies to one received datagram: each goes to `hardwareAddress`
    /// directly when it is known (nil: through the table, like `sendDDP`).
    public func sendDDPReplies(
        destination: AppleTalkAddress, protocolType: UInt8, payloads: [Data], replyingTo hardwareAddress: [UInt8]?
    ) async throws {
        for payload in payloads {
            guard !queue.isClosed, let node else { throw AppleTalkIOError.deviceClosed }
            try await node.send(
                from: address.socket, to: destination, protocolType: protocolType, payload: payload,
                replyingTo: hardwareAddress
            )
        }
    }

    /// The next datagram for this socket; parks until one arrives. Throws
    /// `AppleTalkIOError.deviceClosed` once the socket is closed.
    public func readDDP() async throws -> AppleTalkDatagram? {
        let datagram = try await queue.pop()
        let yieldNow = paceLock.withLock { pacer.count() }
        if yieldNow { await Task.yield() }
        return datagram
    }

    public func deliveryFailed(to address: AppleTalkAddress) async {
        await node?.invalidateMapping(for: address)
    }

    /// Session traffic from `mac`, the hardware address `address` is bound
    /// to, was accepted: the binding's trust is renewed.
    public func ownerHeard(_ address: AppleTalkAddress, mac: [UInt8]) async {
        await node?.service.trustedOwnerHeard(address, mac: mac)
    }

    public func verifyBinding(_ address: AppleTalkAddress, expected: [UInt8]) async -> Bool {
        guard let node else { return false }
        return await node.service.verifyBinding(address, expected: expected)
    }

    public func pinBinding(_ address: AppleTalkAddress, mac: [UInt8]) async -> Bool {
        guard let node else { return false }
        return await node.service.pinBinding(address, mac: mac)
    }

    public func unpinBinding(_ address: AppleTalkAddress) async {
        await node?.service.unpinBinding(address)
    }

    public func isTrustedBinding(_ address: AppleTalkAddress, expected: [UInt8]) async -> Bool {
        guard let node else { return false }
        return await node.service.isTrustedBinding(address, expected: expected)
    }

    public func linkTarget(for address: AppleTalkAddress) async -> AppleTalkLinkTarget {
        guard let node else { return .unresolved }
        return await node.service.linkTarget(for: address)
    }

    public func registerNBPName(object: String, type: String, zone: String) throws {
        guard let node else { throw AppleTalkIOError.deviceClosed }
        try node.register(object: object, type: type, zone: zone, socket: self)
    }
}

/// Yields after every 32 steps. On wasm32, which has no tail calls, every
/// await that completes without suspending nests the caller one level
/// deeper, so a loop draining a full queue would overflow the stack.
struct BurstPacer {
    private var steps = 0

    mutating func count() -> Bool {
        steps += 1
        guard steps >= 32 else { return false }
        steps = 0
        return true
    }

    mutating func step() async {
        if count() { await Task.yield() }
    }
}

/// How a pop ended when it tried to park. File scope, not local to the
/// closure: Swift 6.2.1 on macOS crashes generating IR for a closure-local
/// enum here (see `FrameWaitOutcome`).
private enum DatagramWaitOutcome {
    case parked, ready(AppleTalkDatagram), closed, cancelled
}

/// A bounded FIFO of datagrams; readers are served in turn. Full: the oldest is dropped.
final class DatagramQueue: @unchecked Sendable {
    private let lock = FrameDeviceLock()
    private let capacity: Int
    private var items: [AppleTalkDatagram] = []
    private var head = 0
    private var waiters: [(id: UInt64, continuation: CheckedContinuation<AppleTalkDatagram, any Error>)] = []
    private var nextWaiter: UInt64 = 0
    private var cancelledBeforePark: Set<UInt64> = []
    private var closed = false
    private var droppedCount = 0

    init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    var dropped: Int { lock.withLock { droppedCount } }
    var isClosed: Bool { lock.withLock { closed } }
    var count: Int { lock.withLock { items.count - head } }

    func push(_ datagram: AppleTalkDatagram) {
        let reader: CheckedContinuation<AppleTalkDatagram, any Error>? = lock.withLock {
            guard !closed else { return nil }
            if !waiters.isEmpty {
                return waiters.removeFirst().continuation
            }
            if items.count - head >= capacity {
                head += 1
                droppedCount += 1
            }
            items.append(datagram)
            if head > 64, head * 2 > items.count {
                items.removeFirst(head)
                head = 0
            }
            return nil
        }
        reader?.resume(returning: datagram)
    }

    private func takeLocked() -> AppleTalkDatagram? {
        guard head < items.count else { return nil }
        let datagram = items[head]
        head += 1
        if head == items.count {
            items.removeAll(keepingCapacity: true)
            head = 0
        }
        return datagram
    }

    func pop() async throws -> AppleTalkDatagram {
        let id: UInt64 = try lock.withLock {
            if closed { throw AppleTalkIOError.deviceClosed }
            nextWaiter += 1
            return nextWaiter
        }
        defer { lock.withLock { _ = cancelledBeforePark.remove(id) } }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<AppleTalkDatagram, any Error>) in
                let outcome: DatagramWaitOutcome = lock.withLock {
                    if closed { return .closed }
                    if let datagram = takeLocked() { return .ready(datagram) }
                    if cancelledBeforePark.contains(id) { return .cancelled }
                    waiters.append((id, continuation))
                    return .parked
                }
                switch outcome {
                case .parked: break
                case .ready(let datagram): continuation.resume(returning: datagram)
                case .closed: continuation.resume(throwing: AppleTalkIOError.deviceClosed)
                case .cancelled: continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            let parked: CheckedContinuation<AppleTalkDatagram, any Error>? = lock.withLock {
                if let index = waiters.firstIndex(where: { $0.id == id }) {
                    return waiters.remove(at: index).continuation
                }
                cancelledBeforePark.insert(id)
                return nil
            }
            parked?.resume(throwing: CancellationError())
        }
    }

    func close() {
        let parked = lock.withLock {
            closed = true
            items.removeAll()
            head = 0
            defer { waiters.removeAll() }
            return waiters.map(\.continuation)
        }
        for continuation in parked {
            continuation.resume(throwing: AppleTalkIOError.deviceClosed)
        }
    }
}
