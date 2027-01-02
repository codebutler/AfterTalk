// AppleTalkSocketHost.swift
// AppleTalkCore
//
// One AppleTalk node for servers on a transport that carries whole datagrams: LToUDP, TashTalk, AURP,
// peer-to-peer, or raw Ethernet through a `LocalAppleTalkService`. It does for them what
// `AppleTalkNode` does on a frame device: it owns the address, is the only reader of the transport,
// hands each datagram to the socket it is for, and answers name lookups and echoes.
//
//   transport ─▶ pump ─▶ route ─┬─▶ socket 2, 4 ─▶ services task (NBP, AEP)
//                               ├─▶ bound socket N ─▶ its queue ─▶ its reader
//                               └─▶ not for us, or unbound: dropped, counted
//
// - Inside AppleTalk, Second Edition (1990), Chapter 4: Datagram Delivery Protocol
// - Inside AppleTalk, Second Edition (1990), Chapter 6: AppleTalk Echo Protocol
// - Inside AppleTalk, Second Edition (1990), Chapter 7: Name Binding Protocol

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
import Logging
import Utilities

private let logger = Logger(label: "com.codebutler.aftertalk.host")

/// Gives out sockets on any `AppleTalkDatagramIO`, so that servers need not know which transport they
/// run on.
///
/// The address is not fixed when the host starts. TashTalk picks its node after the port opens, and a
/// LocalTalk node learns its network number only from a router's RTMP broadcast (*Inside AppleTalk,
/// 2nd Ed.*, Ch. 4 p. 4-7 & Ch. 5), which may be long after the start. The host therefore asks the
/// transport for its address again for every datagram.
///
/// On Ethernet a router can also come up after the host. The host then asks it for the zone, without which
/// lookups for a named zone cannot be answered, and moves to an address in the network range of the cable,
/// which stations behind the router can reach (Ch. 4 p. 4-8 & Ch. 8 p. 8-9). It does the same when the routers were
/// silent for 50 seconds, because those that come then can give the cable another range and zone (Ch. 5 p. 5-19).
///
/// A host can be started again after `stop()`. Sockets do not survive that.
public final class AppleTalkSocketHost: AppleTalkSocketSource, Sendable {
    public struct Options: Sendable {
        /// Open the transport in `start()` and close it in `stop()`. Otherwise it is the caller's, and
        /// is open already.
        public var ownsTransport = true
        /// Use this address instead of acquiring one.
        public var address: AppleTalkAddress?
        /// The socket that asks for a router during the start. No server has it yet.
        public var probeSocket: UInt8 = 0x21
        /// How long to wait for a router's answer during the start.
        public var routerProbeTimeout: Duration = .milliseconds(350)
        /// Datagrams that a socket holds while its reader is busy. The oldest is dropped when full.
        public var socketQueue = 256
        /// Lookups and echoes held for the host itself.
        public var servicesQueue = 512
        /// Names on all sockets together.
        public var names = 256
        /// End the host when its last socket closes, for one that a single server runs on.
        public var stopsWithLastSocket = false

        public init(ownsTransport: Bool = true, address: AppleTalkAddress? = nil) {
            self.ownsTransport = ownsTransport
            self.address = address
        }
    }

    private enum Phase {
        case stopped
        case starting(Task<AppleTalkAddress, any Error>)
        case running
        /// The transport was closed under the host. `stop()` is still to come.
        case ended
        case stopping(Task<Void, Never>)
    }

    /// What `start()` does next.
    private enum StartStep {
        case done(AppleTalkAddress), attempt(Task<AppleTalkAddress, any Error>), afterStop(Task<Void, Never>)
    }

    /// What `stop()` does next.
    private enum StopStep {
        case done, cancel(Task<AppleTalkAddress, any Error>), end(Task<Void, Never>)
    }

    fileprivate let io: any AppleTalkDatagramIO
    private let selfAddressing: (any AppleTalkSelfAddressingIO)?
    private let interface: String
    private let options: Options
    private let sleep: @Sendable (Duration) async throws -> Void

