// AURPPeerSession.swift
// AppleTalkCore
//
// The one RFC 1504 AURP connection state machine, shared by `AURPTunnelService` (a single
// host behind a tunnel) and `AURPRouterPort` (an exterior port of `AppleTalkRouter`).
//
// References: `docs/reverse-engineering/09-appletalk-core-aurp.md` §3 (Apple Internet Router
// 3.0.1 `Router` `CODE:1` / `CODE:3` and `'UCns':0`) and RFC 1504 as cited there.

/// Pure-value RFC 1504 peer state machine: no sockets, tasks or clocks of its own.
///
/// AURP runs two independent one-way connections between a pair of exterior routers
/// (`09-appletalk-core-aurp.md` §3.3):
/// - the **receiver** side, which we open with `Open-Req` and on which the peer sends us its
///   routes (`RI-Rsp`, `RI-Upd`) and zones (`ZI-Rsp`);
/// - the **sender** side, which the peer opens and on which we send ours.
///
/// The owner feeds it received packets (``receive(header:command:exports:now:)``), calls
/// ``tick(now:)`` no later than ``nextDeadline``, transmits the returned packets in order and then
/// acts on the returned events. Time is always passed in, so every loss and restart case can be
/// tested without waiting.
///
/// Timers and retry counts are those AIR 3.0.1 loads from `'UCns':0` (§3.2).
public struct AURPPeerSession: Sendable {

    // MARK: - Configuration

    /// What is kept from one peer. All of GlobalTalk fits several times.
    enum Limits {
        static let routes = 4096
        /// An extended network has at most 255 zones (*Inside AppleTalk, 2nd Ed.*, Ch. 8 p. 8-4).
        static let zonesPerNetwork = 255
        /// Names in all zone lists together. Every network keeps at least one.
        static let zoneNames = 8192
        /// Zone lists being collected at a time. If there are more, packets were lost, and all are asked for again.
        static let partialZoneLists = 256
        static let domainZones = 8192
        /// Bytes of zone answers sent at once, and per second from then on.
        static let zoneAnswerBurst = 524_288.0
        static let zoneAnswerRate = 65_536.0
    }

    /// Connection policy and timers (`'UCns':0`, `09-appletalk-core-aurp.md` §3.2).
    public struct Configuration: Sendable {
        /// Whether we open (and reopen) the receiver connection ourselves. A listen-only peer
        /// answers `Open-Req` but never sends one.
        public var initiates: Bool
        /// `true` when no peer is configured and we must wait for one to contact us, so nothing
        /// can be sent before its first `Open-Req` arrives.
        public var awaitsPeer: Bool
        /// Whether to ask for the peer's domain-wide zone list (`GDZL-Req`) after its routes.
        public var requestsDomainZones: Bool
        /// Time for which `Open-Req` is repeated quickly before falling back to slow retries.
        public var handshakeTimeout: Duration
        /// `Open-Req` spacing within ``handshakeTimeout``.
        public var openRetryInterval: Duration = .milliseconds(350)
        /// First slow `Open-Req` delay after a failed handshake or a lost connection; doubles up
        /// to ``maxReopenDelay``.
        public var initialReopenDelay: Duration = .seconds(2)
        /// Longest delay between `Open-Req` retries. AIR waits 300 s (`'UCns':0` `+0x18`); one
        /// 40-byte datagram a minute is cheap and shortens an outage after the peer returns.
        public var maxReopenDelay: Duration = .seconds(60)
        /// `Tickle` spacing (`'UCns':0` `+0x0a`, 30 s).
        public var tickleInterval: Duration
        /// Silence after which a connection is considered dead (`'UCns':0` `+0x06`, 90 s).
        public var lastHeardTimeout: Duration
        /// Retries for `RI-Req`, `RI-Rsp` and `RI-Upd` (`'UCns':0` `+0x0e`, 3).
        public var maxRetries: Int
        /// Retransmission interval (`'UCns':0` `+0x14`, 2 s).
        public var retryInterval: Duration
        /// Largest AURP datagram we send (`'UCns':0` `+0x12`, 1024 bytes).
        public var maxPacketSize: Int

        public init(
            initiates: Bool,
            awaitsPeer: Bool = false,
            requestsDomainZones: Bool = false,
            handshakeTimeout: Duration = .seconds(3),
            tickleInterval: Duration = .seconds(30),
            lastHeardTimeout: Duration = .seconds(AURPConstants.defaultLastHeardTimeoutSeconds),
            maxRetries: Int = AURPConstants.defaultMaxRetries,
            retryInterval: Duration = .seconds(AURPConstants.defaultRetryIntervalSeconds),
            maxPacketSize: Int = AURPConstants.maxPacketSize
        ) {
            self.initiates = initiates
            self.awaitsPeer = awaitsPeer
            self.requestsDomainZones = requestsDomainZones
            self.handshakeTimeout = handshakeTimeout
            self.tickleInterval = tickleInterval
            self.lastHeardTimeout = lastHeardTimeout
            self.maxRetries = max(1, maxRetries)
            self.retryInterval = retryInterval
            self.maxPacketSize = max(48, maxPacketSize)
        }
    }

    /// The routes and zones we advertise to the peer.
    public struct Exports: Sendable {
        public var routes: [AURPRouteTuple]
        /// Zone lists keyed by the start of each route's network range.
        public var zones: [UInt16: [String]]

        public init(routes: [AURPRouteTuple] = [], zones: [UInt16: [String]] = [:]) {
            self.routes = routes
            self.zones = zones
        }
    }

    /// State changes the owner must act on.
    public enum Event: Equatable, Sendable {
        /// The peer accepted our `Open-Req`.
        case receiverOpened
        /// The peer refused our `Open-Req` with this RFC 1504 error code.
        case receiverRejected(Int16)
        /// The peer's complete routing table has arrived (`RI-Rsp` with `Last`).
        case routesSynced
        /// An `RI-Upd` changed ``routes``.
        case routesChanged
        /// ``zones`` or ``domainZones`` changed.
        case zonesChanged
        /// A `Tickle-Ack` arrived.
        case tickleAcked
        /// The receiver connection ended; ``routes`` and ``zones`` are now empty.
        case receiverLost
        /// A peer we did not configure is gone: the link may accept another one.
        case peerReleased
    }