    private struct State {
        var phase = Phase.stopped
        var currentAddress: AppleTalkAddress?
        var learnedZone: String?
        /// The network range that the routers of this cable name, and when one of them was heard last.
        var cableRange: (range: AppleTalkNetworkRange, heardAt: ContinuousClock.Instant)?
        var sockets: [UInt8: AppleTalkHostSocket] = [:]
        var names: NBPNameTable
        var dynamicNumbers = DynamicSocketNumbers()
        var services: DatagramQueue?
        var tasks: [Task<Void, Never>] = []
        var stats = AppleTalkNode.Statistics()
        /// Asks a router that came up later for the zone, and moves into its network range.
        var routerFollower: Task<Void, Never>?
        /// Sockets that only ask the network about itself. Answers to them do not mean that somebody uses this node.
        var probeSockets: Set<UInt8> = []
        /// When a socket last got a datagram sent to this node alone.
        var lastUnicast: ContinuousClock.Instant?
        var hiddenNames = AppleTalkHiddenNames.nothing
        var secretName: NBPName?
        var neighbors = NeighborCables()

        /// The host moves to another address only after its sockets heard nothing for this long, because a move
        /// ends every connection. Clients with an open session send at least every 30 s, and ASP gives up after
        /// two minutes (*Inside AppleTalk, 2nd Ed.*, Ch. 11 p. 11-12).
        var quietTimeBeforeMove: Duration = .seconds(150)
        /// Seconds between two AARP Probes for the new address (Ch. 2 p. 2-15).
        var moveProbeInterval = AppleTalkAddressAcquirer.defaultProbeIntervalSeconds
        /// How long the routers have to be silent before another range and zone count.
        var routerLifetime = AppleTalkNode.routerLifetime

        /// Ends every reader, so that a server notices that nothing will arrive any more.
        mutating func closeSockets() {
            for socket in sockets.values {
                stats.overflowed += socket.queue.dropped
                socket.queue.close()
            }
            sockets.removeAll()
            names.removeAll()
            stats.overflowed += services?.dropped ?? 0
            services?.close()
            services = nil
            currentAddress = nil
            learnedZone = nil
            cableRange = nil
        }

        mutating func freeSocketNumber() -> UInt8? {
            let sockets = sockets
            return dynamicNumbers.take { sockets[$0] == nil }
        }

        /// Takes over `live`, where an unknown part (0) does not replace a known one. Returns the new address, or
        /// `nil` if nothing changed.
        mutating func move(to live: AppleTalkAddress) -> AppleTalkAddress? {
            guard let known = currentAddress else { return nil }
            let network = live.network == 0 ? known.network : live.network
            let node = live.node == 0 ? known.node : live.node
            guard network != known.network || node != known.node else { return nil }
            let address = AppleTalkAddress(network: network, node: node, socket: known.socket)
            currentAddress = address
            for socket in sockets.values { socket.moved(to: address) }
            return address
        }

        /// Whether the node is outside `range` and its sockets have been quiet for long enough.
        func isReadyToMove(into range: AppleTalkNetworkRange) -> Bool {
            guard let currentAddress, !range.contains(currentAddress.network) else { return false }
            return lastUnicast.map { ContinuousClock.now - $0 >= quietTimeBeforeMove } ?? true
        }
    }

    private let state: Locked<State>

    /// See ``State/quietTimeBeforeMove``. Tests shorten it.
    var quietTimeBeforeMove: Duration {
        get { state.withLock { $0.quietTimeBeforeMove } }
        set { state.withLock { $0.quietTimeBeforeMove = newValue } }
    }

    /// See ``State/moveProbeInterval``. Tests shorten it.
    var moveProbeInterval: Double {
        get { state.withLock { $0.moveProbeInterval } }
        set { state.withLock { $0.moveProbeInterval = newValue } }
    }

    /// See ``State/routerLifetime``. Tests shorten it.
    var routerLifetime: Duration {
        get { state.withLock { $0.routerLifetime } }
        set { state.withLock { $0.routerLifetime = newValue } }
    }


    /// - Parameters:
    ///   - io: The transport. Nothing else may read from it while the host runs.
    ///   - interface: What `io.open` is given.
    public convenience init(io: any AppleTalkDatagramIO, interface: String, options: Options = Options()) {
        self.init(io: io, interface: interface, options: options, sleep: { try await Task.sleep(for: $0) })
    }

    /// - Parameter sleep: Times the pauses of the read loop. Tests pass their own.
    init(
        io: any AppleTalkDatagramIO, interface: String, options: Options,
        sleep: @escaping @Sendable (Duration) async throws -> Void
    ) {
        self.io = io
        self.selfAddressing = io as? any AppleTalkSelfAddressingIO
        self.interface = interface
        self.options = options
        self.sleep = sleep
        self.state = Locked(State(names: NBPNameTable(limit: options.names)))
    }

    /// The node's address now, or `nil` while the host is not running.
    public var address: AppleTalkAddress? {
        state.withLock({ $0.currentAddress }).map { AppleTalkAddress(network: $0.network, node: $0.node, socket: 0) }
    }

    public var hasSingleSocket: Bool { io.isSingleSocketBound }

    public func isNextCable(_ network: UInt16) -> Bool { state.withLock { $0.neighbors.contains(network) } }

    /// Socket numbers bound now.
    public var boundSockets: [UInt8] { state.withLock { $0.sockets.keys.sorted() } }

    /// Whether a printer opened `socket`, by ``printerSockets``.
    public func isPrinterSocket(_ socket: UInt8) -> Bool {
        state.withLock { $0.sockets[socket]?.belongsToPrinter == true }
    }

    /// Sockets of this host for printers. ``isPrinterSocket(_:)`` knows them all, also those that a printer
    /// opens for each connection and never registers a name on (PAP, *Inside AppleTalk, 2nd Ed.*, Ch. 10
    /// p. 10-6).
    public var printerSockets: any AppleTalkSocketSource { PrinterSockets(host: self) }

    private struct PrinterSockets: AppleTalkSocketSource {
        let host: AppleTalkSocketHost
        var hasSingleSocket: Bool { host.hasSingleSocket }
        func isNextCable(_ network: UInt16) -> Bool { host.isNextCable(network) }
        func bindSocket(_ number: UInt8?) async throws -> any AppleTalkServerSocket {
            try host.openSocket(number, belongsToPrinter: true)
        }
    }

    public var statistics: AppleTalkNode.Statistics {
        state.withLock { state in
            var result = state.stats
            result.overflowed += (state.services?.dropped ?? 0) + state.sockets.values.reduce(0) { $0 + $1.queue.dropped }
            return result
        }
    }

    /// The names that servers have registered here now.
    var registeredNames: [NBPRegisteredName] { state.withLock { $0.names.all } }

    /// For which names on this node lookups stay unanswered. Its sockets go on working, so whoever
    /// is connected already notices nothing.
    ///
    /// A computer with two connections to one network uses it: its servers would otherwise be listed twice.
    var hidden: AppleTalkHiddenNames {
        get { state.withLock { $0.hiddenNames } }
        set { state.withLock { $0.hiddenNames = newValue } }
    }

    /// A name that this node answers for even while its names are ``hidden``, but only to a lookup that spells out its
    /// type. So it does not show up in a list of everything on the network.
    var mark: NBPName? {
        get { state.withLock { $0.secretName } }
        set { state.withLock { $0.secretName = newValue } }
    }

    // MARK: - Start and stop

    /// Opens the transport, finds this node's address and starts reading. Callers that come meanwhile
    /// share the attempt. Cancelling one of them, or `stop()`, ends it with a `CancellationError`.
    @discardableResult
    public func start() async throws -> AppleTalkAddress {
        while true {
            let step: StartStep = try state.withLock { state in
                switch state.phase {
                case .running:
                    guard let currentAddress = state.currentAddress else { throw AppleTalkNodeError.closed }
                    return .done(currentAddress)
                case .starting(let attempt):
                    return .attempt(attempt)
                case .stopping(let end):
                    return .afterStop(end)
                case .ended:
                    throw AppleTalkNodeError.closed
                case .stopped:
                    let attempt = Task { try await self.bringUp() }
                    state.phase = .starting(attempt)
                    return .attempt(attempt)
                }
            }
            switch step {
            case .done(let address):
                return address
            case .attempt(let attempt):
                return try await withTaskCancellationHandler { try await attempt.value } onCancel: { attempt.cancel() }
            case .afterStop(let end):
                await end.value
            }
        }
    }

    private func bringUp() async throws -> AppleTalkAddress {
        do {
            if options.ownsTransport { try await io.open(interface: interface, promiscuous: true) }
            try Task.checkCancellation()
            let (address, router) = try await acquireAddress()
            if let router, let ethernet = io as? LocalAppleTalkService {
                await ethernet.setRouter(router, expiresAfter: routerLifetime)
            }
            try Task.checkCancellation()
            let queue = DatagramQueue(capacity: options.servicesQueue)
            state.withLock { state in
                state.currentAddress = address
                state.learnedZone = router?.defaultZone
                state.cableRange = router.map { ($0.networkRange, .now) }
                state.lastUnicast = nil
                state.services = queue
                state.stats = AppleTalkNode.Statistics()
                state.tasks = [Task { await self.pump() }, Task { await self.runServices(queue) }]
                state.phase = .running
            }
            logger.debug("host \(address.network).\(address.node) up on \(interface)")
            return address
        } catch {
            if options.ownsTransport { await io.close() }
            state.withLock { $0.phase = .stopped }
            throw error
        }
    }