    /// Packets to send, in order, and then events to handle.
    public struct Output: Sendable {
        public var packets: [AURPPacket] = []
        public var events: [Event] = []

        public init() {}
    }

    // MARK: - State

    /// Receiver connection life cycle (us <- peer).
    private enum ReceiverPhase: Sendable {
        case idle
        case opening
        case open
    }

    /// A sequenced packet kept until the peer acknowledges it, so a lost one is resent unchanged.
    private struct SequencedPacket: Sendable {
        var sequence: UInt16 = 0
        var flags: AURPFlags
        var command: AURPCommand
        /// Networks whose zones the peer may ask for by setting `SZI` on its `RI-Ack`
        /// (AIR 3.0.1 `CODE:3` `0x48aa`).
        var networks: [UInt16]
        var retries = 0

        var isRouteResponse: Bool {
            if case .riRsp = command { return true }
            return false
        }
    }

    public let configuration: Configuration
    /// How this router names itself to the peer. A passive link takes the name by which the peer called it:
    /// before that it cannot know which of its addresses the peer uses.
    public private(set) var localDI: AURPDomainIdentifier
    private let initialLocalDI: AURPDomainIdentifier
    public private(set) var peerDI: AURPDomainIdentifier

    private var phase: ReceiverPhase = .idle
    private var receiverConnectionID: UInt16 = 0
    private var expectedSequence: UInt16 = 1
    private var receiverLastHeard: ContinuousClock.Instant
    private var nextOpenAt: ContinuousClock.Instant?
    private var lastOpenSentAt: ContinuousClock.Instant?
    private var fastOpenUntil: ContinuousClock.Instant
    private var reopenDelay: Duration
    private var nextTickleAt: ContinuousClock.Instant
    private var nextRouteRequestAt: ContinuousClock.Instant
    private var routeRequestsSent = 0
    private var nextZoneRequestAt: ContinuousClock.Instant
    private var zoneRequestsSent = 0
    private var domainZonesPending = false

    /// The peer's routes, keyed by the start of their network range.
    public private(set) var routes: [UInt16: AURPRouteTuple] = [:]
    /// The peer's complete zone lists, keyed like ``routes``.
    public private(set) var zones: [UInt16: [String]] = [:]
    /// Zones learned from the peer's domain-wide list (`GDZL-Rsp`).
    public private(set) var domainZones: [String] = []
    /// `true` once the peer's initial routing table has arrived completely.
    public private(set) var initialRoutesComplete = false
    /// Networks whose cached zones the peer has since changed (`ZC`).
    private var staleZones: Set<UInt16> = []
    /// Subcode 2 `ZI-Rsp` lists still being collected. The declared count covers all packets of
    /// that network (AIR 3.0.1 `CODE:1` `RTMPOSTEXTZONEFUNC` `0x6f72`).
    private var partialZones: [UInt16: (expected: Int, zones: [String])] = [:]
    /// How many lists are being collected. For tests.
    var partialZoneListCount: Int { partialZones.count }
    /// The number of names in ``zones``.
    private var zoneNameCount = 0
    /// Bytes of zone answers that may still be sent now.
    private var zoneAnswerAllowance = Limits.zoneAnswerBurst
    private var allowanceUpdatedAt: ContinuousClock.Instant

    private var senderConnectionID: UInt16?
    private var senderOpenedAt: ContinuousClock.Instant
    private var senderLastHeard: ContinuousClock.Instant
    private var nextSendSequence: UInt16 = 1
    private var outstanding: SequencedPacket?
    private var retransmitAt: ContinuousClock.Instant
    private var queued: [SequencedPacket] = []
    /// A new connection the peer asked for while the old one still looked open.
    private var pendingOpenID: UInt16?
    /// When the peer first asked for the connection in `pendingOpenID`.
    private var pendingOpenSince: ContinuousClock.Instant

    /// A repeated `Open-Req` for an open connection is a late duplicate within this time, and a
    /// restarted peer that happens to reuse its connection ID after it.
    private static let duplicateOpenWindow: Duration = .seconds(10)

    public init(
        configuration: Configuration,
        localDI: AURPDomainIdentifier,
        peerDI: AURPDomainIdentifier,
        now: ContinuousClock.Instant
    ) {
        self.configuration = configuration
        self.localDI = localDI
        self.initialLocalDI = localDI
        self.peerDI = peerDI
        self.receiverLastHeard = now
        self.pendingOpenSince = now
        self.fastOpenUntil = now
        self.reopenDelay = configuration.initialReopenDelay
        self.nextTickleAt = now
        self.nextRouteRequestAt = now
        self.nextZoneRequestAt = now
        self.senderOpenedAt = now
        self.senderLastHeard = now
        self.retransmitAt = now
        self.allowanceUpdatedAt = now
    }

    // MARK: - Inspection

    /// `true` while the peer is sending us its routes.
    public var isReceiverOpen: Bool { phase == .open }

    /// `true` while the peer is receiving our routes.
    public var isSenderOpen: Bool { senderConnectionID != nil }

    /// `true` when the zone list of every learned network is known and current.
    public var hasAllZones: Bool { !routes.keys.contains(where: isMissingZones) }

    /// `true` when nothing asked of the peer about zones is still unanswered.
    public var isZoneDiscoveryComplete: Bool {
        initialRoutesComplete && hasAllZones && !domainZonesPending
    }

    /// When ``tick(now:)`` must next run, or `nil` when no timer is pending.
    public var nextDeadline: ContinuousClock.Instant? {
        var deadlines: [ContinuousClock.Instant] = []
        switch phase {
        case .idle:
            break
        case .opening:
            if let nextOpenAt { deadlines.append(nextOpenAt) }
        case .open:
            deadlines.append(receiverLastHeard + configuration.lastHeardTimeout)
            deadlines.append(nextTickleAt)
            if !initialRoutesComplete {
                deadlines.append(nextRouteRequestAt)
            } else if !hasAllZones || domainZonesPending {
                deadlines.append(nextZoneRequestAt)
            }
        }
        if senderConnectionID != nil {
            deadlines.append(outstanding == nil ? senderLastHeard + configuration.lastHeardTimeout : retransmitAt)
        }
        return deadlines.min()
    }