    private func acquireAddress() async throws -> (AppleTalkAddress, AppleTalkRouterInfo?) {
        if let address = options.address {
            try await io.setLocalAddress(network: address.network, node: address.node)
            return (address, nil)
        }
        // A transport that addresses itself is not asked to take a second address: it would not receive
        // on that one. Without a network number its address is not complete, though, so the discovery
        // below keeps the node and asks a router for the network (Ch. 4 p. 4-7).
        if let own = await selfAddressing?.acquiredLocalAddress(), own.network != 0 {
            return (own, nil)
        }
        let (address, discovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
            interface: interface,
            io: io,
            replySocket: options.probeSocket,
            fetchZoneList: false,
            probeTimeout: options.routerProbeTimeout
        )
        return (address, discovery.router)
    }

    /// Closes every socket, stops reading and closes the transport if the host owns it. Returns when
    /// that is done.
    public func stop() async {
        while true {
            let step: StopStep = state.withLock { state in
                switch state.phase {
                case .stopped:
                    return .done
                case .starting(let attempt):
                    return .cancel(attempt)
                case .stopping(let end):
                    return .end(end)
                case .running, .ended:
                    state.closeSockets()
                    state.tasks.forEach { $0.cancel() }
                    state.tasks.removeAll()
                    let follower = state.routerFollower
                    follower?.cancel()
                    state.routerFollower = nil
                    let end = Task {
                        await follower?.value
                        if self.options.ownsTransport { await self.io.close() }
                        self.state.withLock { $0.phase = .stopped }
                    }
                    state.phase = .stopping(end)
                    return .end(end)
                }
            }
            switch step {
            case .done:
                return
            case .cancel(let attempt):
                attempt.cancel()
                // It may have finished just before: look again.
                _ = await attempt.result
            case .end(let end):
                await end.value
                return
            }
        }
    }

    // MARK: - Sockets

    public func bindSocket(_ number: UInt8?) async throws -> any AppleTalkServerSocket {
        try openSocket(number)
    }

    /// Binds `number`, or the next free dynamic socket when `nil`. On a transport that has only one
    /// socket, the first caller gets that one and later callers get ``AppleTalkNodeError/noFreeSocket``.
    public func openSocket(_ number: UInt8? = nil, capacity: Int? = nil) throws -> AppleTalkHostSocket {
        try openSocket(number, capacity: capacity, belongsToPrinter: false)
    }

    private func openSocket(
        _ number: UInt8?, capacity: Int? = nil, belongsToPrinter: Bool
    ) throws -> AppleTalkHostSocket {
        try state.withLock { state in
            guard case .running = state.phase, let currentAddress = state.currentAddress else { throw AppleTalkNodeError.closed }
            var wanted = number
            if io.isSingleSocketBound {
                guard state.sockets.isEmpty else { throw AppleTalkNodeError.noFreeSocket }
                if currentAddress.socket != 0 { wanted = currentAddress.socket }
            }
            let chosen: UInt8
            if let wanted {
                guard AppleTalkNode.canBind(wanted) else { throw AppleTalkNodeError.invalidSocket(wanted) }
                guard state.sockets[wanted] == nil else { throw AppleTalkNodeError.socketInUse(wanted) }
                chosen = wanted
            } else {
                guard let free = state.freeSocketNumber() else {
                    throw AppleTalkNodeError.noFreeSocket
                }
                chosen = free
            }
            let socket = AppleTalkHostSocket(
                host: self, number: chosen, address: currentAddress, capacity: capacity ?? options.socketQueue,
                belongsToPrinter: belongsToPrinter
            )
            state.sockets[chosen] = socket
            return socket
        }
    }

    fileprivate func release(_ socket: AppleTalkHostSocket) {
        state.withLock { state in
            guard state.sockets[socket.number] === socket else { return }
            state.stats.overflowed += socket.queue.dropped
            state.sockets[socket.number] = nil
            state.probeSockets.remove(socket.number)
            state.names.removeAll(socket: socket.number)
        }
        socket.queue.close()
    }

    fileprivate func socketClosed() async {
        guard options.stopsWithLastSocket, boundSockets.isEmpty else { return }
        await stop()
    }

    /// Changes the names of a socket that is still bound.
    fileprivate func changeNames(of socket: AppleTalkHostSocket, _ change: (inout NBPNameTable) throws -> Void) throws {
        try state.withLock { state in
            guard state.sockets[socket.number] === socket else { throw AppleTalkNodeError.closed }
            try change(&state.names)
        }
    }

    /// The name of this node's zone: what a router said at the start, or else what the transport knows.
    fileprivate func localZoneName() async -> String? {
        if let learned = state.withLock({ $0.learnedZone }), !learned.isEmpty { return learned }
        return await selfAddressing?.localZoneName()
    }

    // MARK: - Reading

    private func pump() async {
        var failures = 0
        var pacer = BurstPacer()
        while !Task.isCancelled {
            do {
                let began = ContinuousClock.now
                let received = try await io.readDDP()
                failures = 0
                if let received {
                    await refreshAddress()
                    if Task.isCancelled { return }
                    if received.destinationSocket == RTMPConstants.socket { heardRouter(received) }
                    route(received)
                    await pacer.step()
                } else if ContinuousClock.now - began < .milliseconds(1) {
                    // A transport that waits for a datagram itself needs no pause here. One that cannot
                    // wait would keep this loop busy.
                    try await sleep(.milliseconds(5))
                }
            } catch {
                if Task.isCancelled { return }
                if let error = error as? AppleTalkIOError, error == .deviceClosed || error == .deviceNotOpen {
                    logger.debug("host on \(interface) stopped reading: \(error)")
                    transportEnded()
                    return
                }
                // Other errors can last, for example while an interface is down: say so once and wait
                // longer each time, up to a second.
                if failures == 0 { logger.warning("read error on \(interface): \(error)") }
                failures = min(failures + 1, 7)
                try? await sleep(.milliseconds(min(1000, 10 << failures)))
            }
        }
    }

    private func transportEnded() {
        state.withLock { state in
            guard case .running = state.phase else { return }
            state.closeSockets()
            state.phase = .ended
        }
    }

    /// Takes over the address that the transport has now. An unknown part (0) does not replace a known one.
    private func refreshAddress() async {
        guard let live = await selfAddressing?.acquiredLocalAddress() else { return }
        move(to: live)
    }

    private func move(to live: AppleTalkAddress) {
        guard let address = state.withLock({ $0.move(to: live) }) else { return }
        logger.debug("host on \(interface) is now \(address.network).\(address.node)")
    }

    // MARK: - A router that comes up later

    /// Looks at RTMP Data, which routers send every 10 seconds (*Inside AppleTalk, 2nd Ed.*, Ch. 5 p. 5-20).
    /// A transport that addresses itself follows its router itself.
    private func heardRouter(_ datagram: AppleTalkDatagram) {
        state.withLock { $0.neighbors.note(datagram) }
        guard selfAddressing == nil, !io.isSingleSocketBound,
              datagram.protocolType == RTMPConstants.dataProtocolType,
              let rtmp = RTMPParser.parseData(datagram.payload), rtmp.isExtended else { return }
        let canMove = canMove
        state.withLock { state in
            guard case .running = state.phase else { return }
            let now = ContinuousClock.now
            if let known = state.cableRange, now - known.heardAt < state.routerLifetime {
                // All routers of a cable have to agree. One that doesn't is ignored (Ch. 5 p. 5-20).
                guard rtmp.networkRange == known.range else { return }
            } else if state.cableRange != nil {
                state.learnedZone = nil
            }
            state.cableRange = (rtmp.networkRange, now)
            guard state.routerFollower == nil,
                  state.learnedZone == nil || (canMove && state.isReadyToMove(into: rtmp.networkRange)) else { return }
            state.routerFollower = Task {
                await self.follow(rtmp.networkRange)
                self.state.withLock { $0.routerFollower = nil }
            }
        }
    }

    /// Says that what arrives at this open socket does not keep the host from moving.
    func isOnlyForProbes(_ socket: UInt8) {
        state.withLock { _ = $0.probeSockets.insert(socket) }
    }

    /// Whether this host chose its address itself and can take another one.
    private var canMove: Bool { options.address == nil && io is LocalAppleTalkService }