    /// Whether answering `command` needs current ``Exports``.
    public static func needsExports(header: AURPHeader, command: AURPCommand) -> Bool {
        switch command {
        case .riReq, .ziReq, .gznReq, .gdzlReq:
            return true
        case .riAck:
            return header.flags.contains(.sendZoneInfo)
        default:
            return false
        }
    }

    /// Validates and decodes a tunnelled DDP datagram (AURP packet type 2).
    ///
    /// AURP carries long-header DDP only. A datagram that has already made 15 hops is discarded
    /// (RFC 1504 p. 66), and so is one whose non-zero checksum is wrong (*Inside AppleTalk, 2nd
    /// Ed.*, Ch. 4 p. 4-17; `OTLib$ddp` `FUN_10003f24`).
    public static func decodeTunneledDDP(_ packet: AURPPacket) -> DDPDatagram? {
        guard case .appleTalkDDP(let bytes) = packet.body,
              let datagram = DDPHelper.parse(bytes, lapType: 2),
              datagram.hopCount < RTMPConstants.maxDistance,
              DDPHelper.verifyChecksum(datagram) else {
            return nil
        }
        return datagram
    }

    // MARK: - Commands from the owner

    /// Begin opening the receiver connection, unless we only listen or have no peer yet.
    public mutating func start(now: ContinuousClock.Instant) -> Output {
        var out = Output()
        if configuration.initiates && !configuration.awaitsPeer {
            beginOpening(now: now, output: &out)
        }
        return out
    }

    /// Talk to the peer under another identifier, because its name leads to another address now.
    public mutating func movePeer(to identifier: AURPDomainIdentifier, now: ContinuousClock.Instant) -> Output {
        var out = Output()
        peerDI = identifier
        if configuration.initiates, phase != .open { beginOpening(now: now, output: &out) }
        return out
    }

    /// Queue routing events for the peer as `RI-Upd` packets no larger than the packet limit.
    /// Does nothing while the peer has no open connection: it gets the full table when it asks.
    public mutating func push(_ events: [AURPEventTuple], now: ContinuousClock.Instant) -> Output {
        var out = Output()
        guard senderConnectionID != nil, !events.isEmpty else { return out }
        for chunk in Self.chunks(events, budget: maxBodyBytes, size: { $0.encode().count }) {
            let networks = chunk.compactMap { event -> UInt16? in
                switch event.eventCode {
                case .netAdded, .netDistChange, .netZoneChange:
                    return event.route?.rangeStart
                case .null, .netDeleted, .netRouteChange:
                    return nil
                }
            }
            queued.append(SequencedPacket(flags: [], command: .riUpd(events: chunk), networks: networks))
        }
        sendNextSequenced(now: now, output: &out)
        return out
    }

    /// A `Tickle` for the receiver connection, or nothing when it is not open.
    public func tickle() -> Output {
        var out = Output()
        if phase == .open {
            out.packets.append(packet(receiverConnectionID, .tickle))
        }
        return out
    }

    /// The `Router-Down` packets that end both connections (AIR 3.0.1 `CODE:3` `0x3b74`): the
    /// sender side uses the next sequence number, the receiver side sequence 0.
    public mutating func shutdown() -> [AURPPacket] {
        var packets: [AURPPacket] = []
        let command = AURPCommand.routerDown(errorCode: AURPErrorCode.normalClose.rawValue)
        if let senderConnectionID {
            packets.append(packet(senderConnectionID, command, sequence: nextSendSequence))
        }
        if phase == .open {
            packets.append(packet(receiverConnectionID, command))
        }
        clearSender()
        clearReceiver()
        return packets
    }

    // MARK: - Timers

    /// Run every timer that is due.
    public mutating func tick(now: ContinuousClock.Instant) -> Output {
        var out = Output()
        tickReceiver(now: now, output: &out)
        tickSender(now: now, output: &out)
        return out
    }

    private mutating func tickReceiver(now: ContinuousClock.Instant, output out: inout Output) {
        switch phase {
        case .idle:
            return

        case .opening:
            if let due = nextOpenAt, now >= due {
                sendOpenRequest(now: now, output: &out)
            }

        case .open:
            // LastHeard timer: only packets on this connection count. A peer that restarted may
            // still be talking to us on the other one.
            if now - receiverLastHeard >= configuration.lastHeardTimeout {
                loseReceiver(now: now, output: &out)
                return
            }
            if now >= nextTickleAt {
                nextTickleAt = now + configuration.tickleInterval
                out.packets.append(packet(receiverConnectionID, .tickle))
            }
            if !initialRoutesComplete {
                if now >= nextRouteRequestAt {
                    sendRouteRequest(now: now, output: &out)
                }
            } else if !hasAllZones || domainZonesPending, now >= nextZoneRequestAt {
                // ZI-Rsp and GDZL-Rsp are unsequenced, so asking again is the only recovery.
                sendZoneRequests(now: now, output: &out)
            }
        }
    }

    private mutating func tickSender(now: ContinuousClock.Instant, output out: inout Output) {
        guard let connectionID = senderConnectionID else { return }
        if var waiting = outstanding {
            guard now >= retransmitAt else { return }
            if waiting.retries < configuration.maxRetries {
                waiting.retries += 1
                outstanding = waiting
                retransmitAt = now + configuration.retryInterval
                out.packets.append(packet(connectionID, waiting.command, sequence: waiting.sequence, flags: waiting.flags))
                return
            }
            // Unacknowledged after every retry: the connection is dead. Accept the one the peer
            // asked for in the meantime, if any.
            let replacement = pendingOpenID
            clearSender()
            if let replacement {
                acceptSender(replacement, now: now, output: &out)
                if phase == .open, receiverLastHeard < pendingOpenSince {
                    // The peer did not answer the Tickles on our receiver connection either: it was
                    // restarted. If it did, it only lost the other connection. Dropping this one
                    // as well would make the peer do the same, and so on without end.
                    loseReceiver(now: now, output: &out)
                    if configuration.initiates {
                        beginOpening(now: now, output: &out)
                    }
                }
            } else {
                releasePeerIfUnused(output: &out)
            }
        } else if now - senderLastHeard >= configuration.lastHeardTimeout {
            // Nothing, not even a Tickle, from the peer: probe with a Null RI-Upd (§3.3).
            probeSender(now: now, output: &out)
        }
    }