    /// Asks for the zone, then moves. What does not work out is tried again at the next RTMP Data.
    private func follow(_ range: AppleTalkNetworkRange) async {
        if state.withLock({ $0.learnedZone == nil }), let socket = try? openSocket() {
            isOnlyForProbes(socket.number)
            let router = await AppleTalkZoneDiscovery.probeRouter(
                io: socket, replySocket: socket.number, timeout: options.routerProbeTimeout
            )
            socket.closeNow()
            guard !Task.isCancelled, let router, let zone = router.defaultZone, router.networkRange == range else { return }
            if let ethernet = io as? LocalAppleTalkService {
                await ethernet.setRouter(router, expiresAfter: routerLifetime)
            }
            state.withLock { $0.learnedZone = zone }
            logger.debug("host on \(interface) is in zone \(zone)")
        }
        guard canMove, state.withLock({ $0.isReadyToMove(into: range) }), let ethernet = io as? LocalAppleTalkService,
              let address = try? await ethernet.acquireAddressWhileReading(in: range, probeInterval: moveProbeInterval),
              !Task.isCancelled, state.withLock({ $0.isReadyToMove(into: range) }),
              (try? await ethernet.setLocalAddress(network: address.network, node: address.node)) != nil
        else { return }
        move(to: address)
    }

    private func route(_ datagram: AppleTalkDatagram) {
        let target: DatagramQueue? = state.withLock { state in
            guard let currentAddress = state.currentAddress, Self.accepts(datagram, at: currentAddress) else {
                state.stats.filtered += 1
                return nil
            }
            switch AppleTalkNodeRouting.destination(of: datagram) {
            case .socket where io.isSingleSocketBound && Self.isNameLookup(datagram):
                // The macOS helper passes on broadcasts too, but not the socket they were for.
                state.stats.routed += 1
                return state.services
            case .services:
                // RTMP is the transport's business: it learns its network number from it.
                guard datagram.destinationSocket != RTMPConstants.socket else {
                    state.stats.filtered += 1
                    return nil
                }
                state.stats.routed += 1
                return state.services
            case .socket(let number):
                guard let socket = state.sockets[number] else {
                    state.stats.unbound += 1
                    return nil
                }
                state.stats.routed += 1
                if datagram.destinationNode != 0xFF, !state.probeSockets.contains(number) { state.lastUnicast = .now }
                return socket.queue
            case .drop:
                state.stats.filtered += 1
                return nil
            }
        }
        target?.push(datagram)
    }

    private static func isNameLookup(_ datagram: AppleTalkDatagram) -> Bool {
        datagram.protocolType == DDPConstants.protocolNBP && NBPParser.parseAnswerableLookup(datagram.payload) != nil
    }

    /// Whether a datagram from the transport is for the node at `local`.
    ///
    /// - It did not come from this node: some links hand back what was sent.
    /// - It is for the broadcast node 255, on any network: a transport delivers only broadcasts for
    ///   its own cable, and the number may be any in the cable's range (*Inside AppleTalk, 2nd Ed.*,
    ///   Ch. 4).
    /// - Or it is for this node on this network. A promiscuous Ethernet interface also delivers
    ///   datagrams for the same node number on another network. Network 0 means "this network", and
    ///   until this node knows its network, any number may be meant.
    /// - Or it is a name lookup for node 0, which is how a router sends a `FwdReq` to every node of a
    ///   network (Ch. 7 & Ch. 8 p. 8-20).
    static func accepts(_ datagram: AppleTalkDatagram, at local: AppleTalkAddress) -> Bool {
        if datagram.sourceNode == local.node, datagram.sourceNet == local.network || datagram.sourceNet == 0 {
            return false
        }
        if datagram.destinationNode == 0xFF { return true }
        guard datagram.destinationNet == 0 || local.network == 0 || datagram.destinationNet == local.network else {
            return false
        }
        if datagram.destinationNode == 0 {
            return datagram.protocolType == DDPConstants.protocolNBP
                && datagram.destinationSocket == NBPConstants.nisSocket
        }
        return datagram.destinationNode == local.node
    }

    /// Whether a single-socket DDP forwarder (such as macOS `AfterTalkHelper`'s `DDPHandler`)
    /// bound to `local` (`network.node.socket`) should deliver `datagram` to its client.
    ///
    /// Follows *Inside AppleTalk, 2nd Ed.* Ch. 4 (DDP delivery), Ch. 5 p. 5-20 (RTMP Data
    /// broadcasts), Ch. 7 pp. 7-8–7-9 (NBP Confirm & Lookup), and Ch. 8 p. 8-20 (routed NBP
    /// `FwdReq`):
    /// - Drops self-originated echoes from `local.network.local.node` (or network `0`).
    /// - For cable broadcasts (`destinationNode == 0xFF`), delivers packets addressed to
    ///   `local.socket`, NIS socket `2` (NBP), or RTMP Data broadcasts on socket `1` (DDP
    ///   protocol type `1`, so Chooser/browser clients in helper mode keep refreshing their
    ///   50-second router aging timer), while dropping unrelated broadcast socket traffic.
    /// - Delivers routed NBP `FwdReq` packets addressed to node `0` on `local`'s network (NIS
    ///   socket `2`).
    /// - For unicast datagrams addressed to `local`'s `(network, node)` (treating network `0` on
    ///   either side as "this network"), accepts `local.socket` as well as unicast NBP Confirm
    ///   (`LkUp`) addressed to NIS socket `2`, preventing cross-delivery when multiple bindings
    ///   share the same socket number at different nodes on a promiscuous interface.
    public static func acceptsSingleSocket(_ datagram: AppleTalkDatagram, at local: AppleTalkAddress) -> Bool {
        guard accepts(datagram, at: local) else { return false }
        if datagram.destinationNode == 0xFF {
            // Forward RTMP Data broadcasts (socket 1, DDP protocol type 1) so Chooser/browser
            // clients in helper mode continue refreshing their 50-second router aging timer
            // (*Inside AppleTalk, 2nd Ed.*, Ch. 5 p. 5-20).
            if datagram.destinationSocket == RTMPConstants.socket,
               datagram.protocolType == RTMPConstants.dataProtocolType {
                return true
            }
            return datagram.destinationSocket == local.socket
                || datagram.destinationSocket == NBPConstants.nisSocket
        }
        if datagram.destinationNode == 0 {
            return true
        }
        // Unicast NBP Confirm (LkUp) arrives at NIS socket 2 on the server's (network, node)
        // (*Inside AppleTalk, 2nd Ed.*, Ch. 7 pp. 7-8–7-9).
        if datagram.destinationSocket == NBPConstants.nisSocket {
            return datagram.protocolType == DDPConstants.protocolNBP
        }
        return datagram.destinationSocket == local.socket
    }

    // MARK: - NBP and AEP

    /// Answers lookups and echoes. A task of its own, so that a reply that cannot be sent yet does not
    /// hold up the other sockets.
    private func runServices(_ queue: DatagramQueue) async {
        var pacer = BurstPacer()
        let answers = AnswerTasks()
        defer { answers.cancelAll() }
        while !Task.isCancelled {
            guard let datagram = try? await queue.pop() else { return }
            await pacer.step()
            answers.run { await self.answer(datagram) }
        }
    }

    private func answer(_ datagram: AppleTalkDatagram) async {
        let now = state.withLock { state in
            state.currentAddress.map { ($0, state.learnedZone, state.hiddenNames, state.names, state.secretName) }
        }
        guard let (address, zone, hidden, names, mark) = now else { return }
        if datagram.protocolType == DDPConstants.protocolNBP {
            await io.answerNBPLookup(datagram, at: address, localZone: zone) { request in
                if let mark, request.type == mark.type {
                    return [NBPRegisteredName(
                        object: mark.object, type: mark.type, zone: mark.zone, socket: NBPConstants.nisSocket
                    )]
                }
                return switch hidden {
                case .nothing: names.candidates(for: request)
                case .routable: names.candidates(for: request).filter(\.isForCableOnly)
                case .all: []
                }
            }
        } else if let reply = AEPResponder.makeReply(for: datagram, localAddress: address) {
            // Most transports answer echoes themselves and do not pass them on.
            try? await io.sendReply(
                [reply.payload], to: reply.destination, from: reply.sourceSocket,
                protocolType: reply.protocolType, replyingTo: reply.replyHardwareAddress
            )
        }
    }
}

/// The names of a node that are not shown, because the same servers are found at another node of this computer.
enum AppleTalkHiddenNames: Sendable {
    case nothing
    /// The other node is on another cable of the zone, where a router leads. Names for one cable only
    /// (``NBPRegisteredName/isForCableOnly``) are still shown.
    case routable
    /// The other node is on the same cable.
    case all
}