    // MARK: - Received packets

    /// Adopt the peer's Domain Identifier when ours for it is still null, so replies carry the
    /// 22-byte IPv4 Domain Header AIR 3.0.1 requires (`IPTunnel` `atlk:4` `0x47a`, §3.1).
    /// Without a configured peer, only a valid `Open-Req` identifies one.
    public mutating func adoptPeerIdentifier(from packet: AURPPacket) {
        guard peerDI == .null, packet.domainHeader.sourceDI != .null else { return }
        if configuration.awaitsPeer && !Self.isValidOpenRequest(packet) { return }
        peerDI = packet.domainHeader.sourceDI
        if configuration.awaitsPeer, packet.domainHeader.destinationDI != .null { localDI = packet.domainHeader.destinationDI }
    }

    /// `true` for an `Open-Req` with a non-zero connection ID and sequence number 0
    /// (AIR 3.0.1 `CODE:3` `0x4ee0`, `0x4ee8`): the only packet that may introduce a new peer.
    public static func isValidOpenRequest(_ packet: AURPPacket) -> Bool {
        guard case .routing(let header, .openReq) = packet.body else { return false }
        return header.connectionID != 0 && header.sequenceNumber == 0
    }

    /// Process one received AURP routing packet.
    ///
    /// - Parameter exports: what we advertise; only read when ``needsExports(header:command:)``.
    public mutating func receive(
        header: AURPHeader,
        command: AURPCommand,
        exports: Exports = Exports(),
        now: ContinuousClock.Instant
    ) -> Output {
        var out = Output()
        switch command {
        case .openRsp, .riRsp, .riUpd, .ziRsp, .gznRsp, .gdzlRsp, .tickleAck:
            receiveOnReceiver(header: header, command: command, now: now, output: &out)
        case .openReq(let version, _):
            receiveOpenRequest(header: header, version: version, now: now, output: &out)
        case .riReq, .riAck, .ziReq, .gznReq, .gdzlReq, .tickle:
            receiveOnSender(header: header, command: command, exports: exports, now: now, output: &out)
        case .routerDown:
            receiveRouterDown(header: header, now: now, output: &out)
        }
        return out
    }

    /// AIR 3.0.1 `CODE:3` `0x5118..0x51a0`: a non-zero sequence number means the peer's sender is
    /// closing (our receiver), and 0 means its receiver is closing (our sender). Both are answered
    /// with `RI-Ack`.
    private mutating func receiveRouterDown(
        header: AURPHeader,
        now: ContinuousClock.Instant,
        output out: inout Output
    ) {
        if phase == .open, header.connectionID == receiverConnectionID, header.sequenceNumber != 0 {
            out.packets.append(packet(receiverConnectionID, .riAck, sequence: header.sequenceNumber))
            loseReceiver(now: now, output: &out)
        } else if header.sequenceNumber == 0, let senderConnectionID, header.connectionID == senderConnectionID {
            out.packets.append(packet(senderConnectionID, .riAck))
            clearSender()
            releasePeerIfUnused(output: &out)
        } else if phase == .open, header.connectionID == receiverConnectionID {
            loseReceiver(now: now, output: &out)
        }
    }

    // MARK: - Receiver connection (us <- peer)

    private mutating func beginOpening(now: ContinuousClock.Instant, output out: inout Output) {
        if phase != .opening {
            phase = .opening
            receiverConnectionID = Self.newConnectionID(after: receiverConnectionID)
        }
        fastOpenUntil = now + configuration.handshakeTimeout
        reopenDelay = configuration.initialReopenDelay
        sendOpenRequest(now: now, output: &out)
    }

    private mutating func sendOpenRequest(now: ContinuousClock.Instant, output out: inout Output) {
        out.packets.append(packet(
            receiverConnectionID,
            .openReq(version: AURPConstants.aurpVersion, options: []),
            flags: .allSUI
        ))
        lastOpenSentAt = now
        if now + configuration.openRetryInterval < fastOpenUntil {
            nextOpenAt = now + configuration.openRetryInterval
        } else {
            scheduleSlowOpen(now: now)
        }
    }

    private mutating func scheduleSlowOpen(now: ContinuousClock.Instant) {
        nextOpenAt = now + reopenDelay
        reopenDelay = min(reopenDelay * 2, configuration.maxReopenDelay)
    }

    private mutating func sendRouteRequest(now: ContinuousClock.Instant, output out: inout Output) {
        out.packets.append(packet(receiverConnectionID, .riReq, flags: .allSUI))
        routeRequestsSent += 1
        nextRouteRequestAt = now + (routeRequestsSent < configuration.maxRetries
            ? configuration.retryInterval
            : max(configuration.retryInterval, configuration.tickleInterval))
    }

    private mutating func sendZoneRequests(now: ContinuousClock.Instant, output out: inout Output) {
        let missing = networksMissingZones()
        for chunk in Self.chunks(missing, budget: maxBodyBytes - 2, size: { _ in 2 }) {
            out.packets.append(packet(receiverConnectionID, .ziReq(networks: chunk)))
        }
        if domainZonesPending {
            out.packets.append(packet(
                receiverConnectionID,
                .gdzlReq(startIndex: UInt16(clamping: domainZones.count + 1))
            ))
        }
        zoneRequestsSent += 1
        if zoneRequestsSent < configuration.maxRetries {
            nextZoneRequestAt = now + configuration.retryInterval
        } else {
            // Not every peer implements GDZL; a network can also have no zone name yet.
            domainZonesPending = false
            nextZoneRequestAt = now + max(configuration.retryInterval, configuration.tickleInterval)
        }
    }

    private mutating func requestZonesNow(now: ContinuousClock.Instant, output out: inout Output) {
        guard !hasAllZones || domainZonesPending else { return }
        zoneRequestsSent = 0
        sendZoneRequests(now: now, output: &out)
    }

    private func networksMissingZones() -> [UInt16] {
        routes.keys.filter(isMissingZones).sorted()
    }

    private func isMissingZones(_ network: UInt16) -> Bool {
        (zones[network] ?? []).isEmpty || staleZones.contains(network)
    }

    /// Replaces or, with `nil`, removes the zone list of a network.
    private mutating func setZones(_ names: [String]?, for network: UInt16) {
        zoneNameCount -= zones[network]?.count ?? 0
        guard let names else {
            zones[network] = nil
            return
        }
        let room = max(1, min(Limits.zonesPerNetwork, Limits.zoneNames - zoneNameCount))
        zones[network] = Array(names.prefix(room))
        zoneNameCount += min(names.count, room)
    }

    private mutating func clearReceiver() {
        phase = .idle
        nextOpenAt = nil
        expectedSequence = 1
        initialRoutesComplete = false
        domainZonesPending = false
        routes.removeAll()
        zones.removeAll()
        zoneNameCount = 0
        domainZones.removeAll()
        staleZones.removeAll()
        partialZones.removeAll()
    }

    /// End the receiver connection and, if it is ours to open, schedule a new one.
    private mutating func loseReceiver(now: ContinuousClock.Instant, output out: inout Output) {
        clearReceiver()
        out.events.append(.receiverLost)
        releasePeerIfUnused(output: &out)
        guard configuration.initiates, !configuration.awaitsPeer || isSenderOpen else { return }
        phase = .opening
        receiverConnectionID = Self.newConnectionID(after: receiverConnectionID)
        fastOpenUntil = now
        reopenDelay = configuration.initialReopenDelay
        scheduleSlowOpen(now: now)
    }

    private mutating func receiveOnReceiver(
        header: AURPHeader,
        command: AURPCommand,
        now: ContinuousClock.Instant,
        output out: inout Output
    ) {
        guard phase != .idle, header.connectionID == receiverConnectionID else { return }

        if case .openRsp(let rateOrError, _) = command {
            // AIR 3.0.1 CODE:3 0x5052: sequence number 0; a negative value is an error code.
            guard phase == .opening, header.sequenceNumber == 0 else { return }
            if rateOrError < 0 {
                fastOpenUntil = now
                scheduleSlowOpen(now: now)
                out.events.append(.receiverRejected(rateOrError))
                return
            }
            phase = .open
            nextOpenAt = nil
            expectedSequence = 1
            receiverLastHeard = now
            nextTickleAt = now + configuration.tickleInterval
            routeRequestsSent = 0
            out.events.append(.receiverOpened)
            sendRouteRequest(now: now, output: &out)
            return
        }

        guard phase == .open else { return }
        switch command {
        case .riRsp(let received):
            guard acceptSequence(header, now: now, output: &out) else { return }
            for route in received {
                store(route)
            }
            nextRouteRequestAt = now + configuration.retryInterval
            if header.flags.contains(.last) {
                initialRoutesComplete = true
                domainZonesPending = configuration.requestsDomainZones
                out.events.append(.routesSynced)
                requestZonesNow(now: now, output: &out)
            }

        case .riUpd(let events):
            guard acceptSequence(header, now: now, output: &out) else { return }
            applyUpdate(events, now: now, output: &out)

        case .ziRsp(let isExtended, let declaredCount, let tuples):
            guard header.sequenceNumber == 0 else { return }
            receiverLastHeard = now
            if isExtended {
                storeExtendedZones(tuples, declaredCount: Int(declaredCount))
            } else {
                // Subcode 1 always carries a network's whole list (§3.4), so it replaces ours.
                for (network, group) in Dictionary(grouping: tuples, by: \.network) {
                    storeZones(group.map(\.zoneName), for: network)
                }
            }
            out.events.append(.zonesChanged)

        case .gznRsp(let zoneName, let count, let received):
            guard header.sequenceNumber == 0, count > 0 else { return }
            receiverLastHeard = now
            for route in received where route.distance <= AURPConstants.maxValidHopCount {
                store(route)
                guard routes[route.rangeStart] != nil else { continue }
                setZones(Self.merging([zoneName], into: zones[route.rangeStart] ?? []), for: route.rangeStart)
            }
            out.events.append(.routesChanged)

        case .gdzlRsp(let startIndex, let names):
            guard header.sequenceNumber == 0, startIndex >= 0 else { return }
            receiverLastHeard = now
            domainZones = Array(Self.merging(names, into: domainZones).prefix(Limits.domainZones))
            if header.flags.contains(.last) || names.isEmpty || domainZones.count == Limits.domainZones {
                domainZonesPending = false
            } else {
                out.packets.append(packet(
                    receiverConnectionID,
                    .gdzlReq(startIndex: UInt16(clamping: Int(startIndex) + names.count))
                ))
            }
            out.events.append(.zonesChanged)

        case .tickleAck:
            guard header.sequenceNumber == 0 else { return }
            receiverLastHeard = now
            out.events.append(.tickleAcked)

        default:
            return
        }
    }

    /// Check a sequenced packet and acknowledge it if it is the expected one or a repeat of the
    /// last. A repeat means our `RI-Ack` was lost. Anything else is left unacknowledged, because
    /// we discard its contents and the sender must know that.
    ///
    /// The `RI-Ack` always sets `SZI`, which asks for the zones of the routes just received
    /// (AIR 3.0.1 `CODE:3` `0x46c6`, `0x4b6a`).
    private mutating func acceptSequence(
        _ header: AURPHeader,
        now: ContinuousClock.Instant,
        output out: inout Output
    ) -> Bool {
        guard header.sequenceNumber != 0 else { return false }
        receiverLastHeard = now
        let isExpected = header.sequenceNumber == expectedSequence
        guard isExpected || header.sequenceNumber == AURPHeader.prevSequence(expectedSequence) else {
            return false
        }
        if isExpected {
            expectedSequence = AURPHeader.nextSequence(expectedSequence)
        }
        out.packets.append(packet(
            receiverConnectionID,
            .riAck,
            sequence: header.sequenceNumber,
            flags: .sendZoneInfo
        ))
        return isExpected
    }