/// One bound socket of an ``AppleTalkSocketHost``. Reads return only datagrams for it, and everything
/// it sends leaves from it. After `close()`, reading and sending throw `AppleTalkIOError.deviceClosed`.
public final class AppleTalkHostSocket: AppleTalkServerSocket, AppleTalkSelfAddressingIO, AppleTalkDeliveryFeedback,
    Sendable {
    public let number: UInt8
    public let isNonExtendedLocalTalk: Bool
    public let isSingleSocketBound: Bool
    let queue: DatagramQueue
    fileprivate let belongsToPrinter: Bool
    private let host: AppleTalkSocketHost

    private struct State {
        var address: AppleTalkAddress
        var pacer = BurstPacer()
        var destinationCheck: (@Sendable (AppleTalkAddress) throws -> Void)?
    }

    private let state: Locked<State>

    fileprivate init(
        host: AppleTalkSocketHost, number: UInt8, address: AppleTalkAddress, capacity: Int, belongsToPrinter: Bool
    ) {
        self.host = host
        self.belongsToPrinter = belongsToPrinter
        self.number = number
        self.state = Locked(State(
            address: AppleTalkAddress(network: address.network, node: address.node, socket: number)
        ))
        self.queue = DatagramQueue(capacity: capacity)
        self.isNonExtendedLocalTalk = host.io.isNonExtendedLocalTalk
        self.isSingleSocketBound = host.io.isSingleSocketBound
    }

    /// The address that others reach this socket at now. It changes when the transport learns its
    /// network number, so ask each time instead of keeping it.
    public var boundAddress: AppleTalkAddress { state.withLock { $0.address } }
    public var isClosed: Bool { queue.isClosed }
    /// Datagrams dropped because this socket's queue was full.
    public var droppedDatagrams: Int { queue.dropped }

    fileprivate func moved(to node: AppleTalkAddress) {
        state.withLock { $0.address = AppleTalkAddress(network: node.network, node: node.node, socket: number) }
    }

    /// Calls `check` before each datagram is sent, which is not sent if it throws.
    func setDestinationCheck(_ check: @escaping @Sendable (AppleTalkAddress) throws -> Void) {
        state.withLock { $0.destinationCheck = check }
    }

    private func checkSending(to destination: AppleTalkAddress) throws {
        guard !isClosed else { throw AppleTalkIOError.deviceClosed }
        try state.withLock { $0.destinationCheck }?(destination)
    }

    // MARK: AppleTalkDatagramIO

    /// The host has opened the transport already.
    public func open(interface: String, promiscuous: Bool) async throws {}

    /// Ignored: the address belongs to the host.
    public func setLocalAddress(network: UInt16, node: UInt8) async throws {}

    /// Releases the socket and its names. Safe to call more than once.
    public func close() async {
        closeNow()
        await host.socketClosed()
    }

    public func closeNow() { host.release(self) }

    /// Sends from this socket. `sourceSocket` is ignored: a socket sends as itself.
    public func sendDDP(
        destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payload: Data
    ) async throws {
        try checkSending(to: destination)
        try await host.io.sendDDP(
            destination: destination, sourceSocket: number, protocolType: protocolType, payload: payload
        )
    }

    public func sendDDPBatch(
        destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payloads: [Data]
    ) async throws {
        try checkSending(to: destination)
        try await host.io.sendDDPBatch(
            destination: destination, sourceSocket: number, protocolType: protocolType, payloads: payloads
        )
    }

    public func sendDDPReplies(
        destination: AppleTalkAddress, protocolType: UInt8, payloads: [Data], replyingTo hardwareAddress: [UInt8]?
    ) async throws {
        try checkSending(to: destination)
        try await host.io.sendReply(
            payloads, to: destination, from: number, protocolType: protocolType, replyingTo: hardwareAddress
        )
    }

    /// The next datagram for this socket, however long that takes.
    public func readDDP() async throws -> AppleTalkDatagram? {
        let datagram = try await queue.pop()
        if state.withLock({ $0.pacer.count() }) { await Task.yield() }
        return datagram
    }

    // MARK: Address and names

    public func acquiredLocalAddress() async -> AppleTalkAddress? { boundAddress }

    public func localZoneName() async -> String? { await host.localZoneName() }

    public func deliveryFailed(to address: AppleTalkAddress) async {
        await (host.io as? any AppleTalkDeliveryFeedback)?.deliveryFailed(to: address)
    }

    public func registerNBPName(object: String, type: String, zone: String) throws {
        try host.changeNames(of: self) {
            try $0.register(NBPName(object: object, type: type, zone: zone), socket: number)
        }
    }

    public func replaceNBPNames(_ names: [NBPName]) throws {
        try host.changeNames(of: self) { try $0.replace(with: names, socket: number) }
    }

    public func answerNBPLookups(with source: NBPNameSource?) throws {
        try host.changeNames(of: self) { $0.setSource(source, socket: number) }
    }
}