    /// AIR 3.0.1 `CODE:1` `RTMPOSTUPDATEFUNC` (`0x60fc`): `NA` and `NDC` add or update a route,
    /// `ND` and `NRC` delete it, and `ZC` only invalidates its zones.
    private mutating func applyUpdate(
        _ events: [AURPEventTuple],
        now: ContinuousClock.Instant,
        output out: inout Output
    ) {
        var zonesInvalidated = false
        var changed = false
        for event in events {
            guard let route = event.route else { continue }
            switch event.eventCode {
            case .null:
                break
            case .netAdded, .netDistChange:
                store(route)
                changed = true
            case .netDeleted, .netRouteChange:
                removeRoute(startingAt: route.rangeStart)
                changed = true
            case .netZoneChange:
                guard routes[route.rangeStart] != nil else { continue }
                staleZones.insert(route.rangeStart)
                // Names collected before the change must not mix with the new list.
                partialZones.removeValue(forKey: route.rangeStart)
                zonesInvalidated = true
            }
        }
        if zonesInvalidated {
            // A renamed zone would otherwise linger in the domain-wide list.
            domainZones.removeAll()
            domainZonesPending = configuration.requestsDomainZones
        }
        if changed {
            out.events.append(.routesChanged)
        }
        if initialRoutesComplete {
            requestZonesNow(now: now, output: &out)
        }
    }

    /// Store a route, or drop it when its distance makes it unreachable (>= 15; AIR 3.0.1
    /// `CODE:1` `0x6004..0x60ba`, `0x6270`).
    private mutating func store(_ route: AURPRouteTuple) {
        if route.distance <= AURPConstants.maxValidHopCount {
            guard routes.count < Limits.routes || routes[route.rangeStart] != nil else { return }
            routes[route.rangeStart] = route
        } else {
            removeRoute(startingAt: route.rangeStart)
        }
    }

    private mutating func removeRoute(startingAt network: UInt16) {
        routes.removeValue(forKey: network)
        setZones(nil, for: network)
        staleZones.remove(network)
        partialZones.removeValue(forKey: network)
    }

    private mutating func storeZones(_ names: [String], for network: UInt16) {
        // The peer names only networks of routes that it sent before.
        guard routes[network] != nil else { return }
        setZones(Self.merging(names, into: []), for: network)
        staleZones.remove(network)
        partialZones.removeValue(forKey: network)
    }

    private mutating func storeExtendedZones(_ tuples: [AURPZoneTuple], declaredCount: Int) {
        guard let network = tuples.first?.network, declaredCount > 0, routes[network] != nil else { return }
        let declaredCount = min(declaredCount, Limits.zonesPerNetwork)
        // A list can come twice (after the RI-Rsp and after our ZI-Req). When a packet of the second copy
        // is lost, the rest of it must not wait here and mix with the list of a later zone change.
        guard zones[network] == nil || staleZones.contains(network) else { return }
        var partial = partialZones[network] ?? (expected: declaredCount, zones: [])
        if partial.expected != declaredCount {
            // The list changed while we were collecting it: start again.
            partial = (expected: declaredCount, zones: [])
        }
        partial.zones = Self.merging(tuples.filter { $0.network == network }.map(\.zoneName), into: partial.zones)
        if partial.zones.count >= partial.expected {
            storeZones(partial.zones, for: network)
        } else {
            if partialZones.count >= Limits.partialZoneLists, partialZones[network] == nil { partialZones.removeAll() }
            partialZones[network] = partial
        }
    }

    // MARK: - Sender connection (us -> peer)

    private mutating func receiveOpenRequest(
        header: AURPHeader,
        version: UInt16,
        now: ContinuousClock.Instant,
        output out: inout Output
    ) {
        // AIR 3.0.1 CODE:3 0x4ed0..0x4fb8.
        guard header.connectionID != 0, header.sequenceNumber == 0 else { return }
        guard version == AURPConstants.aurpVersion else {
            out.packets.append(packet(
                header.connectionID,
                .openRsp(updateRateOrError: AURPErrorCode.invalidVersion.rawValue, options: [])
            ))
            releasePeerIfUnused(output: &out)
            return
        }

        if let current = senderConnectionID, current != header.connectionID {
            // The peer wants a new connection while the old one looks open. AIR 3.0.1 answers
            // with a Null RI-Upd on the old one (CODE:3 0x4f26 -> 0x4fba): if the peer still
            // holds it, it acknowledges and nothing changes; if it restarted, the retries run
            // out and `tickSender` accepts the new connection.
            if pendingOpenID == nil { pendingOpenSince = now }
            pendingOpenID = header.connectionID
            probeSender(now: now, output: &out)
            // Find out whether the peer still holds our receiver connection too (see `tickSender`).
            if phase == .open { out.packets.append(packet(receiverConnectionID, .tickle)) }
        } else {
            let isDuplicate = senderConnectionID != nil && now - senderOpenedAt < Self.duplicateOpenWindow
            if isDuplicate {
                // Our Open-Rsp was lost. Do not touch the sequence numbers.
                out.packets.append(openResponse(header.connectionID))
            } else {
                clearSender()
                acceptSender(header.connectionID, now: now, output: &out)
            }
        }

        // The peer is reachable now, so do not sit out the rest of a long retry delay.
        if configuration.initiates, phase != .open,
           lastOpenSentAt.map({ now - $0 >= configuration.openRetryInterval }) ?? true {
            beginOpening(now: now, output: &out)
        }
    }

    private func openResponse(_ connectionID: UInt16) -> AURPPacket {
        // Update rate 3 = 30 s (`'UCns':0` `+0x04`), in units of 10 s.
        packet(connectionID, .openRsp(updateRateOrError: 3, options: []))
    }

    private mutating func acceptSender(
        _ connectionID: UInt16,
        now: ContinuousClock.Instant,
        output out: inout Output
    ) {
        senderConnectionID = connectionID
        senderOpenedAt = now
        senderLastHeard = now
        nextSendSequence = 1
        out.packets.append(openResponse(connectionID))
    }

    private mutating func clearSender() {
        senderConnectionID = nil
        nextSendSequence = 1
        outstanding = nil
        queued.removeAll()
        pendingOpenID = nil
    }

    /// Make the peer prove it still holds the sender connection. Any sequenced packet does that,
    /// so nothing is added when one is already waiting for its `RI-Ack`.
    private mutating func probeSender(now: ContinuousClock.Instant, output out: inout Output) {
        guard outstanding == nil else { return }
        queued.append(SequencedPacket(flags: [], command: .riUpd(events: [.nullEvent]), networks: []))
        sendNextSequenced(now: now, output: &out)
    }

    /// Send the next queued sequenced packet unless one is still unacknowledged. One at a time,
    /// because the receiver only accepts the number it expects next.
    private mutating func sendNextSequenced(now: ContinuousClock.Instant, output out: inout Output) {
        guard outstanding == nil, let connectionID = senderConnectionID, !queued.isEmpty else { return }
        var next = queued.removeFirst()
        next.sequence = nextSendSequence
        nextSendSequence = AURPHeader.nextSequence(nextSendSequence)
        outstanding = next
        retransmitAt = now + configuration.retryInterval
        out.packets.append(packet(connectionID, next.command, sequence: next.sequence, flags: next.flags))
    }

    private mutating func receiveOnSender(
        header: AURPHeader,
        command: AURPCommand,
        exports: Exports,
        now: ContinuousClock.Instant,
        output out: inout Output
    ) {
        guard let connectionID = senderConnectionID, header.connectionID == connectionID else { return }

        if case .riAck = command {
            // AIR 3.0.1 CODE:3 0x48aa: both the connection ID and the sequence number must match.
            guard let acknowledged = outstanding, header.sequenceNumber == acknowledged.sequence else { return }
            senderLastHeard = now
            pendingOpenID = nil
            outstanding = nil
            sendNextSequenced(now: now, output: &out)
            if header.flags.contains(.sendZoneInfo), !acknowledged.networks.isEmpty {
                appendZoneInfo(for: acknowledged.networks, exports: exports, output: &out)
            }
            return
        }

        guard header.sequenceNumber == 0 else { return }
        senderLastHeard = now
        switch command {
        case .riReq:
            sendRouteTable(exports, now: now, output: &out)

        case .ziReq(let networks):
            guard mayAnswerAboutZones(now: now) else { return }
            appendZoneInfo(
                for: networks.isEmpty ? exports.routes.map(\.rangeStart) : networks,
                exports: exports,
                output: &out
            )

        case .gznReq(let zoneName):
            guard !zoneName.isEmpty, mayAnswerAboutZones(now: now) else { return }
            out.packets.append(networksInZone(zoneName, exports: exports))
            zoneAnswerAllowance -= Double(configuration.maxPacketSize)

        case .gdzlReq(let startIndex):
            guard mayAnswerAboutZones(now: now) else { return }
            out.packets.append(domainZoneList(from: startIndex, exports: exports))
            zoneAnswerAllowance -= Double(configuration.maxPacketSize)

        case .tickle:
            out.packets.append(packet(connectionID, .tickleAck))

        default:
            return
        }
    }

    /// Answer `RI-Req` with the whole table as `RI-Rsp` packets, `Last` on the final one
    /// (AIR 3.0.1 `CODE:3` `0x4a86`).
    private mutating func sendRouteTable(
        _ exports: Exports,
        now: ContinuousClock.Instant,
        output out: inout Output
    ) {
        if let current = outstanding, current.isRouteResponse || queued.contains(where: \.isRouteResponse) {
            // The peer repeated its request because a response was lost: resend that response
            // unchanged. A new table would carry a sequence number the peer does not expect.
            if let senderConnectionID {
                out.packets.append(packet(senderConnectionID, current.command, sequence: current.sequence, flags: current.flags))
                retransmitAt = now + configuration.retryInterval
            }
            return
        }
        // The table supersedes any update that has not been sent yet.
        queued.removeAll()
        var chunks = Self.chunks(exports.routes, budget: maxBodyBytes, size: { $0.encodeResponseTuple().count })
        if chunks.isEmpty {
            chunks = [[]]
        }
        for (index, chunk) in chunks.enumerated() {
            queued.append(SequencedPacket(
                flags: index == chunks.count - 1 ? .last : [],
                command: .riRsp(routes: chunk),
                networks: chunk.map(\.rangeStart)
            ))
        }
        sendNextSequenced(now: now, output: &out)
    }

    /// Whether a zone request is answered now. The answers are much larger than the requests, whose sender can be
    /// forged (UDP), so without a limit they could be used to flood somebody else. A real peer asks again.
    private mutating func mayAnswerAboutZones(now: ContinuousClock.Instant) -> Bool {
        let elapsed = max(.zero, now - allowanceUpdatedAt) / .seconds(1)
        allowanceUpdatedAt = now
        zoneAnswerAllowance = min(Limits.zoneAnswerBurst, zoneAnswerAllowance + elapsed * Limits.zoneAnswerRate)
        return zoneAnswerAllowance > 0
    }

    /// Append `ZI-Rsp` packets for `networks`, each once (AIR 3.0.1 `CODE:1` `RTMGETZONEFUNC` `0x641a`):
    /// - networks whose zone list fits are packed together with subcode 1, whose count is the
    ///   number of tuples in that packet;
    /// - a network whose list exceeds one packet uses subcode 2 packets, whose count is that
    ///   network's total number of zones.
    private mutating func appendZoneInfo(for networks: [UInt16], exports: Exports, output out: inout Output) {
        guard let connectionID = senderConnectionID else { return }
        let budget = max(12, maxBodyBytes - 4) // subcode[2] + count[2]
        func size(_ tuple: AURPZoneTuple) -> Int {
            3 + AppleTalkNameCodec.encode(tuple.zoneName).count
        }

        var batch: [AURPZoneTuple] = []
        var used = 0
        var bytes = 0
        func flush() {
            guard !batch.isEmpty else { return }
            out.packets.append(packet(
                connectionID,
                .ziRsp(isExtended: false, declaredCount: UInt16(clamping: batch.count), tuples: batch)
            ))
            batch.removeAll()
            used = 0
        }

        var answered: Set<UInt16> = []
        for network in networks where answered.insert(network).inserted {
            let tuples = (exports.zones[network] ?? []).map { AURPZoneTuple(network: network, zoneName: $0) }
            guard !tuples.isEmpty else { continue }
            let total = tuples.reduce(0) { $0 + size($1) }
            bytes += total
            if total > budget {
                flush()
                for chunk in Self.chunks(tuples, budget: budget, size: size) {
                    out.packets.append(packet(
                        connectionID,
                        .ziRsp(isExtended: true, declaredCount: UInt16(clamping: tuples.count), tuples: chunk)
                    ))
                }
            } else {
                if used + total > budget {
                    flush()
                }
                batch.append(contentsOf: tuples)
                used += total
            }
        }
        flush()
        zoneAnswerAllowance -= Double(bytes)
    }

    /// `GZN-Rsp`: the exported networks in `zoneName`, truncated to one packet
    /// (AIR 3.0.1 `CODE:1` `0x737c..0x73a0`).
    private func networksInZone(_ zoneName: String, exports: Exports) -> AURPPacket {
        let matching = exports.routes.filter { route in
            (exports.zones[route.rangeStart] ?? []).contains {
                AppleTalkNameCodec.equalsCaseInsensitive($0, zoneName)
            }
        }
        // subcode[2] + zoneLen[1] + zoneName + count[2]
        let budget = max(0, maxBodyBytes - 5 - AppleTalkNameCodec.encode(zoneName).count)
        var used = 0
        let fitted = matching.prefix { route in
            used += route.encodeResponseTuple().count
            return used <= budget
        }
        return packet(
            senderConnectionID ?? 0,
            .gznRsp(zoneName: zoneName, totalTupleCount: Int16(clamping: fitted.count), routes: Array(fitted))
        )
    }

    /// `GDZL-Rsp`: one packet of the sorted domain zone list from a 1-based index, with `Last`
    /// only on the final chunk (AIR 3.0.1 `CODE:1` `BuildDomainZoneList` `0x7518`, `CODE:3`
    /// `0x5368..0x5370`).
    private func domainZoneList(from startIndex: UInt16, exports: Exports) -> AURPPacket {
        let all = Self.merging(exports.zones.sorted { $0.key < $1.key }.flatMap(\.value), into: [])
            .sorted { $0.lowercased() < $1.lowercased() }
        let remaining = Array(all.dropFirst(max(0, Int(startIndex) - 1)))
        let chunk = Self.chunks(
            remaining,
            budget: maxBodyBytes - 4, // subcode[2] + startIndex[2]
            size: { 1 + AppleTalkNameCodec.encode($0).count }
        ).first ?? []
        return packet(
            senderConnectionID ?? 0,
            .gdzlRsp(startIndex: Int16(clamping: startIndex), zones: chunk),
            flags: chunk.count == remaining.count ? .last : []
        )
    }

    // MARK: - Helpers

    /// Forget a peer that introduced itself once neither connection to it is open.
    private mutating func releasePeerIfUnused(output out: inout Output) {
        guard configuration.awaitsPeer, senderConnectionID == nil, phase != .open else { return }
        phase = .idle
        nextOpenAt = nil
        lastOpenSentAt = nil
        peerDI = .null
        localDI = initialLocalDI
        out.events.append(.peerReleased)
    }

    private func packet(
        _ connectionID: UInt16,
        _ command: AURPCommand,
        sequence: UInt16 = 0,
        flags: AURPFlags = []
    ) -> AURPPacket {
        AURPPacket.routing(
            destinationDI: peerDI,
            sourceDI: localDI,
            connectionID: connectionID,
            sequenceNumber: sequence,
            flags: flags,
            command: command
        )
    }

    /// Largest command body that fits ``Configuration/maxPacketSize`` after the Domain Header
    /// (both identifiers plus 6 bytes) and the 8-byte AURP header.
    private var maxBodyBytes: Int {
        let domainHeader = peerDI.encode().count + localDI.encode().count + 6
        return max(16, configuration.maxPacketSize - domainHeader - AURPHeader.size)
    }

    /// A random non-zero connection ID different from the previous one, so the peer can tell a
    /// new connection from the old.
    private static func newConnectionID(after previous: UInt16) -> UInt16 {
        let candidate = UInt16.random(in: 1...UInt16.max)
        return candidate == previous ? AURPHeader.nextSequence(candidate) : candidate
    }

    /// Split `items` so that each chunk's total size stays within `budget`, at least one item per
    /// chunk.
    private static func chunks<Item>(_ items: [Item], budget: Int, size: (Item) -> Int) -> [[Item]] {
        var result: [[Item]] = []
        var current: [Item] = []
        var used = 0
        for item in items {
            let itemSize = size(item)
            if !current.isEmpty && used + itemSize > budget {
                result.append(current)
                current = []
                used = 0
            }
            current.append(item)
            used += itemSize
        }
        if !current.isEmpty {
            result.append(current)
        }
        return result
    }

    /// `names` appended to `list` without duplicates, compared as AppleTalk does (*Inside
    /// AppleTalk, 2nd Ed.*, Appendix D).
    private static func merging(_ names: [String], into list: [String]) -> [String] {
        var seen = Set(list.map { AppleTalkNameCodec.normalizedBytes($0) })
        var result = list
        for name in names where !name.isEmpty && seen.insert(AppleTalkNameCodec.normalizedBytes(name)).inserted {
            result.append(name)
        }
        return result
    }
}
